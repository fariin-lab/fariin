import UIKit
import CoreHaptics
import Combine
import Observation
import FirebaseAuth

// SCRATCH CARD: THE SCRATCH SESSION (owner 2026-11-29, numbers from the approved demo
// fariin-plans/scratch-card-demo.html).
//
// A full-window overlay over a frozen picture of the chat, dimmed (`dimLevel`). The card flies out of the
// bubble to the middle on the photo viewer's own flight (`MediaOpen.fly`, 2026-11-30); the finger rubs the cover away (a bitmap mask, strokes 48 pt with a
// 54 pt soft edge at 25%); a 160 x 160 grid measures how much is gone (brush radius 25 pt, a sample
// every 4 pt). Letting go at 50% or more, or reaching 81% while still rubbing, reveals: the rest of
// the cover fades (0.28 s), a ripple and a small burst of the theme's emoji, then the card flies
// back into the bubble on the same flight and the photo is marked revealed for this account.
//
// Everything that moves per frame (stickers, tilt, the grain's drift, the mask upload) runs on one
// display link that exists only while this overlay is up, capped at 60 Hz.
//
// 2026-11-29 check: the heavy work (decode, downsize, the blurred still) is done off the main thread
// by `ScratchCard.loadPhoto` before this opens; the card takes the bubble's own shape so the flights
// scale it evenly; a rotation or window resize closes it; a touch on the card while it lands is a
// scratch, never a tap outside.

@MainActor
final class ScratchSessionView: UIView {

    // MARK: - Entry

    private static weak var current: ScratchSessionView?
    /// A session is up, or the tap's copy is flying / waiting for the photo (`ScratchOpenFlight`).
    static var isOpen: Bool { current != nil || ScratchOpenFlight.pending != nil }

    /// Opens the session for one received Scratch Card photo. `sourceKey` is the bubble's
    /// `MediaOpenRects` key: the card flies from and back to it, and the bubble steps aside meanwhile.
    /// `onRevealed` runs when the card starts back after a reveal (the chat repaints the bubble).
    /// `flight`: the copy that already left the bubble on the tap (`ScratchOpenFlight.begin`); the
    /// session goes up under it, over the live chat, and takes over from it.
    static func present(image: UIImage, cover: ScratchCover, seed: String, sourceKey: String,
                        cid: String, mid: String, flight: ScratchOpenFlight? = nil,
                        onRevealed: @escaping () -> Void) {
        guard current == nil, let window = AppWindow.keyWindow else { flight?.cancel(); return }
        if let flight {
            guard !flight.cancelled, flight.isUp(in: window) else { flight.cancel(); return }
            let v = ScratchSessionView(frame: window.bounds, image: image, cover: cover, seed: seed,
                                       sourceKey: sourceKey, source: flight.source, cid: cid, mid: mid,
                                       snapshot: nil, liveBehind: true, onRevealed: onRevealed)
            current = v
            v.startWatching()
            v.open(from: flight)
            return
        }
        // ⛔ WHERE THE BUBBLE IS (owner 2026-11-30, screen recording: the bubble went blank and the
        // card just appeared in the middle). This read `liveViewRect` alone, and a chat bubble is a
        // UIKit row that only RECORDS its rect (`MessageRowView.registerFlightRects`); no live view
        // was ever registered under a chat key, so the answer was always nil and the open took its
        // no-source fade. Now the cover registers itself (`MediaBubbleView`), with the rect the tap
        // refreshed as the fallback, as the photo viewer flies from. Off screen = no source.
        let source = Self.bubbleRect(sourceKey, in: window)
        // The bubble steps aside first, so the frozen chat behind the card has the hole it came from.
        // Its copy covers that hole in the same turn (the flight below), so there is no blank frame.
        MediaSourceVisibility.shared.hide(sourceKey)
        let snapshot = window.snapshotView(afterScreenUpdates: true)
        let v = ScratchSessionView(frame: window.bounds, image: image, cover: cover, seed: seed,
                                   sourceKey: sourceKey, source: source, cid: cid, mid: mid,
                                   snapshot: snapshot, liveBehind: false, onRevealed: onRevealed)
        current = v
        v.startWatching()
        v.open(in: window)
    }

    /// The message whose card is open now (nil when none), and its chat.
    static var openMid: String? { current?.mid }
    static var openCid: String? { current?.cid }

    /// Takes the card (or the tap's copy still waiting for its photo) away without a reveal: the
    /// chat it belongs to is being left, the message is gone, the account changed. `cid` / `mid`
    /// limit it to that chat or that message (nil = whatever is open). A card fades: its bubble may
    /// be gone. Its scratches are dropped and nothing is marked revealed.
    static func dismiss(cid: String? = nil, mid: String? = nil) {
        ScratchOpenFlight.pending?.cancel()
        guard let v = current, cid == nil || v.cid == cid, mid == nil || v.mid == mid else { return }
        v.close(fade: true)
    }

    /// The bubble's rect in window points, when it is on screen: its live view, else the rect its
    /// row last recorded (refreshed by the tap, and by every configure).
    fileprivate static func bubbleRect(_ key: String, in window: UIWindow) -> CGRect? {
        guard let r = MediaOpenRects.liveRect(key), r.width > 1, r.height > 1,
              r.intersects(window.bounds) else { return nil }
        return r
    }

    // MARK: - State

    private let image: UIImage
    private let cover: ScratchCover
    private let seed: String
    private let sourceKey: String
    private let sourceRect: CGRect?
    private let cid: String
    private let mid: String
    private let onRevealed: () -> Void
    private let reduceMotion = UIAccessibility.isReduceMotionEnabled
    /// Over the live chat (the tap's flight): no frozen picture, and no black behind the dim.
    private let liveBehind: Bool

    private let backdrop: UIView?
    private let dim = UIView()
    private let flyView = UIView()        // open/close flight (affine)
    private let tiltView = UIView()       // shadow + the few degrees of tilt (3D)
    private let card = UIView()           // the clipped card
    private let photoView = UIImageView()
    private let film = UIView()           // the cover, masked by the strokes
    private let filmImage = UIImageView() // the photo blurred, under the tint
    private var tints: [CALayer] = []
    private var grainLayer: CALayer?
    private let maskLayer = CALayer()
    private let stickerHost = CALayer()
    private let glare = CAGradientLayer()
    private let fxHost = CALayer()
    private let pill = ScratchPill()
    private let hint = UIImageView()
    private let touchPad = ScratchTouchPad()
    private let caption = UILabel()
    private let closeButton = UIButton(type: .system)
    private let haptics = ScratchHaptics()

    private var cardFrame: CGRect = .zero
    private var size: CGSize { cardFrame.size }

    private var busy = true
    private var closing = false
    private var revealed = false
    private var drawing = false
    private var pressed = false
    private var last: CGPoint = .zero
    private var lastMid: CGPoint = .zero
    private var queue: [CGPoint] = []
    private var finger: CGPoint?
    private var lastTick: CFTimeInterval = 0
    private var lastGrain: CFTimeInterval = 0
    private var hintGen = 0
    /// A finger that came down on the card while it was still flying in: it starts scratching the
    /// moment the card lands (2026-11-29 check), where it is by then.
    private var pendingBegin: CGPoint?
    /// The size this was laid out for. Any other (a rotation, a window resize) closes it.
    private var builtSize: CGSize = .zero

    // The mask: white = cover kept, cleared = scratched away.
    private var maskContext: CGContext?
    private var maskDirty = false

    // The coverage grid.
    private static let grid = 160
    private var cells = [UInt8](repeating: 0, count: 160 * 160)
    private var marked = 0
    private var coverage: CGFloat { CGFloat(marked) / CGFloat(Self.grid * Self.grid) }

    // Tilt (themed covers only): target and current, -1...1 on each axis.
    private var tiltTarget: CGPoint = .zero
    private var tiltNow: CGPoint = .zero

    private struct Body {
        let layer: CALayer
        let homeX: CGFloat, homeY: CGFloat
        var x: CGFloat, y: CGFloat
        var vx: CGFloat = 0, vy: CGFloat = 0
        let size: CGFloat        // fraction of the card's width
        let rotation: CGFloat
        let phase: CGFloat
        var gone = false
    }
    private var bodies: [Body] = []

    // THE GIFT COVER (owner 2026-11-30, demo gift-cover-demo.html): not rubbed, the ribbon's tail is
    // pulled down. `pull` 0...1 = the drag's distance over half the card's height; at 1, or on a
    // downward flick whose projected end passes 1, it unwraps. Let go short and it springs back (0.3 s).
    private var isGift: Bool { cover.isGift }
    private var giftView: GiftWrapView?
    private var pull: CGFloat = 0
    private var pullStartY: CGFloat = 0
    /// The tenth of the pull the finger is in (a light rigid tick on each new one).
    private var pullStep = 0
    /// The last sample and the smoothed speed down the card (points per second), for the flick.
    private var pullSample: (y: CGFloat, t: CFTimeInterval) = (0, 0)
    private var pullVelocity: CGFloat = 0
    /// The spring back after an early release: from which pull, since when.
    private var springFrom: CGFloat = 0
    private var springStart: CFTimeInterval?
    private var pullSpan: CGFloat { max(1, size.height * 0.5) }

    private var link: CADisplayLink?

    // MARK: - Withdrawn while open

    // ⛔ THE CARD GOES WHEN ITS MESSAGE OR ITS ACCOUNT DOES (2026-11-30 audit A9/B4). The card holds
    // its own decoded photo, and nothing outside it could close it: a Delete for Everyone, a
    // disappearing timer or a sign-out left it up, and the rest of the rub showed a photo the sender
    // had already taken back. It now watches, from `present` until it is gone:
    // - the chat's live repository (only when one is open; never made here): the message missing,
    //   deleted or past its timer takes the card away;
    // - the signed-in account changing or the session ending elsewhere;
    // - an in-app group-call ring (B5): its Accept/Decline screen is drawn under this window-level
    //   card, so the card steps aside (no reveal) rather than hide the call.
    // Leaving the chat is the chat's own call (`dismiss(cid:)` from ThreadView.onDisappear).
    private weak var watchedRepo: ThreadRepository?
    private var watchingRepo = false
    private var openUid: String?
    private var authHandle: AuthStateDidChangeListenerHandle?
    private var sessionEndedObserver: NSObjectProtocol?
    private var ringWatch: AnyCancellable?

    private func startWatching() {
        openUid = Auth.auth().currentUser?.uid
        if ThreadRepository.isListening(cid) {
            // The one the open chat holds: `forChat` hands back the live repository when there is one.
            watchedRepo = ThreadRepository.forChat(cid)
            watchingRepo = true
            armMessageWatch()
        }
        authHandle = Auth.auth().addStateDidChangeListener { [weak self] _, user in
            let uid = user?.uid
            Task { @MainActor in
                guard let self, uid != self.openUid else { return }
                self.withdraw()
            }
        }
        sessionEndedObserver = NotificationCenter.default.addObserver(
            forName: SessionRecovery.sessionEnded, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.withdraw() }
        }
        ringWatch = ScratchOpenFlight.groupRingUp { [weak self] in self?.withdraw() }
    }

    private func stopWatching() {
        watchingRepo = false
        watchedRepo = nil
        if let authHandle { Auth.auth().removeStateDidChangeListener(authHandle) }
        authHandle = nil
        if let sessionEndedObserver { NotificationCenter.default.removeObserver(sessionEndedObserver) }
        sessionEndedObserver = nil
        ringWatch?.cancel()
        ringWatch = nil
    }

    /// `@Observable` in UIKit: one-shot, so it re-arms on the next turn before it checks.
    private func armMessageWatch() {
        guard watchingRepo, let repo = watchedRepo else { return }
        withObservationTracking {
            _ = repo.items
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.watchingRepo else { return }
                self.armMessageWatch()
                self.checkMessage()
            }
        }
    }

    /// The message is still there, not deleted and not past its timer; else the card goes.
    private func checkMessage() {
        guard watchingRepo, !closing else { return }
        guard let repo = watchedRepo else { withdraw(); return }   // the chat's repository is gone
        guard let m = repo.items.first(where: { $0.id == mid }), !m.deleted,
              m.expiresAt.map({ ServerClock.now < $0 }) ?? true else { withdraw(); return }
    }

    /// Away with a fade (the bubble may be gone too). Unrevealed, nothing is marked; an unwrapped
    /// Gift (it stays open until closed) goes as well.
    private func withdraw() {
        guard !closing else { return }
        close(fade: true)
    }

    // MARK: - Build

    private init(frame: CGRect, image: UIImage, cover: ScratchCover, seed: String, sourceKey: String,
                 source: CGRect?, cid: String, mid: String, snapshot: UIView?, liveBehind: Bool,
                 onRevealed: @escaping () -> Void) {
        self.liveBehind = liveBehind
        self.image = image
        self.cover = cover
        self.seed = seed
        self.sourceKey = sourceKey
        self.sourceRect = source
        self.cid = cid
        self.mid = mid
        self.onRevealed = onRevealed
        self.backdrop = snapshot
        super.init(frame: frame)
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        accessibilityViewIsModal = true
        build()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func build() {
        builtSize = bounds.size
        if let backdrop {
            backdrop.frame = bounds
            backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            backdrop.isUserInteractionEnabled = false
            addSubview(backdrop)
        } else if !liveBehind {
            backgroundColor = .black
        }
        dim.frame = bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = UIColor.black.withAlphaComponent(Self.dimLevel)
        dim.alpha = 0
        let tap = UITapGestureRecognizer(target: self, action: #selector(tapOutside))
        tap.delegate = self
        dim.addGestureRecognizer(tap)
        addSubview(dim)

        cardFrame = Self.cardRect(in: bounds, safe: AppWindow.keyWindow?.safeAreaInsets ?? .zero,
                                  image: image, source: sourceRect)
        let local = CGRect(origin: .zero, size: cardFrame.size)

        flyView.frame = cardFrame
        flyView.isUserInteractionEnabled = false
        addSubview(flyView)
        tiltView.frame = local
        tiltView.layer.shadowColor = UIColor.black.cgColor
        tiltView.layer.shadowOpacity = 0.38
        tiltView.layer.shadowRadius = 30
        tiltView.layer.shadowOffset = CGSize(width: 0, height: 24)
        tiltView.layer.shadowPath = UIBezierPath(roundedRect: local, cornerRadius: 22).cgPath
        flyView.addSubview(tiltView)
        card.frame = local
        card.layer.cornerRadius = 22
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        card.backgroundColor = UIColor(white: 0.12, alpha: 1)
        tiltView.addSubview(card)

        photoView.frame = local
        photoView.image = image
        photoView.contentMode = .scaleAspectFill
        photoView.clipsToBounds = true
        card.addSubview(photoView)

        // The cover: the photo's blurred still, the same bitmap the bubble draws (`ScratchStill`,
        // made off main by `loadPhoto`), drawn 8% larger (no soft edges at the border), the tint.
        film.frame = local
        // Opaque under the still: with no still (the blur failed) the cover is this dark card and the
        // tint, never the photo under it.
        film.backgroundColor = UIColor(white: 0.18, alpha: 1)
        card.addSubview(film)
        filmImage.frame = local.insetBy(dx: -local.width * 0.04, dy: -local.height * 0.04)
        filmImage.contentMode = .scaleAspectFill
        // The Gift cover's paper is opaque: no blurred still under it.
        // Keyed by the cover's seed (`clientId ?? id`, as the bubble keys its still), so the card
        // finds the still the bubble or `loadPhoto` already made. The reveal stays on `mid`.
        filmImage.image = isGift ? nil : Self.still(for: image, key: seed)
        film.addSubview(filmImage)
        tints = ScratchArt.tintLayers(for: cover)
        for t in tints {
            t.frame = local
            film.layer.addSublayer(t)
        }
        if let g = tints.last {   // the grain is the last tint; a little larger so it can drift
            g.frame = local.insetBy(dx: -6, dy: -6)
            grainLayer = g
        }
        // The Plain cover's dust (owner 2026-11-30), as on the bubble. Inside the film, so the mask
        // takes it away with the cover: a rubbed-away patch has no specks.
        if cover == .plain {
            let dust = ScratchDust(frame: local)
            film.addSubview(dust)
            // Greys the still for light (Dust) or dark (Night Smoke), and again if that changes.
            dust.tone(filmImage, raw: filmImage.image)
            dust.setRunning(true)
        }
        // The Gift cover (2026-11-30): the wrapped present fills the film. No mask: nothing is rubbed
        // away; the paper's flaps part on the unwrap. The film's red stays under it until then.
        if isGift {
            film.backgroundColor = GiftArt.wrapBottom
            let g = GiftWrapView(style: .session)
            g.frame = local
            film.addSubview(g)
            g.layoutIfNeeded()
            giftView = g
        }
        maskLayer.frame = local
        maskLayer.contentsGravity = .resize
        if !isGift { makeMask() }   // sets the film's mask only once it has a real image

        stickerHost.frame = local
        card.layer.addSublayer(stickerHost)
        buildStickers()

        glare.type = .radial
        glare.colors = [UIColor.white.withAlphaComponent(0.42).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        glare.startPoint = CGPoint(x: 0.5, y: 0.5)
        glare.endPoint = CGPoint(x: 1, y: 1)
        placeGlare(at: CGPoint(x: local.midX, y: local.midY))
        glare.opacity = 0
        card.layer.addSublayer(glare)

        card.addSubview(pill)
        pill.place(centeredIn: local)
        pill.isHidden = isGift   // the bow is the Gift's cue, not the "Scratch" pill

        // The Gift's ghost hand rests a finger on the ribbon's tail and pulls it down.
        hint.image = UIImage(systemName: isGift ? "hand.point.up.fill" : "hand.point.up.left.fill",
                             withConfiguration: UIImage.SymbolConfiguration(pointSize: isGift ? 32 : 44, weight: .regular))
        hint.tintColor = .white
        hint.layer.shadowColor = UIColor.black.cgColor
        hint.layer.shadowOpacity = 0.35
        hint.layer.shadowRadius = 6
        hint.layer.shadowOffset = CGSize(width: 0, height: 2)
        hint.sizeToFit()
        hint.center = CGPoint(x: local.midX, y: local.midY)
        hint.alpha = 0
        card.addSubview(hint)

        fxHost.frame = local
        card.layer.addSublayer(fxHost)
        prepareGiftFx()   // the Gift's burst, ready before the unwrap

        // Touches land on a flat twin of the card, so the tilt never bends where the finger is.
        touchPad.frame = cardFrame
        touchPad.isMultipleTouchEnabled = false
        // On while the card flies in too: a touch there is held for the landing (`pendingBegin`),
        // so it never falls through to the dim and closes the card as a tap outside.
        touchPad.onBegan = { [weak self] p in self?.touchBegan(p) }
        touchPad.onMoved = { [weak self] pts in self?.touchMoved(pts) }
        touchPad.onEnded = { [weak self] in self?.touchEnded() }
        touchPad.onCancelled = { [weak self] in self?.touchCancelled() }
        touchPad.isAccessibilityElement = true
        touchPad.accessibilityLabel = isGift ? "Gift" : "Scratch card"
        touchPad.accessibilityHint = isGift ? "Pull the ribbon down to unwrap the photo." : "Rub to reveal the photo."
        touchPad.accessibilityTraits = [.allowsDirectInteraction]
        touchPad.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: isGift ? "Unwrap photo" : "Reveal photo") { [weak self] _ in
                guard let self, !self.revealed, !self.busy else { return false }
                self.reveal(at: CGPoint(x: self.size.width / 2, y: self.size.height / 2))
                return true
            },
            UIAccessibilityCustomAction(name: "Close") { [weak self] _ in
                self?.close()
                return true
            },
        ]
        addSubview(touchPad)

        caption.text = isGift ? "Pull the ribbon down to unwrap" : "Rub to reveal"
        caption.textColor = .white
        caption.font = UIFontMetrics(forTextStyle: .subheadline)
            .scaledFont(for: .systemFont(ofSize: 15, weight: .medium), maximumPointSize: 24)
        caption.adjustsFontSizeToFitWidth = true
        caption.minimumScaleFactor = 0.8
        caption.textAlignment = .center
        caption.layer.shadowColor = UIColor.black.cgColor
        caption.layer.shadowOpacity = 0.4
        caption.layer.shadowRadius = 8
        caption.layer.shadowOffset = .zero
        caption.frame = CGRect(x: 16, y: cardFrame.maxY + 16, width: bounds.width - 32,
                               height: (caption.font.lineHeight + 4).rounded(.up))
        caption.alpha = 0
        caption.isAccessibilityElement = false
        addSubview(caption)

        let safe = AppWindow.keyWindow?.safeAreaInsets ?? .zero
        var cfg = UIButton.Configuration.glass()
        cfg.image = UIImage(systemName: "xmark", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .bold))
        cfg.baseForegroundColor = .white
        cfg.cornerStyle = .capsule
        closeButton.configuration = cfg
        closeButton.frame = CGRect(x: bounds.width - 12 - 44, y: safe.top + 8, width: 44, height: 44)
        closeButton.accessibilityLabel = "Close"
        closeButton.addTarget(self, action: #selector(tapClose), for: .touchUpInside)
        closeButton.alpha = 0
        addSubview(closeButton)
    }

    /// The card in the middle: as wide as the screen allows (to 380 pt), room left above for the X
    /// and below for the words. Its shape is the bubble's own (the photo's when the bubble cannot
    /// be found, clamped as the bubble clamps it), so the flights out of and back into the bubble
    /// scale it evenly, never squashed or stretched.
    fileprivate static func cardRect(in b: CGRect, safe: UIEdgeInsets, image: UIImage?, source: CGRect?) -> CGRect {
        let shape: CGFloat
        if let source, source.width > 1, source.height > 1 {
            shape = source.height / source.width
        } else if let image {
            shape = image.size.height / max(1, image.size.width)
        } else {
            shape = 1
        }
        let aspect = min(2.857, max(0.35, shape))
        var w = min(b.width - 48, 380)
        var h = w * aspect
        let maxH = b.height - safe.top - safe.bottom - 170
        if h > maxH { h = max(160, maxH); w = h / aspect }
        let top = max(safe.top + 64, (b.height - h - 46) / 2)
        return CGRect(x: (b.width - w) / 2, y: top, width: w, height: h).integral
    }

    /// The photo's blurred still for the cover: the one `loadPhoto` made off the main thread, or
    /// made here when the session was opened some other way. Nil when no blurred still can be made:
    /// the cover is then the film's dark fill and the tint, never the sharp photo.
    private static func still(for image: UIImage, key: String) -> UIImage? {
        if let hit = ScratchStill.cached(key), hit.sharp { return hit.image }
        guard let made = ScratchStill.make(from: .image(image)) else { return nil }
        ScratchStill.store(made, sharp: true, for: key)
        return made
    }

    /// One byte per point, alpha only (a mask reads nothing else): a sixteenth of the old 2x RGBA
    /// bitmap, so the copy and upload on each frame of a rub stay small. The strokes have a soft
    /// edge, so one pixel per point does not show. RGBA only if the phone refuses an alpha context.
    private func makeMask() {
        let scale: CGFloat = 1
        let pw = Int((size.width * scale).rounded(.up)), ph = Int((size.height * scale).rounded(.up))
        guard pw > 0, ph > 0,
              let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue)
                ?? CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                             space: CGColorSpaceCreateDeviceRGB(),
                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            // No bitmap: an empty mask would hide the whole film and show the photo. The film stays
            // unmasked (fully opaque) instead; nothing shows until a real mask exists.
            film.layer.mask = nil
            return
        }
        ctx.setFillColor(UIColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
        // Points, top-left origin, as UIKit.
        ctx.translateBy(x: 0, y: CGFloat(ph))
        ctx.scaleBy(x: scale, y: -scale)
        maskContext = ctx
        maskDirty = true
        pushMask()
        // Masked only now, with the all-white image in place: never a mask without contents.
        if maskLayer.contents != nil { film.layer.mask = maskLayer }
    }

    private func pushMask() {
        guard maskDirty, let ctx = maskContext else { return }
        maskDirty = false
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        maskLayer.contents = ctx.makeImage()
        CATransaction.commit()
    }

    private func buildStickers() {
        let w = size.width, h = size.height
        bodies = ScratchArt.spots(for: cover, seed: seed).map { spot in
            let side = max(12, spot.size * w)
            let img = ScratchArt.emojiImage(spot.emoji, side: side)
            let l = CALayer()
            l.contents = img.cgImage
            l.contentsScale = img.scale
            l.contentsGravity = .resizeAspect
            l.bounds = CGRect(x: 0, y: 0, width: side * 1.24, height: side * 1.24)
            l.position = CGPoint(x: spot.x * w, y: spot.y * h)
            l.setAffineTransform(CGAffineTransform(rotationAngle: spot.rotation))
            l.zPosition = spot.size * 100
            stickerHost.addSublayer(l)
            return Body(layer: l, homeX: spot.x * w, homeY: spot.y * h, x: spot.x * w, y: spot.y * h,
                        size: spot.size, rotation: spot.rotation, phase: spot.phase)
        }
    }

    // MARK: - Open / close

    /// ⛔ THE PHOTO VIEWER'S OWN ZOOM (owner 2026-11-30: "the same animation the normal photo viewer
    /// uses"). The card flies out of its bubble on `MediaOpen.fly`, the very flight a tapped photo
    /// takes: a copy of the card, clipped to the chat's viewport, its corners going from the bubble's
    /// to the card's, on the house spring, over the chat dimmed as the session dims it. The session
    /// is put up at the landing, under the copy, which then goes. No source (off screen) or Reduce
    /// Motion: the card fades in where it rests.
    private func open(in window: UIWindow) {
        busy = true
        haptics.prepare()
        let landed: () -> Void = { [weak self] in
            guard let self, !self.closing else { return }
            self.busy = false
            UIAccessibility.post(notification: .screenChanged, argument: self.touchPad)
            if let p = self.pendingBegin {
                self.pendingBegin = nil
                self.touchBegan(p)
            } else {
                self.scheduleHint(after: 1)
            }
        }
        if let source = sourceRect, let copy = Self.picture(of: card, onScreen: false) {
            MediaOpen.fly(image: copy, from: source,
                          sourceCornerRadius: MediaOpenRects.cornerRadius(sourceKey),
                          clip: MediaOpenRects.clipRect,
                          to: cardFrame, destinationCornerRadius: 22,
                          backdropAlpha: Self.dimLevel) { [self] in
                // Held strongly: nothing else holds the session until it is in the window (`current`
                // is weak), and the flight always lands exactly once (its own safety timer).
                // Landed: the session goes up under the copy (removed a turn later), already dimmed.
                self.dim.alpha = 1
                window.addSubview(self)
                self.startLink()
                // The copy has no shadow; the card's comes in rather than popping.
                let shadow = CABasicAnimation(keyPath: "shadowOpacity")
                shadow.fromValue = 0
                shadow.toValue = self.tiltView.layer.shadowOpacity
                shadow.duration = 0.2
                self.tiltView.layer.add(shadow, forKey: "shadowIn")
                UIView.animate(withDuration: 0.2) {
                    self.caption.alpha = 1
                    self.closeButton.alpha = 1
                }
                landed()
            }
            return
        }
        window.addSubview(self)
        startLink()
        UIView.animate(withDuration: 0.28) {
            self.dim.alpha = 1
            self.caption.alpha = 1
            self.closeButton.alpha = 1
        }
        flyView.alpha = 0
        UIView.animate(withDuration: 0.2, animations: { self.flyView.alpha = 1 }, completion: { _ in landed() })
    }

    /// The tap's copy is up (`ScratchOpenFlight`): the session goes up UNDER it, over the live chat,
    /// already dimmed, once the copy has landed on the card's place; the copy then goes a turn later,
    /// so the real card is drawn before it leaves (no frame of nothing in between).
    private func open(from flight: ScratchOpenFlight) {
        busy = true
        haptics.prepare()
        flight.handOff { [self] in
            guard !closing else { return }
            dim.alpha = 1
            flight.putUnder(self)
            startLink()
            let shadow = CABasicAnimation(keyPath: "shadowOpacity")
            shadow.fromValue = 0
            shadow.toValue = tiltView.layer.shadowOpacity
            shadow.duration = 0.2
            tiltView.layer.add(shadow, forKey: "shadowIn")
            UIView.animate(withDuration: 0.2) {
                self.caption.alpha = 1
                self.closeButton.alpha = 1
            }
            busy = false
            UIAccessibility.post(notification: .screenChanged, argument: touchPad)
            scheduleHint(after: 1)
        }
    }

    /// The chat's dim behind the card (the `dim` view's black), for every open, every cover, light or
    /// dark. ⛔ ONE LEVEL, ONE LAYER (owner 2026-11-30: "sometimes light, sometimes dark (hard), always
    /// use the dark one"). It was 28%, and the tap's copy put its own 28% dim over the session's for
    /// the hand-over, so an open showed either 28% or the two stacked (about 48%). The dark one is now
    /// the only one, and the copy drops its dim the moment the session's is under it.
    static let dimLevel: CGFloat = 0.48

    /// The card as it looks right now, for the flying copy. On screen it is drawn as shown (the
    /// scratched mask included); before it is in the window, from its layers (the cover is whole then).
    private static func picture(of v: UIView, onScreen: Bool, afterUpdates: Bool = false) -> UIImage? {
        let b = v.bounds
        guard b.width > 1, b.height > 1 else { return nil }
        v.layoutIfNeeded()
        let format = UIGraphicsImageRendererFormat.preferred()
        format.opaque = false
        return UIGraphicsImageRenderer(bounds: b, format: format).image { ctx in
            if onScreen, v.window != nil {
                _ = v.drawHierarchy(in: b, afterScreenUpdates: afterUpdates)
            } else {
                v.layer.render(in: ctx.cgContext)
            }
        }
    }

    @objc private func tapOutside() { close() }
    @objc private func tapClose() { close() }

    override func accessibilityPerformEscape() -> Bool {
        close()
        return true
    }

    /// A rotation or a window resize: the frozen chat and the card were laid out for the old size,
    /// so the card fades away (no reveal) and the chat is live again at once.
    /// Checked on layout and on every frame: this view resizes with the window, but a layout pass is
    /// not promised on every window change, so the frame loop reads the window's own size too.
    override func layoutSubviews() {
        super.layoutSubviews()
        closeIfResized()
    }

    private func closeIfResized() {
        guard builtSize != .zero, !closing else { return }
        let now = window?.bounds.size ?? bounds.size
        guard now != builtSize || bounds.size != builtSize else { return }
        close(fade: true)
    }

    /// Back into the bubble (or a fade when it cannot be found). After a reveal the chat repaints the
    /// bubble first, so it is the photo the card lands on.
    private func close(fade: Bool = false) {
        guard !closing else { return }
        closing = true
        busy = true
        pendingBegin = nil
        touchPad.isUserInteractionEnabled = false
        if isGift {
            // A pull in progress stops where it is; the card flies home square, not squeezed.
            drawing = false
            pressed = false
            springStart = nil
            card.transform = .identity
        } else {
            endStroke(check: false)
        }
        hideHint()
        if revealed { tellRevealed() }
        UIView.animate(withDuration: 0.28) {
            self.dim.alpha = 0
            self.caption.alpha = 0
            self.closeButton.alpha = 0
        }
        tiltTarget = .zero
        // The bubble on screen (its live view, else the rect its row recorded), or nothing: no
        // bubble, no landing, a fade. Read with the live chat, so a moved bubble is found where it is.
        let target = fade ? nil : window.flatMap { Self.bubbleRect(sourceKey, in: $0) }
        // The chat moved under the frozen picture (a new message scrolled it): the picture fades
        // during the flight, so the card lands on the live chat where the bubble really is.
        let moved: Bool = {
            guard let target, let from = sourceRect else { return false }
            return abs(target.midX - from.midX) > 2 || abs(target.midY - from.midY) > 2
                || abs(target.width - from.width) > 2
        }()
        let finish: () -> Void = { [weak self] in
            guard let self else { return }
            self.haptics.land()
            if MediaSourceVisibility.shared.hiddenId == self.sourceKey { MediaSourceVisibility.shared.reveal() }
            self.stopLink()
            self.stopWatching()
            // The engine stops after the land tap has played: stopping it at once cut the tap.
            let haptics = self.haptics
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                haptics.stop()
            }
            // VoiceOver goes back to the message it came from, not to the top of the screen.
            let focus = Self.accessibleView(MediaOpenRects.liveView(self.sourceKey))
            self.removeFromSuperview()
            if Self.current === self { Self.current = nil }
            UIAccessibility.post(notification: .screenChanged, argument: focus)
        }
        if fade {
            UIView.animate(withDuration: 0.2, animations: { self.alpha = 0 }, completion: { _ in finish() })
            return
        }
        // The card as it is now (the revealed photo after a reveal, the cover as far as it was rubbed
        // otherwise), for the copy that flies home.
        // ⛔ NO PILL ON THE COPY THAT FLIES HOME (owner 2026-11-30, build 1282: a half-size "Scratch"
        // pill on the bubble with its time gone). The card's pill, drawn into the copy at the card's
        // size, shrank with it and sat on the bubble, over a bubble whose own pill and time are hidden
        // while a copy is up. The copy now carries the cover alone; the bubble's own pill and time
        // come back at full size the moment it lands. Flies with Reduce Motion too, as the photo
        // viewer does.
        // ⛔ AND THEY FADE IN, THEY DO NOT POP (owner 2026-11-30, "open button and timestamp badge is
        // appearing like pop"). The bubble came back in one frame under a copy that was dropped in
        // the next, so its pill and time appeared at once. The copy (the bubble's look, no pill, no
        // time) now fades off the bubble after the landing (`landingFade`): the cover under it is the
        // same, only the pill and the time fade in.
        let pillUp = !pill.isHidden && pill.alpha > 0
        pill.isHidden = true
        let drawn = target == nil ? nil : Self.picture(of: card, onScreen: true, afterUpdates: pillUp)
        guard let home = target, let copy = drawn else {
            UIView.animate(withDuration: 0.15, animations: { self.flyView.alpha = 0 }, completion: { _ in finish() })
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        tiltNow = .zero   // else the next frame rebuilds the old tilt from it
        tiltView.layer.transform = CATransform3DIdentity
        glare.opacity = 0
        CATransaction.commit()
        // Nothing else runs during the flight (ship4 2026-11-29, "not smooth"): the frame loop's work
        // is done (tilt flat, card hidden under the copy), and every frame it ran was one the flight
        // could drop. `finish` stops it again, harmlessly.
        stopLink()
        // ⛔ HOME ON THE PHOTO VIEWER'S FLIGHT (owner 2026-11-30): `MediaOpen.fly` from the card to
        // the bubble, the card's corners going back to the bubble's, on the same spring as the open.
        // The copy is above this session; the card under it goes at once, and the session (frozen
        // chat, dim, X) fades while the copy flies. The landing shows the bubble, then the copy goes.
        // ⛔ AND IT LANDS IN THE BUBBLE'S OWN LOOK (owner 2026-11-30, build 1283: the copy landed
        // "bigger" and then snapped into the bubble). A card still covered flew home wearing the
        // card's look (its blur 8% larger, the Gift's smaller bow, the rubbed patches) and the bubble
        // under it, drawn its own way, took over in one frame at the landing. The copy now fades into
        // the bubble's look (no pill: the bubble's own comes back at its own size) as it flies.
        let homeLook = revealed ? nil : homeLookPicture()
        flyView.alpha = 0
        let flight = MediaOpen.fly(image: copy, from: convert(cardFrame, to: nil), sourceCornerRadius: 22,
                                   to: home, destinationCornerRadius: MediaOpenRects.cornerRadius(sourceKey),
                                   backdropAlpha: 0, landingFade: 0.2) {
            finish()
        }
        if let homeLook {
            DispatchQueue.main.asyncAfter(deadline: .now() + MediaOpen.duration * 0.4) {
                MainActor.assumeIsolated { flight.replace(image: homeLook) }
            }
        }
        if moved {
            UIView.animate(withDuration: MediaOpen.duration) { self.backdrop?.alpha = 0 }
        }
    }

    /// The bubble's cover as the chat draws it (`ScratchBubbleCover`, no pill), at the card's size, for
    /// the copy flying home. Nil when it cannot be drawn.
    private func homeLookPicture() -> UIImage? {
        guard size.width > 1, size.height > 1 else { return nil }
        let v = ScratchBubbleCover(frame: CGRect(origin: .zero, size: size))
        // The Plain cover's dust follows light or dark: drawn as the chat is, though not in a window.
        v.overrideUserInterfaceStyle = traitCollection.userInterfaceStyle
        v.configure(cover: cover, seed: seed, showsPill: false)
        v.setStill(key: seed, sharp: { nil }, rough: { nil })
        v.layoutIfNeeded()
        let image = Self.picture(of: v, onScreen: false)
        v.reset()
        return image
    }

    /// The chat repaints the bubble as a photo once, as early as possible: during the pause after a
    /// reveal, while the bubble is hidden under the card, rather than in the first frame of the
    /// flight back, where the repaint made the flight stutter (owner 2026-11-29).
    private var toldRevealed = false
    private func tellRevealed() {
        guard !toldRevealed else { return }
        toldRevealed = true
        onRevealed()
    }

    /// The view VoiceOver can land on for `v`: itself or the nearest ancestor that is an element.
    private static func accessibleView(_ v: UIView?) -> UIView? {
        var c = v
        while let x = c {
            if x.isAccessibilityElement { return x }
            c = x.superview
        }
        return v
    }

    // MARK: - Touches

    private func touchBegan(_ p: CGPoint) {
        guard !closing else { return }
        if busy {   // still flying in: held for the landing
            pendingBegin = p
            return
        }
        if isGift { giftBegan(p); return }
        hideHint()
        pressed = true
        setFinger(p)
        setGlare(on: true)
        if revealed { return }
        drawing = true
        if pill.alpha > 0 {
            UIView.animate(withDuration: 0.2) {
                self.pill.alpha = 0
                self.pill.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            }
        }
        last = p
        lastMid = p
        queue = []
        let dot = CGMutablePath()
        dot.move(to: p)
        dot.addLine(to: CGPoint(x: p.x + 0.01, y: p.y))
        strokeMask(dot)
        buzz(markAt(p))
    }

    private func touchMoved(_ points: [CGPoint]) {
        if pendingBegin != nil, let p = points.last {
            pendingBegin = p
            return
        }
        if isGift { giftMoved(points); return }
        guard pressed, let p = points.last else { return }
        setFinger(p)
        if drawing { queue.append(contentsOf: points) }
    }

    private func touchEnded() {
        if pendingBegin != nil {   // a tap on the card while it landed: nothing to do
            pendingBegin = nil
            return
        }
        if isGift { giftEnded(release: true); return }
        endStroke(check: true)
    }

    /// The system took the touch (a call, Control Center, the app going inactive): the stroke ends
    /// but the finger was never lifted, so it never reveals; the hint comes back instead.
    private func touchCancelled() {
        pendingBegin = nil
        if isGift { giftEnded(release: false); return }
        let wasDrawing = drawing
        endStroke(check: false)
        if wasDrawing, !revealed, !closing { scheduleHint(after: 1) }
    }

    private func setFinger(_ p: CGPoint) {
        finger = p
        placeGlare(at: p)
        let nx = max(-1, min(1, p.x / max(1, size.width) * 2 - 1))
        let ny = max(-1, min(1, p.y / max(1, size.height) * 2 - 1))
        tiltTarget = CGPoint(x: nx, y: ny)
    }

    /// The light under the finger, sized as the demo's radial gradient: it ends at 42% of the way
    /// to the card's farthest corner, so it is small near the middle and larger near an edge.
    private func placeGlare(at p: CGPoint) {
        let w = size.width, h = size.height
        let far = max(hypot(p.x, p.y), hypot(w - p.x, p.y), hypot(p.x, h - p.y), hypot(w - p.x, h - p.y))
        let r = max(1, far * 0.42)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        glare.bounds = CGRect(x: 0, y: 0, width: r * 2, height: r * 2)
        glare.position = p
        CATransaction.commit()
    }

    private func setGlare(on: Bool) {
        let a = CABasicAnimation(keyPath: "opacity")
        a.fromValue = glare.presentation()?.opacity ?? glare.opacity
        a.toValue = on ? 1 : 0
        a.duration = 0.25
        glare.opacity = on ? 1 : 0
        glare.add(a, forKey: "fade")
    }

    /// The queued samples become one smoothed path (midpoint quadratics), stroked into the mask and
    /// marked on the grid.
    private func flush() {
        guard drawing, !queue.isEmpty else { return }
        let pts = queue
        queue = []
        var a = last, am = lastMid, added = 0
        let path = CGMutablePath()
        for p in pts {
            let m = CGPoint(x: (a.x + p.x) / 2, y: (a.y + p.y) / 2)
            path.move(to: am)
            path.addQuadCurve(to: m, control: a)
            added += markSegment(am, m)
            am = m
            a = p
        }
        strokeMask(path)
        last = a
        lastMid = am
        buzz(added)
        if coverage >= 0.81 { reveal(at: last) }
    }

    private func endStroke(check: Bool) {
        if drawing { flush() }
        let wasDrawing = drawing
        if pressed {
            pressed = false
            setGlare(on: false)
        }
        finger = nil
        tiltTarget = .zero
        guard wasDrawing else { return }
        drawing = false
        let seg = CGMutablePath()
        seg.move(to: lastMid)
        seg.addLine(to: last)
        strokeMask(seg)
        _ = markSegment(lastMid, last)
        guard check, !revealed else { return }
        if coverage >= 0.5 { reveal(at: last) } else { scheduleHint(after: 1) }
    }

    private func strokeMask(_ path: CGPath) {
        guard let ctx = maskContext else { return }
        ctx.saveGState()
        ctx.setBlendMode(.destinationOut)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        // The soft edge first: 54 pt at 25%, then the solid 48 pt core.
        ctx.setStrokeColor(UIColor(white: 0, alpha: 0.25).cgColor)
        ctx.setLineWidth(54)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.setStrokeColor(UIColor.black.cgColor)
        ctx.setLineWidth(48)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()
        maskDirty = true
    }

    // MARK: - Coverage grid

    private func markAt(_ p: CGPoint) -> Int {
        let g = Self.grid, gf = CGFloat(g)
        let w = max(1, size.width), h = max(1, size.height)
        let cx = p.x / w * gf, cy = p.y / h * gf
        let rx = 25 / w * gf, ry = 25 / h * gf
        guard cx + rx >= 0, cy + ry >= 0, cx - rx < gf, cy - ry < gf else { return 0 }
        let i0 = max(0, Int((cx - rx).rounded(.down))), i1 = min(g - 1, Int((cx + rx).rounded(.up)))
        let j0 = max(0, Int((cy - ry).rounded(.down))), j1 = min(g - 1, Int((cy + ry).rounded(.up)))
        guard i0 <= i1, j0 <= j1 else { return 0 }
        var added = 0
        for j in j0...j1 {
            let dy = (CGFloat(j) + 0.5 - cy) / ry
            let dy2 = dy * dy
            if dy2 > 1 { continue }
            for i in i0...i1 {
                let dx = (CGFloat(i) + 0.5 - cx) / rx
                if dx * dx + dy2 <= 1 {
                    let k = j * g + i
                    if cells[k] == 0 { cells[k] = 1; added += 1 }
                }
            }
        }
        marked += added
        return added
    }

    private func markSegment(_ a: CGPoint, _ b: CGPoint) -> Int {
        let d = hypot(b.x - a.x, b.y - a.y)
        let n = max(1, Int((d / 4).rounded(.up)))
        var added = 0
        for i in 1...n {
            let t = CGFloat(i) / CGFloat(n)
            added += markAt(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        return added
    }

    private func cellMarked(_ p: CGPoint) -> Bool {
        let g = Self.grid
        let i = min(g - 1, max(0, Int(p.x / max(1, size.width) * CGFloat(g))))
        let j = min(g - 1, max(0, Int(p.y / max(1, size.height) * CGFloat(g))))
        return cells[j * g + i] == 1
    }

    /// A light tick only when this stroke really took new cover away, at most every 45 ms.
    private var lastBuzz: CFTimeInterval = 0
    private func buzz(_ added: Int) {
        guard added > 0 else { return }
        let now = CACurrentMediaTime()
        guard now - lastBuzz >= 0.045 else { return }
        lastBuzz = now
        haptics.tick()
    }

    // MARK: - Frame loop

    private func startLink() {
        guard link == nil else { return }
        let l = CADisplayLink(target: ScratchLinkProxy(self), selector: #selector(ScratchLinkProxy.fire))
        // 60 Hz at most: a ProMotion screen would otherwise double the mask uploads for nothing.
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        l.add(to: .main, forMode: .common)
        link = l
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    fileprivate func step() {
        let now = CACurrentMediaTime()
        let frames = lastTick == 0 ? 1 : min(4, max(0.25, CGFloat((now - lastTick) * 60)))
        lastTick = now
        closeIfResized()
        if closing, builtSize != (window?.bounds.size ?? bounds.size) { return }
        flush()
        pushMask()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        physics(time: now, frames: frames)
        stepTilt(frames: frames)
        if isGift { stepGift(time: now) }
        if !reduceMotion, now - lastGrain > 0.09, let g = grainLayer, !revealed {
            lastGrain = now
            let t = CGFloat(now)
            g.position = CGPoint(x: size.width / 2 + sin(t * 0.9) * 3, y: size.height / 2 + cos(t * 0.7) * 3)
        }
        CATransaction.commit()
    }

    private func physics(time: CFTimeInterval, frames k: CGFloat) {
        let w = size.width, h = size.height
        let t = CGFloat(time)
        for i in bodies.indices where !bodies[i].gone {
            var b = bodies[i]
            if cellMarked(CGPoint(x: b.x, y: b.y)) {
                bodies[i].gone = true
                fly(b, fromX: finger?.x ?? w / 2, delay: 0)
                continue
            }
            if reduceMotion { continue }
            let tx = b.homeX + sin(t * 0.6 + b.phase) * 0.018 * w
            let ty = b.homeY + cos(t * 0.5 + b.phase * 1.3) * 0.015 * h
            b.vx += (tx - b.x) * 0.012 * k
            b.vy += (ty - b.y) * 0.012 * k
            if let f = finger {
                let dx = b.x - f.x, dy = b.y - f.y
                let d = hypot(dx, dy), rr = 0.26 * w
                if d < rr, d > 0.01 {
                    let p = (1 - d / rr) * 1.1 * (14 / max(1, b.size * 100)) * (w / 100) * k
                    b.vx += dx / d * p
                    b.vy += dy / d * p * 0.75
                }
            }
            let damp = pow(0.88, k)
            b.vx *= damp
            b.vy *= damp
            b.x += b.vx * k
            b.y += b.vy * k
            bodies[i] = b
            b.layer.position = CGPoint(x: b.x, y: b.y)
            let lean = (b.vx / max(1, w) * 100) * 4 * .pi / 180
            b.layer.setAffineTransform(CGAffineTransform(rotationAngle: b.rotation + lean))
        }
    }

    private func stepTilt(frames k: CGFloat) {
        guard cover.themed, !reduceMotion else { return }
        let target = revealed || closing ? .zero : tiltTarget
        let a = min(1, 0.2 * k)
        tiltNow.x += (target.x - tiltNow.x) * a
        tiltNow.y += (target.y - tiltNow.y) * a
        var m = CATransform3DIdentity
        m.m34 = -1 / 1000
        m = CATransform3DRotate(m, -tiltNow.y * 5 * .pi / 180, 1, 0, 0)
        m = CATransform3DRotate(m, tiltNow.x * 5 * .pi / 180, 0, 1, 0)
        tiltView.layer.transform = m
    }

    /// A scratched-over sticker flies off: up a little, then falls away turning (a fade with Reduce
    /// Motion).
    private func fly(_ b: Body, fromX: CGFloat, delay: CFTimeInterval) {
        let l = b.layer
        let begin = CACurrentMediaTime() + delay
        if reduceMotion {
            let a = CABasicAnimation(keyPath: "opacity")
            a.fromValue = 1
            a.toValue = 0
            a.duration = 0.2
            a.beginTime = begin
            a.fillMode = .both
            l.opacity = 0
            l.add(a, forKey: "gone")
            return
        }
        let side: CGFloat = b.x >= fromX ? 1 : -1
        let dx = side * CGFloat.random(in: 18...62)
        let dr = side * CGFloat.random(in: 60...180) * .pi / 180
        let fall = CGFloat.random(in: 110...200)
        let times: [NSNumber] = [0, 0.25, 1]
        func kf(_ path: String, _ values: [CGFloat]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values.map { NSNumber(value: Double($0)) }
            a.keyTimes = times
            return a
        }
        let rot = b.rotation
        let g = CAAnimationGroup()
        g.animations = [
            kf("transform.translation.x", [0, dx * 0.3, dx]),
            kf("transform.translation.y", [0, -16, fall]),
            kf("transform.rotation.z", [rot, rot + dr * 0.25, rot + dr]),
            kf("transform.scale", [1, 1.18, 0.65]),
            kf("opacity", [1, 1, 0]),
        ]
        g.duration = 0.72
        g.beginTime = begin
        g.fillMode = .both
        g.isRemovedOnCompletion = false
        g.timingFunction = CAMediaTimingFunction(controlPoints: 0.35, 0, 0.75, 1)
        l.opacity = 0
        l.add(g, forKey: "gone")
    }

    // MARK: - Reveal

    private func reveal(at p: CGPoint) {
        if isGift { unwrap(); return }   // VoiceOver's "Unwrap photo" comes here too
        guard !revealed else { return }
        revealed = true
        drawing = false
        queue = []
        // As the demo: the press ends with the reveal (glare off, no finger, tilt back to flat).
        if pressed {
            pressed = false
            setGlare(on: false)
        }
        finger = nil
        tiltTarget = .zero
        hideHint()
        caption.text = ""
        haptics.reveal()
        ScratchReveal.mark(cid: cid, mid: mid)
        UIAccessibility.post(notification: .announcement, argument: "Photo revealed")
        UIView.animate(withDuration: 0.28, delay: 0, options: [.curveEaseOut]) {
            self.film.alpha = 0
            self.pill.alpha = 0
        }
        let w = max(1, size.width)
        for i in bodies.indices where !bodies[i].gone {
            bodies[i].gone = true
            let b = bodies[i]
            let d = hypot(b.x - p.x, b.y - p.y) / w * 100
            fly(b, fromX: p.x, delay: reduceMotion ? 0 : CFTimeInterval(d * 2.5 / 1000))
        }
        if !reduceMotion {
            ripple(at: p)
            burst(at: p)
        }
        // The bubble repaints now, under the card, so the flight back has nothing else to do.
        after(0.3) { [weak self] in self?.tellRevealed() }
        after(reduceMotion ? 0.4 : 0.76) { [weak self] in self?.close() }
    }

    private func ripple(at p: CGPoint) {
        let side = size.width * 2.6
        let r = CAShapeLayer()
        r.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        r.position = p
        r.path = UIBezierPath(ovalIn: r.bounds).cgPath
        r.fillColor = UIColor.clear.cgColor
        r.strokeColor = UIColor.white.withAlphaComponent(0.9).cgColor
        r.lineWidth = 2
        r.shadowColor = UIColor.white.cgColor
        r.shadowOpacity = 0.6
        r.shadowRadius = 12
        r.shadowOffset = .zero
        // The ring's own outline as the shadow's shape: without one the shadow is worked out
        // offscreen on every frame of the ripple, the busiest frames of the reveal.
        r.shadowPath = r.path?.copy(strokingWithWidth: 2, lineCap: .round, lineJoin: .round, miterLimit: 1)
        r.opacity = 0
        fxHost.addSublayer(r)
        let s = CABasicAnimation(keyPath: "transform.scale")
        s.fromValue = 0.02
        s.toValue = 1
        let o = CABasicAnimation(keyPath: "opacity")
        o.fromValue = 0.9
        o.toValue = 0
        let g = CAAnimationGroup()
        g.animations = [s, o]
        g.duration = 0.56
        g.timingFunction = CAMediaTimingFunction(controlPoints: 0.2, 0.7, 0.3, 1)
        r.add(g, forKey: "ripple")
        after(0.6) { r.removeFromSuperlayer() }
    }

    private func burst(at p: CGPoint) {
        let set = cover.emoji.isEmpty ? ["✨"] : cover.emoji
        let cw = size.width
        let side = max(14, cw * 0.09)
        for i in 0..<14 {
            let img = ScratchArt.emojiImage(set[i % set.count], side: side)
            let l = CALayer()
            l.contents = img.cgImage
            l.contentsScale = img.scale
            l.contentsGravity = .resizeAspect
            l.bounds = CGRect(x: 0, y: 0, width: side * 1.24, height: side * 1.24)
            l.position = p
            l.opacity = 0
            fxHost.addSublayer(l)
            let angle = CGFloat(i) / 14 * 2 * .pi + CGFloat.random(in: 0...0.4)
            let d = cw * CGFloat.random(in: 0.35...0.65)
            let tx = CABasicAnimation(keyPath: "transform.translation.x")
            tx.fromValue = 0; tx.toValue = cos(angle) * d
            let ty = CABasicAnimation(keyPath: "transform.translation.y")
            ty.fromValue = 0; ty.toValue = sin(angle) * d
            let sc = CABasicAnimation(keyPath: "transform.scale")
            sc.fromValue = 0.3; sc.toValue = 1.1
            let rz = CABasicAnimation(keyPath: "transform.rotation.z")
            rz.fromValue = 0; rz.toValue = CGFloat.random(in: -45...45) * .pi / 180
            let op = CABasicAnimation(keyPath: "opacity")
            op.fromValue = 1; op.toValue = 0
            let g = CAAnimationGroup()
            g.animations = [tx, ty, sc, rz, op]
            g.duration = 0.65 + Double.random(in: 0...0.15)
            g.beginTime = CACurrentMediaTime() + Double(i) * 0.012
            g.fillMode = .both
            g.isRemovedOnCompletion = false
            g.timingFunction = CAMediaTimingFunction(controlPoints: 0.15, 0.8, 0.3, 1)
            l.add(g, forKey: "burst")
        }
    }

    // MARK: - Gift

    private func giftBegan(_ p: CGPoint) {
        guard !revealed else { return }
        hideHint()
        pressed = true
        drawing = true
        springStart = nil
        // Caught while springing back: the pull goes on from where it is, not from 0.
        pullStartY = p.y - pull * pullSpan
        pullStep = Int((pull * 10).rounded(.down))
        pullSample = (p.y, CACurrentMediaTime())
        pullVelocity = 0
    }

    private func giftMoved(_ points: [CGPoint]) {
        guard drawing, !revealed, !closing, let p = points.last else { return }
        let now = CACurrentMediaTime()
        let dt = now - pullSample.t
        if dt > 0.004 {
            let v = (p.y - pullSample.y) / CGFloat(dt)
            pullVelocity = pullVelocity * 0.4 + v * 0.6
            pullSample = (p.y, now)
        }
        setPull((p.y - pullStartY) / pullSpan, tick: true)
        if pull >= 1 { unwrap() }
    }

    /// The finger lifted (`release`) or the system took the touch. A release on a quick flick down
    /// whose projected end (UIKit's fast deceleration, 0.99) reaches the end unwraps; anything else
    /// springs back.
    private func giftEnded(release: Bool) {
        guard drawing else { return }
        drawing = false
        pressed = false
        guard !revealed, !closing else { return }
        // A finger that stopped before lifting has no flick: its last speed is stale.
        let v = CACurrentMediaTime() - pullSample.t < 0.1 ? pullVelocity : 0
        if release, v > 250, pull + v * 0.099 / pullSpan >= 1 {
            unwrap()
            return
        }
        if reduceMotion || pull <= 0 {
            springStart = nil
            setPull(0, tick: false)
        } else {
            springFrom = pull
            springStart = CACurrentMediaTime()
        }
        scheduleHint(after: 1)
    }

    /// Sets the pull (clamped), redraws the tail and bow, and squeezes the box. `tick`: a light rigid
    /// tap on every new tenth (the finger's pull, not the spring back).
    private func setPull(_ value: CGFloat, tick: Bool) {
        let v = max(0, min(1, value))
        let step = Int((v * 10).rounded(.down))
        if step != pullStep {
            if tick { haptics.pullStep() }
            pullStep = step
        }
        pull = v
        giftView?.setPull(v)
        applySqueeze(time: CACurrentMediaTime())
    }

    /// The box squeezes as the ribbon tightens: up to 4% narrower and 2% taller, about the ribbon
    /// crossing, with a slight tremble while it is held (the demo's numbers).
    private func applySqueeze(time: CFTimeInterval) {
        guard !revealed, !closing else { return }
        var s = pull * 0.04
        if !reduceMotion { s += sin(CGFloat(time) * 30) * pull * 0.004 }
        guard s != 0 else {
            card.transform = .identity
            return
        }
        let c = GiftArt.cross(size)
        let dx = c.x - size.width / 2, dy = c.y - size.height / 2
        card.transform = CGAffineTransform(translationX: dx, y: dy)
            .scaledBy(x: 1 - s, y: 1 + s * 0.5)
            .translatedBy(x: -dx, y: -dy)
    }

    /// Per frame: the spring back after an early release (0.3 s, easing out), or the tremble while
    /// the ribbon is held.
    private func stepGift(time: CFTimeInterval) {
        guard !revealed, !closing else { return }
        if let start = springStart {
            let k = min(1, CGFloat((time - start) / 0.3))
            setPull(springFrom * (1 - k) * (1 - k), tick: false)
            if k >= 1 { springStart = nil }
        } else if pull > 0, !reduceMotion {
            applySqueeze(time: time)
        }
    }

    /// ⛔ OPENING THE PRESENT IS A MOMENT (owner 2026-11-30, build 1282: "when I open the gift the
    /// image just appears, no effect"). Build 1282 cleared the red under the paper at the first frame,
    /// so the photo showed between four flat flaps that slid off while fading in a straight line, with
    /// a sprinkle of tiny confetti: on a phone it read as the photo swapping in. With Reduce Motion it
    /// was a bare 0.3 s crossfade. Now, about 1.2 s, all on Core Animation (timed by `beginTime`, so
    /// nothing runs per frame):
    ///   0 s     the box shakes three times as the ribbon gives (three light taps);
    ///   0.3 s   the bow pops up and spins away, the ribbons slide out to the sides;
    ///   0.45 s  the paper tears: the flaps fold out in perspective, a white flash from the middle (a heavy tap);
    ///   0.5 s   confetti, a ring of sparkles and turning light rays; the photo springs up from 85%
    ///           with a soft glow fading (the success buzz).
    /// Reduce Motion: the cover crossfades away with the glow only. The photo is marked revealed for
    /// this account at once; the card stays up until it is closed and flies home into an uncovered bubble.
    ///
    /// ⛔ AND IT MUST PLAY (owner 2026-11-30, build 1283: the bow dropped, then the photo sat at 85% in
    /// a dark frame for ~2 s with no shake, tear, flash, confetti or rays, then jumped to full size).
    /// Every step was timed from a clock read here, as absolute times, and only reached the render
    /// server with the commit at the end of the touch's turn, after the 170 layers of the burst had
    /// been built and the haptics and timers started in that same turn. Any hold-up on the main thread
    /// before that commit put the sequence in the past, so it arrived already over: flaps, bow and
    /// ribbons at their end (gone), the flash and rays faded. Now the burst's layers are built with the
    /// session (`prepareGiftFx`), every step is timed from the commit that carries it
    /// (`GiftTimeline`), the film leaves on that clock too (it was a main-thread timer), the
    /// transaction is flushed at once, and only then does the rest run (the reveal is written to
    /// UserDefaults off the main thread).
    private func unwrap() {
        guard !revealed, !closing else { return }
        revealed = true
        drawing = false
        pressed = false
        springStart = nil
        hideHint()
        caption.text = ""
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        card.transform = .identity
        if reduceMotion {
            giftView?.unwrap(reduceMotion: true)
            glow(begin: 0, duration: 0.6)
            playGiftFx()
            CATransaction.commit()
            UIView.animate(withDuration: 0.35) { self.film.alpha = 0 }
            CATransaction.flush()
            haptics.giftTear()
            after(0.3) { [weak self] in self?.haptics.giftRevealed() }
            afterReveal()
            return
        }
        let tear = GiftWrapView.tearAt
        giftView?.unwrap(reduceMotion: false)
        // The film's red stays under the box while it shakes (no corner of the photo shows), and goes
        // as the paper tears.
        let red = film.layer.backgroundColor
        film.backgroundColor = .clear
        let under = CABasicAnimation(keyPath: "backgroundColor")
        under.fromValue = red
        under.toValue = UIColor.clear.cgColor
        film.layer.add(GiftTimeline.wrap(under, start: tear, duration: 0.12), forKey: "under")
        // The photo waits at 85% under the paper and springs up to full size, past it a little.
        let rise = CASpringAnimation(keyPath: "transform.scale")
        rise.fromValue = 0.85
        rise.toValue = 1
        rise.mass = 1
        rise.stiffness = 170
        rise.damping = 11
        let settle = rise.settlingDuration
        photoView.layer.add(GiftTimeline.wrap(rise, start: tear + 0.05, duration: settle), forKey: "rise")
        // The flaps have gone by 0.95 s; the film (and the paper in it) leaves the card for good at
        // 1.05 s, on the same clock: held on screen until then, gone underneath already.
        film.alpha = 0
        let keep = CABasicAnimation(keyPath: "opacity")
        keep.fromValue = 1
        keep.toValue = 1
        keep.duration = 1.05
        film.layer.add(keep, forKey: "keep")
        playGiftFx()
        CATransaction.commit()
        // On the render server now, before anything else in this turn can hold it back.
        CATransaction.flush()
        haptics.giftShake()
        after(0.1) { [weak self] in self?.haptics.giftShake() }
        after(0.2) { [weak self] in self?.haptics.giftShake() }
        after(tear) { [weak self] in self?.haptics.giftTear() }
        after(tear + 0.1) { [weak self] in self?.haptics.giftRevealed() }
        afterReveal()
    }

    /// The reveal's bookkeeping, once the sequence is on screen. The reveal is written off the main
    /// thread (`ScratchReveal` is locked for that; it reads the signed-in account and writes
    /// UserDefaults). The bubble repaints under the card once the burst is over, as a rubbed reveal
    /// does, so the flight home has nothing else to do and lands on the photo.
    private func afterReveal() {
        let cid = self.cid, mid = self.mid
        DispatchQueue.global(qos: .userInitiated).async { ScratchReveal.mark(cid: cid, mid: mid) }
        UIAccessibility.post(notification: .announcement, argument: "Photo revealed")
        // The Gift stays open after the unwrap (audit A12): VoiceOver reads the photo now, not the
        // wrapped gift, and keeps only Close (the unwrap action did nothing any more). No
        // layout-changed post: it would cut off the announcement above.
        touchPad.accessibilityLabel = "Photo"
        touchPad.accessibilityHint = "Use the Close action to go back to the chat."
        touchPad.accessibilityTraits = [.image]
        touchPad.accessibilityCustomActions = touchPad.accessibilityCustomActions?.filter { $0.name == "Close" }
        after(reduceMotion ? 0.4 : 1.3) { [weak self] in self?.tellRevealed() }
        after(2.2) { [weak self] in
            guard let self else { return }
            for fx in self.giftFx { fx.layer.removeFromSuperlayer() }
            self.giftFx = []
        }
    }

    /// The burst's layers (flash, rays, sparkles, confetti, glow) and their animations, built with the
    /// session so the unwrap only hands each layer its animation. Invisible on the effects host until then.
    private var giftFx: [(layer: CALayer, anim: CAAnimation, key: String)] = []

    private func prepareGiftFx() {
        guard isGift, !reduceMotion, giftFx.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let c = giftView?.crossing ?? GiftArt.cross(size)
        let tear = GiftWrapView.tearAt
        flash(at: c, begin: tear)
        rays(at: c, begin: tear + 0.05)
        sparkleRing(at: c, begin: tear + 0.05)
        confetti(from: c, begin: tear + 0.05)
        glow(begin: tear + 0.05, duration: 0.7)
        CATransaction.commit()
    }

    private func playGiftFx() {
        for fx in giftFx { fx.layer.add(fx.anim, forKey: fx.key) }
    }

    /// A layer of the burst on the effects host, invisible until `playGiftFx` gives it `anim`.
    private func stage(_ l: CALayer, _ anim: CAAnimation, key: String) {
        l.opacity = 0
        fxHost.addSublayer(l)
        giftFx.append((layer: l, anim: anim, key: key))
    }

    /// `begin`: seconds after the commit that plays it (`GiftTimeline`).
    private func fxGroup(_ anims: [CAAnimation], begin: CFTimeInterval, duration: CFTimeInterval,
                         timing: CAMediaTimingFunction? = nil) -> CAAnimationGroup {
        GiftTimeline.step(anims, start: begin, duration: duration, timing: timing)
    }

    /// The white flash from the middle as the paper tears.
    private func flash(at c: CGPoint, begin: CFTimeInterval) {
        let side = max(size.width, size.height) * 1.4
        let l = CAGradientLayer()
        l.type = .radial
        l.colors = [UIColor.white.withAlphaComponent(0.95).cgColor, UIColor.white.withAlphaComponent(0.5).cgColor,
                    UIColor.white.withAlphaComponent(0).cgColor]
        l.locations = [0, 0.3, 1]
        l.startPoint = CGPoint(x: 0.5, y: 0.5)
        l.endPoint = CGPoint(x: 1, y: 1)
        l.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        l.position = c
        l.opacity = 0
        let s = CABasicAnimation(keyPath: "transform.scale")
        s.fromValue = 0.15
        s.toValue = 1
        let o = CAKeyframeAnimation(keyPath: "opacity")
        o.values = [0, 1, 0]
        o.keyTimes = [0, 0.25, 1]
        stage(l, fxGroup([s, o], begin: begin, duration: 0.4, timing: CAMediaTimingFunction(name: .easeOut)), key: "flash")
    }

    /// The soft glow over the photo as it comes up, fading.
    private func glow(begin: CFTimeInterval, duration: CFTimeInterval) {
        let l = CAGradientLayer()
        l.type = .radial
        l.colors = [UIColor.white.withAlphaComponent(0.55).cgColor, UIColor.white.withAlphaComponent(0.15).cgColor]
        l.startPoint = CGPoint(x: 0.5, y: 0.5)
        l.endPoint = CGPoint(x: 1, y: 1)
        l.frame = CGRect(origin: .zero, size: size)
        l.opacity = 0
        let o = CAKeyframeAnimation(keyPath: "opacity")
        o.values = [0, 1, 0]
        o.keyTimes = [0, 0.15, 1]
        stage(l, fxGroup([o], begin: begin, duration: duration, timing: CAMediaTimingFunction(name: .easeOut)), key: "glow")
    }

    /// Light rays from the crossing, turning slowly as they flare and fade (0.8 s).
    private func rays(at c: CGPoint, begin: CFTimeInterval) {
        let side = max(size.width, size.height) * 1.8
        let l = CAGradientLayer()
        l.type = .conic
        var colors: [CGColor] = []
        var stops: [NSNumber] = []
        let n = 14
        for i in 0..<n {
            let a = Double(i) / Double(n)
            colors += [UIColor.white.withAlphaComponent(0.5).cgColor, UIColor.white.withAlphaComponent(0).cgColor]
            stops += [NSNumber(value: a), NSNumber(value: a + 0.5 / Double(n))]
        }
        colors.append(UIColor.white.withAlphaComponent(0.5).cgColor)
        stops.append(1)
        l.colors = colors
        l.locations = stops
        l.startPoint = CGPoint(x: 0.5, y: 0.5)
        l.endPoint = CGPoint(x: 0.5, y: 0)
        l.bounds = CGRect(x: 0, y: 0, width: side, height: side)
        l.position = c
        // Brightest at the middle, gone at the edge.
        let m = CAGradientLayer()
        m.type = .radial
        m.colors = [UIColor.white.cgColor, UIColor.white.withAlphaComponent(0).cgColor]
        m.startPoint = CGPoint(x: 0.5, y: 0.5)
        m.endPoint = CGPoint(x: 1, y: 1)
        m.frame = l.bounds
        l.mask = m
        l.opacity = 0
        let r = CABasicAnimation(keyPath: "transform.rotation.z")
        r.fromValue = 0
        r.toValue = CGFloat.pi / 4
        let s = CABasicAnimation(keyPath: "transform.scale")
        s.fromValue = 0.5
        s.toValue = 1.1
        let o = CAKeyframeAnimation(keyPath: "opacity")
        o.values = [0, 0.9, 0]
        o.keyTimes = [0, 0.25, 1]
        stage(l, fxGroup([r, s, o], begin: begin, duration: 0.8, timing: CAMediaTimingFunction(name: .easeOut)), key: "rays")
    }

    /// A ring of sparkles thrown out from the crossing.
    private func sparkleRing(at c: CGPoint, begin: CFTimeInterval) {
        let cw = size.width
        let count = 12
        for i in 0..<count {
            let r = max(4, cw * CGFloat.random(in: 0.022...0.036))
            let l = CAShapeLayer()
            l.bounds = CGRect(x: -r, y: -r, width: r * 2, height: r * 2)
            l.path = GiftArt.sparklePath(r)
            l.fillColor = (i % 3 == 0 ? GiftArt.ribbonLight : UIColor.white).cgColor
            l.contentsScale = AppWindow.keyWindow?.traitCollection.displayScale ?? 3   // built before it is in a window
            l.position = c
            l.opacity = 0
            let a = CGFloat(i) / CGFloat(count) * 2 * .pi + CGFloat.random(in: -0.15...0.15)
            let d = cw * CGFloat.random(in: 0.3...0.42)
            let tx = CABasicAnimation(keyPath: "transform.translation.x")
            tx.fromValue = 0
            tx.toValue = cos(a) * d
            let ty = CABasicAnimation(keyPath: "transform.translation.y")
            ty.fromValue = 0
            ty.toValue = sin(a) * d
            let sc = CAKeyframeAnimation(keyPath: "transform.scale")
            sc.values = [0.2, 1.2, 0.4]
            sc.keyTimes = [0, 0.4, 1]
            let rz = CABasicAnimation(keyPath: "transform.rotation.z")
            rz.fromValue = 0
            rz.toValue = CGFloat.pi * 0.75
            let o = CAKeyframeAnimation(keyPath: "opacity")
            o.values = [1, 1, 0]
            o.keyTimes = [0, 0.5, 1]
            stage(l, fxGroup([tx, ty, sc, rz, o], begin: begin + Double(i % 3) * 0.02, duration: 0.65,
                             timing: CAMediaTimingFunction(controlPoints: 0.15, 0.8, 0.3, 1)), key: "ring")
        }
    }

    /// 150 pieces of confetti burst from `c` and fall: rects and dots in gold, red, pink, blue and
    /// white; the demo's physics (speed 3 to 10 a frame and a lift of 4, gravity 0.25, drag 0.98, a
    /// life of 84 frames at 60 Hz) scaled to the card's width, each piece fluttering (it turns, and
    /// its width swings as it tumbles). Worked out here once and played as keyframes by the render
    /// server: nothing runs per frame.
    private func confetti(from c: CGPoint, begin: CFTimeInterval) {
        func rgb(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        let colors = [rgb(0xFFD34D), rgb(0xE8344E), rgb(0xFF6B8B), rgb(0x2F7CF6), UIColor.white, rgb(0xFFB703)]
        let k = max(0.9, size.width / 260)
        let frames = 84, every = 4
        let duration = Double(frames) / 60
        for i in 0..<150 {
            let a = CGFloat.random(in: 0..<(2 * .pi))
            let speed = CGFloat.random(in: 3...10)
            var x: CGFloat = 0, y: CGFloat = 0
            var vx = cos(a) * speed, vy = sin(a) * speed - 4
            var r = CGFloat.random(in: 0..<6)
            let spin = CGFloat.random(in: 0.1...0.3) * (Bool.random() ? 1 : -1)
            let flutter = CGFloat.random(in: 0.25...0.5)
            let phase = CGFloat.random(in: 0..<6)
            var life: CGFloat = 1
            var pos: [NSValue] = [], rot: [NSNumber] = [], fade: [NSNumber] = [], wide: [NSNumber] = []
            for f in 0...frames {
                if f % every == 0 {
                    pos.append(NSValue(cgPoint: CGPoint(x: c.x + x * k, y: c.y + y * k)))
                    rot.append(NSNumber(value: Double(r)))
                    fade.append(NSNumber(value: Double(max(0, life))))
                    wide.append(NSNumber(value: Double(abs(cos(CGFloat(f) * flutter + phase)) * 0.85 + 0.15)))
                }
                x += vx
                y += vy
                vy += 0.25
                vx *= 0.98
                r += spin
                life -= 0.012
            }
            let side = CGFloat.random(in: 5...9) * k
            let l = CALayer()
            let dot = i % 3 == 0
            l.bounds = dot ? CGRect(x: 0, y: 0, width: side * 0.7, height: side * 0.7)
                           : CGRect(x: 0, y: 0, width: side, height: side * 0.5)
            if dot { l.cornerRadius = side * 0.35 }
            l.backgroundColor = colors[i % colors.count].cgColor
            l.position = c
            l.opacity = 0
            let p = CAKeyframeAnimation(keyPath: "position")
            p.values = pos
            let rz = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            rz.values = rot
            let o = CAKeyframeAnimation(keyPath: "opacity")
            o.values = fade
            var anims: [CAAnimation] = [p, rz, o]
            if !dot {
                let sx = CAKeyframeAnimation(keyPath: "transform.scale.x")
                sx.values = wide
                anims.append(sx)
            }
            stage(l, fxGroup(anims, begin: begin, duration: duration), key: "confetti")
        }
    }

    /// The ghost hand on the ribbon's tail, pulling it down every 2.6 s (it fades in on the way down
    /// and out on the way back) until a finger takes the ribbon. Reduce Motion: it rests there.
    private func showGiftHint() {
        guard let g = giftView else { return }
        hint.layer.removeAllAnimations()
        let tip = g.convert(g.tailTip, to: card)
        hint.center = CGPoint(x: tip.x + hint.bounds.width * 0.1, y: tip.y + 4 + hint.bounds.height / 2)
        if reduceMotion {
            hint.alpha = 0
            UIView.animate(withDuration: 0.3) { self.hint.alpha = 0.9 }
            return
        }
        hint.alpha = 1
        let ty = CAKeyframeAnimation(keyPath: "transform.translation.y")
        ty.values = [0, 40, 0]
        let op = CAKeyframeAnimation(keyPath: "opacity")
        op.values = [0, 0.9, 0]
        let grp = CAAnimationGroup()
        grp.animations = [ty, op]
        grp.duration = 2.6
        grp.repeatCount = .infinity
        grp.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        hint.layer.add(grp, forKey: "pull")
    }

    // MARK: - Hint

    /// Runs `work` on the main actor after `seconds`.
    private func after(_ seconds: Double, _ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
            work()
        }
    }

    private func scheduleHint(after seconds: Double) {
        hintGen += 1
        let gen = hintGen
        after(seconds) { [weak self] in
            guard let self, self.hintGen == gen, !self.revealed, !self.drawing, !self.closing else { return }
            self.showHint()
        }
    }

    private func showHint() {
        if isGift { showGiftHint(); return }
        hint.layer.removeAllAnimations()
        hint.alpha = 0
        // The hand rubs where the "Scratch" pill sits (audit B10): the hand takes over as the cue,
        // the pill goes as on the first touch, rather than the two drawn one over the other.
        if pill.alpha > 0 {
            UIView.animate(withDuration: 0.2) {
                self.pill.alpha = 0
                self.pill.transform = CGAffineTransform(scaleX: 0.9, y: 0.9)
            }
        }
        UIView.animate(withDuration: 0.3) { self.hint.alpha = 1 }
        let total = 3 * 1.1
        if !reduceMotion {
            let w = hint.bounds.width, h = hint.bounds.height
            let tx = CAKeyframeAnimation(keyPath: "transform.translation.x")
            tx.values = [-0.3 * w, 0.3 * w, -0.3 * w]
            let ty = CAKeyframeAnimation(keyPath: "transform.translation.y")
            ty.values = [0.1 * h, -0.1 * h, 0.1 * h]
            let rz = CAKeyframeAnimation(keyPath: "transform.rotation.z")
            rz.values = [-12 * Double.pi / 180, 10 * Double.pi / 180, -12 * Double.pi / 180]
            let g = CAAnimationGroup()
            g.animations = [tx, ty, rz]
            g.duration = 1.1
            g.repeatCount = 3
            g.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            hint.layer.add(g, forKey: "rub")
        }
        UIView.animate(withDuration: 0.3, delay: total, options: [.allowUserInteraction]) { self.hint.alpha = 0 }
    }

    private func hideHint() {
        hintGen += 1
        hint.layer.removeAllAnimations()
        hint.alpha = 0
    }
}

extension ScratchSessionView: UIGestureRecognizerDelegate {
    /// The tap outside closes only when it is really outside and nothing is going on: not while the
    /// card flies in, not on the card itself, and not while a finger is rubbing (a second finger or
    /// a palm brushing the dim would otherwise close the card mid-stroke and lose the progress).
    // `override`: UIView already declares this selector, and the session is a UIView (CI 2026-11-29).
    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        guard !busy, !pressed, pendingBegin == nil else { return false }
        return !cardFrame.contains(g.location(in: self))
    }
}

/// The card's flat twin that takes the touches (coalesced samples, in card points).
private final class ScratchTouchPad: UIView {
    var onBegan: ((CGPoint) -> Void)?
    var onMoved: (([CGPoint]) -> Void)?
    var onEnded: (() -> Void)?
    var onCancelled: (() -> Void)?
    private weak var tracked: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard tracked == nil, let t = touches.first else { return }
        tracked = t
        onBegan?(t.location(in: self))
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tracked, touches.contains(t) else { return }
        let samples = event?.coalescedTouches(for: t) ?? [t]
        onMoved?(samples.map { $0.location(in: self) })
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tracked, touches.contains(t) else { return }
        tracked = nil
        onEnded?()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = tracked, touches.contains(t) else { return }
        tracked = nil
        onCancelled?()
    }
}

/// Keeps the display link from holding the session.
@MainActor private final class ScratchLinkProxy: NSObject {
    weak var view: ScratchSessionView?
    init(_ view: ScratchSessionView) { self.view = view }
    @objc func fire() { view?.step() }
}

/// Light ticks while new cover comes away, a firmer double on reveal, a soft one on landing.
/// CoreHaptics where the phone has it, the impact generators otherwise.
@MainActor final class ScratchHaptics {
    private var engine: CHHapticEngine?
    private let light = UIImpactFeedbackGenerator(style: .light)
    private let firm = UIImpactFeedbackGenerator(style: .rigid)
    private let soft = UIImpactFeedbackGenerator(style: .soft)
    private let heavy = UIImpactFeedbackGenerator(style: .heavy)
    private let success = UINotificationFeedbackGenerator()

    init() {
        guard CHHapticEngine.capabilitiesForHardware().supportsHaptics, let e = try? CHHapticEngine() else { return }
        e.isAutoShutdownEnabled = true
        e.playsHapticsOnly = true
        e.resetHandler = { [weak e] in try? e?.start() }
        try? e.start()
        engine = e
    }

    func prepare() {
        light.prepare()
        firm.prepare()
        heavy.prepare()
        success.prepare()
    }

    func tick() {
        if !play([(0, 0.5, 0.7)]) { light.impactOccurred(intensity: 0.6) }
    }

    func reveal() {
        if !play([(0, 1, 0.55), (0.07, 0.75, 0.4)]) { firm.impactOccurred() }
    }

    func land() {
        if !play([(0, 0.4, 0.15)]) { soft.impactOccurred(intensity: 0.7) }
    }

    /// The Gift's ribbon: a light rigid tap on each tenth of the pull.
    func pullStep() {
        firm.impactOccurred(intensity: 0.5)
    }

    /// The Gift's box shaking as the ribbon gives: a light tap (three in a row).
    func giftShake() {
        light.impactOccurred(intensity: 0.8)
    }

    /// The Gift's paper tearing: a heavy tap.
    func giftTear() {
        heavy.impactOccurred()
    }

    /// The Gift's photo revealed: the success buzz.
    func giftRevealed() {
        success.notificationOccurred(.success)
    }

    func stop() {
        engine?.stop(completionHandler: nil)
        engine = nil
    }

    /// (time, intensity, sharpness) transients. False when there is no engine or it refused.
    private func play(_ events: [(TimeInterval, Float, Float)]) -> Bool {
        guard let engine else { return false }
        do {
            let evs = events.map { e in
                CHHapticEvent(eventType: .hapticTransient, parameters: [
                    CHHapticEventParameter(parameterID: .hapticIntensity, value: e.1),
                    CHHapticEventParameter(parameterID: .hapticSharpness, value: e.2),
                ], relativeTime: e.0)
            }
            let player = try engine.makePlayer(with: CHHapticPattern(events: evs, parameters: []))
            try player.start(atTime: CHHapticTimeImmediate)
            return true
        } catch {
            return false
        }
    }
}

extension ScratchCard {
    /// The photo under a received card, for the session: memory, then disk, then the sealed file
    /// opened as the viewer opens it. Nil when it cannot be had (the caller says so).
    ///
    /// Ready to draw when it returns (2026-11-29 check): decoded and cut to what the card can show,
    /// and the cover's blurred still made, all off the main thread, so the tap only snapshots and
    /// springs the card.
    static func loadPhoto(_ m: Message, cid: String) async -> UIImage? {
        guard let raw = await rawPhoto(m, cid: cid) else { return nil }
        // The still is keyed as the bubble keys it (`Message.rowId`, the clientId else the id;
        // 2026-11-30 audit A6), so the bubble, the flight and the session share one still. A Gift's
        // paper is opaque: no still is made under it.
        let key = m.rowId
        let wantsStill = ScratchCard.cover(m.scratch)?.isGift != true
        return await Task.detached(priority: .userInitiated) {
            let photo = ScratchCard.preparedPhoto(raw)
            if wantsStill, ScratchStill.cached(key)?.sharp != true,
               let still = ScratchStill.make(from: .image(photo)) {
                ScratchStill.store(still, sharp: true, for: key)
            }
            return photo
        }.value
    }

    /// `loadPhoto`, but nil once `seconds` pass (2026-11-30 audit A11): a read that hangs (a stalled
    /// download, a key fetch that never answers) left the tap's copy and its spinner up for good.
    /// A continuation, not a task group: a group waits for the hung child on exit. Cancelling the
    /// caller cancels the read and answers nil at once.
    static func loadPhoto(_ m: Message, cid: String, within seconds: Double) async -> UIImage? {
        let load = Task { await loadPhoto(m, cid: cid) }
        let once = ScratchLoadOnce()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                once.arm(c)
                Task {
                    let v = await load.value
                    once.finish(v)
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                    if once.finish(nil) { load.cancel() }
                }
            }
        } onCancel: {
            load.cancel()
            once.finish(nil)
        }
    }

    /// Decoded now and no bigger than the card needs (1600 px on the long side; the card is at most
    /// 380 pt wide). A photo from bytes is otherwise decoded at full size on its first draw, on main.
    private static func preparedPhoto(_ image: UIImage) -> UIImage {
        let s = image.size
        let long = max(s.width, s.height)
        guard long > 0 else { return image }
        let k = min(1, 1600 / long)
        let target = CGSize(width: max(1, (s.width * k).rounded()), height: max(1, (s.height * k).rounded()))
        return image.preparingThumbnail(of: target) ?? image
    }

    private static func rawPhoto(_ m: Message, cid: String) async -> UIImage? {
        if let local = m.localImageData, let ui = UIImage(data: local) { return ui }
        guard let s = m.imageUrl, !s.isEmpty else { return nil }
        if let hit = DiskImageCache.shared.memoryImage(s) { return hit }
        if let disk = await DiskImageCache.shared.image(for: s) { return disk }
        guard let cipher = try? await MediaSession.fieldData(s, via: (cid: cid, mid: m.id)) else { return nil }
        let clear: Data
        if let meta = m.enc {
            guard let c = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) else { return nil }
            clear = c
        } else {
            clear = cipher
        }
        guard let raw = UIImage(data: clear) else { return nil }
        // ⛔ KEPT, AS THE BUBBLE'S OWN DOWNLOAD KEEPS IT (2026-11-30 audit A10). With auto-download off
        // (or a photo over its limit) this read is the only copy: it was dropped, so the revealed
        // card flew home onto a bubble still waiting to download, and opening the photo read it a
        // second time. Stored the way `MediaFetch.photoFinisher` stores a chat photo. Nothing shows
        // early: every place that draws it checks `ScratchCard.hidesPhoto` itself.
        let bounded = raw.boundedForDisplay()
        let ready = (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
        DiskImageCache.shared.store(ready, data: clear, for: s, owned: false)
        return raw
    }
}

/// One answer for `ScratchCard.loadPhoto(_:cid:within:)`: the read, the timer or a cancel, whichever
/// comes first. A cancel can come before the continuation exists; its answer waits for `arm`.
private final class ScratchLoadOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var cont: CheckedContinuation<UIImage?, Never>?
    private var done = false
    private var early: UIImage?? = nil

    func arm(_ c: CheckedContinuation<UIImage?, Never>) {
        lock.lock()
        if done, let e = early {
            early = nil
            lock.unlock()
            c.resume(returning: e)
            return
        }
        cont = c
        lock.unlock()
    }

    /// True when this call gave the answer.
    @discardableResult
    func finish(_ v: UIImage?) -> Bool {
        lock.lock()
        guard !done else { lock.unlock(); return false }
        done = true
        if let c = cont {
            cont = nil
            lock.unlock()
            c.resume(returning: v)
        } else {
            early = .some(v)
            lock.unlock()
        }
        return true
    }
}

/// ⛔ THE TAP'S FLIGHT (owner 2026-11-30, build 1282: tapping a Scratch Card the bubble vanished at
/// once, only its time stayed, nothing flew, and the card appeared in the middle about a second
/// later). The flight used to wait for everything: the photo read and decoded off main, the keyboard
/// gate, then on main the chat snapshotted with a forced screen update (`afterScreenUpdates: true`,
/// which put the hidden bubble on screen at once), the whole card built and drawn to a bitmap, and
/// only then the copy. The hole showed for all of that.
///
/// Now, as the photo viewer: on the tap, in the same turn, a copy of the bubble's cover (a live
/// `ScratchBubbleCover` at the card's size, pill included, the same still) is put up scaled onto the
/// bubble, corners and all, and grows to the card's place on the house spring while the chat dims;
/// the bubble is hidden in that same turn, so the copy is always on its hole. When the photo is ready
/// the session goes up under the copy (over the live chat, no snapshot) and the copy goes. A load
/// that fails, a tap on the dim while it waits, or leaving the chat flies the copy back home.
@MainActor final class ScratchOpenFlight: NSObject {
    /// The flight up now (one at a time), until the session has taken over or it has flown home.
    static var pending: ScratchOpenFlight?

    let sourceKey: String
    /// The bubble's rect in window points at the tap.
    let source: CGRect
    /// Where the card rests (window points), as `ScratchSessionView.cardRect` puts it.
    let cardFrame: CGRect
    private(set) var cancelled = false
    /// Called once when a tap on the dim cancels the open (the opener drops its photo read).
    var onUserCancel: (() -> Void)?
    private var claimed = false
    private var landed = false
    private var onLand: (() -> Void)?
    private let bubbleRadius: CGFloat
    private let host = ScratchFlightHost()
    private let dim = UIView()
    private let frameView = UIView()
    private let copy = ScratchBubbleCover(frame: .zero)
    /// Shown only when the photo is still loading a moment after the landing (audit A11): a cached
    /// photo never flashes it.
    private let spinner = UIActivityIndicatorView(style: .medium)
    private var animator: UIViewPropertyAnimator?
    /// The still the copy wears (the bubble's, keyed by the message), and whether it was already the
    /// one made from the photo at the tap (audit B7).
    private var stillKey = ""
    private var startedSharp = false
    /// An in-app group-call ring sends the copy home (audit B5).
    private var ringWatch: AnyCancellable?
    private static let cardRadius: CGFloat = 22
    private static var dimAlpha: CGFloat { ScratchSessionView.dimLevel }   // the session's own dim

    private init(sourceKey: String, source: CGRect, cardFrame: CGRect, bubbleRadius: CGFloat) {
        self.sourceKey = sourceKey
        self.source = source
        self.cardFrame = cardFrame
        self.bubbleRadius = bubbleRadius
        super.init()
    }

    /// Starts the copy out of the bubble `sourceKey`. Nil (nothing hidden, nothing up) when the
    /// bubble is not on screen or a session is already up: the session then opens as before.
    static func begin(cover: ScratchCover, seed: String, sourceKey: String) -> ScratchOpenFlight? {
        guard pending == nil, !ScratchSessionView.isOpen, let window = AppWindow.keyWindow,
              let source = ScratchSessionView.bubbleRect(sourceKey, in: window) else { return nil }
        let card = ScratchSessionView.cardRect(in: window.bounds, safe: window.safeAreaInsets,
                                               image: nil, source: source)
        guard card.width > 1, card.height > 1 else { return nil }
        let f = ScratchOpenFlight(sourceKey: sourceKey, source: source, cardFrame: card,
                                  bubbleRadius: MediaOpenRects.cornerRadius(sourceKey))
        pending = f
        f.start(in: window, cover: cover, seed: seed)
        return f
    }

    /// The copy, scaled and moved so it sits exactly on `rect` (window points).
    private func transform(onto rect: CGRect) -> CGAffineTransform {
        let s = rect.width / max(1, cardFrame.width)
        return CGAffineTransform(translationX: rect.midX - cardFrame.midX, y: rect.midY - cardFrame.midY)
            .scaledBy(x: s, y: s)
    }

    private func start(in window: UIWindow, cover: ScratchCover, seed: String) {
        host.frame = window.bounds
        host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.accessibilityViewIsModal = true
        dim.frame = host.bounds
        dim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dim.backgroundColor = UIColor.black.withAlphaComponent(Self.dimAlpha)
        dim.alpha = 0
        dim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapDim)))
        host.addSubview(dim)

        frameView.bounds = CGRect(origin: .zero, size: cardFrame.size)
        frameView.center = CGPoint(x: cardFrame.midX, y: cardFrame.midY)
        frameView.clipsToBounds = true
        frameView.layer.cornerCurve = .continuous
        frameView.layer.cornerRadius = Self.cardRadius
        frameView.isUserInteractionEnabled = true   // a touch on the waiting card does nothing
        // VoiceOver: the waiting card says what it is waiting for, and the escape gesture flies it home.
        frameView.isAccessibilityElement = true
        frameView.accessibilityLabel = "Loading photo"
        frameView.accessibilityTraits = [.updatesFrequently]
        host.onEscape = { [weak self] in self?.tapDim() }
        copy.frame = frameView.bounds
        // The pill as the bubble wears it ("Scratch", or the Gift's "Open"). The Gift's card has none
        // (it is opened by pulling the ribbon), so on the Gift it fades out on the way.
        copy.configure(cover: cover, seed: seed, showsPill: true)
        // The bubble's own still (made when the bubble was drawn), never the photo.
        copy.setStill(key: seed, sharp: { nil }, rough: { nil })
        stillKey = seed
        startedSharp = ScratchStill.cached(seed)?.sharp == true
        frameView.addSubview(copy)
        copy.layoutIfNeeded()
        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.center = CGPoint(x: frameView.bounds.midX, y: frameView.bounds.maxY - 36)
        frameView.addSubview(spinner)
        // It turns into the card's own look on the way (`setSessionLook`), so the hand-over to the
        // session at the landing changes nothing on screen.
        copy.prepareSessionLook()
        host.addSubview(frameView)

        let s = source.width / max(1, cardFrame.width)
        frameView.transform = transform(onto: source)
        // ⛔ THE PILL DOES NOT JUMP AT THE TAP (owner 2026-11-30, the pill and time "like pop"). The
        // copy is the card scaled down onto the bubble, and its pill shrank with it: at the tap the
        // bubble's pill became a smaller one in one frame. Drawn at 1 / s, it is the bubble's pill
        // exactly, and grows into the card's along the flight.
        copy.pillScale = 1 / max(0.01, s)
        let gift = cover.isGift
        window.addSubview(host)
        // The same turn as the copy: the bubble is never hidden with nothing over its place.
        MediaSourceVisibility.shared.hide(sourceKey)
        UIAccessibility.post(notification: .screenChanged, argument: frameView)
        ringWatch = Self.groupRingUp { [weak self] in self?.cancel() }

        // The corners: the bubble's at the start (in the copy's own, scaled-down units), the card's at rest.
        let r = CABasicAnimation(keyPath: "cornerRadius")
        r.fromValue = bubbleRadius / max(0.01, s)
        r.toValue = Self.cardRadius
        r.duration = MediaOpen.duration
        r.timingFunction = CAMediaTimingFunction(name: .easeOut)
        frameView.layer.add(r, forKey: "cornerRadius")
        let a = UIViewPropertyAnimator(duration: MediaOpen.duration, timingParameters: MediaOpen.spring)
        a.addAnimations { [frameView, dim, copy] in
            frameView.transform = .identity
            copy.setSessionLook(true)
            copy.pillScale = 1
            if gift { copy.setPillAlpha(0) }
            dim.alpha = 1
        }
        a.addCompletion { [weak self] _ in self?.didLand() }
        animator = a
        a.startAnimation()
        // Lands exactly once, even when the animator's completion never comes (the app sent away).
        DispatchQueue.main.asyncAfter(deadline: .now() + MediaOpen.duration + 0.6) { [weak self] in
            MainActor.assumeIsolated { self?.didLand() }
        }
    }

    private func didLand() {
        guard !landed, !cancelled else { return }
        landed = true
        animator = nil
        let f = onLand
        onLand = nil
        f?()
        // Still waiting for the photo a moment after the landing: say so.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, !self.cancelled, !self.claimed else { return }
                self.spinner.startAnimating()
            }
        }
    }

    /// Still up in `window` (not flown home, not taken away with its window).
    func isUp(in window: UIWindow) -> Bool { !cancelled && host.window === window }

    /// The session takes over: `ready` (which puts the session under the copy) runs once the copy
    /// has landed, and the copy goes a turn later, when the card under it has been drawn.
    func handOff(_ ready: @escaping () -> Void) {
        guard !cancelled, !claimed else { return }
        claimed = true
        let go: () -> Void = { [weak self] in
            guard let self else { return }
            self.spinner.stopAnimating()
            self.ringWatch?.cancel()
            self.ringWatch = nil
            let put: () -> Void = { [weak self] in
                guard let self else { return }
                ready()
                // The session's dim is under the copy now at the same level: this one goes in the
                // same frame, so the chat is never dimmed twice (the "sometimes dark" open).
                self.dim.alpha = 0
                let host = self.host
                Task { @MainActor in
                    host.removeFromSuperview()
                    if ScratchOpenFlight.pending === self { ScratchOpenFlight.pending = nil }
                }
            }
            if self.sharpenStill() {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { MainActor.assumeIsolated { put() } }
            } else {
                put()
            }
        }
        if landed { go() } else { onLand = go }
    }

    /// ⛔ THE COPY WEARS THE CARD'S STILL BEFORE IT GOES (2026-11-30 audit B7). A card received before
    /// its photo had loaded wears the rough still (the inline thumbnail or the blurhash); the photo
    /// read for the session then makes the sharp still, and the session's cover is drawn from that, so
    /// the hand-over swapped the blur's colours and shapes in one frame. The copy now cross-fades to
    /// the sharp still first (0.2 s), then the session goes under it. True when it is fading.
    private func sharpenStill() -> Bool {
        guard !startedSharp, ScratchStill.cached(stillKey)?.sharp == true else { return false }
        let key = stillKey
        guard host.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            copy.setStill(key: key, sharp: { nil }, rough: { nil })
            return false
        }
        UIView.transition(with: copy, duration: 0.2, options: [.transitionCrossDissolve]) { [copy] in
            copy.setStill(key: key, sharp: { nil }, rough: { nil })
        }
        return true
    }

    /// An in-app group-call invitation (`IncomingGroupCallLayer`, drawn inside the root view, so under
    /// anything put straight on the window) is up or comes up: `fire` runs once for it.
    static func groupRingUp(_ fire: @escaping @MainActor () -> Void) -> AnyCancellable {
        let s = GroupCallService.shared
        return s.$incomingInvite.combineLatest(s.$groupRingScreen)
            .map { invite, ring in CallFeatures.groupCalls && (invite != nil || ring != nil) }
            .removeDuplicates()
            .filter { $0 }
            .receive(on: DispatchQueue.main)
            .sink { _ in MainActor.assumeIsolated { fire() } }
    }

    /// Puts `v` (the session) right under the copy.
    func putUnder(_ v: UIView) {
        guard let parent = host.superview else {
            // The copy's host left its window (rare): the session still goes up on the key window,
            // or the bubble would stay hidden with nothing on screen.
            let window = UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
            if let window {
                v.frame = window.bounds
                window.addSubview(v)
            }
            return
        }
        v.frame = parent.bounds
        parent.insertSubview(v, belowSubview: host)
    }

    @objc private func tapDim() {
        let hook = onUserCancel
        onUserCancel = nil
        cancel()
        hook?()
    }

    /// Flies the copy back into its bubble (or fades it where the bubble cannot be found) and gives
    /// the bubble back. Nothing once the session has taken over.
    func cancel() {
        guard !cancelled, !claimed else { return }
        cancelled = true
        onLand = nil
        spinner.stopAnimating()
        ringWatch?.cancel()
        ringWatch = nil
        host.isUserInteractionEnabled = false
        animator?.stopAnimation(true)   // stays where it is now, on screen
        animator = nil
        let key = sourceKey
        let host = self.host
        let done: () -> Void = { [weak self] in
            if MediaSourceVisibility.shared.hiddenId == key { MediaSourceVisibility.shared.reveal() }
            if let self, ScratchOpenFlight.pending === self { ScratchOpenFlight.pending = nil }
            // The bubble is back under the copy; the copy fades off it (0.2 s) rather than going in
            // one frame, so the bubble's time (not on the copy) fades in instead of popping.
            UIView.animate(withDuration: host.alpha > 0 ? 0.2 : 0, animations: { host.alpha = 0 },
                           completion: { _ in host.removeFromSuperview() })
        }
        guard let window = host.window, let target = ScratchSessionView.bubbleRect(key, in: window) else {
            // No bubble to land on: it comes back where it is, and the copy fades over it.
            if MediaSourceVisibility.shared.hiddenId == key { MediaSourceVisibility.shared.reveal() }
            UIView.animate(withDuration: 0.2, animations: { host.alpha = 0 }, completion: { _ in done() })
            return
        }
        let s = target.width / max(1, cardFrame.width)
        let now = frameView.layer.presentation()?.cornerRadius ?? frameView.layer.cornerRadius
        frameView.layer.removeAnimation(forKey: "cornerRadius")
        let end = bubbleRadius / max(0.01, s)
        let r = CABasicAnimation(keyPath: "cornerRadius")
        r.fromValue = now
        r.toValue = end
        r.duration = MediaOpen.duration
        r.timingFunction = CAMediaTimingFunction(name: .easeOut)
        frameView.layer.cornerRadius = end
        frameView.layer.add(r, forKey: "cornerRadius")
        let a = UIViewPropertyAnimator(duration: MediaOpen.duration, timingParameters: MediaOpen.spring)
        let to = transform(onto: target)
        a.addAnimations { [frameView, dim, copy] in
            frameView.transform = to
            copy.setSessionLook(false)   // home in the bubble's own look
            copy.pillScale = 1 / max(0.01, s)   // and the bubble's own pill, at its own size
            copy.setPillAlpha(1)
            dim.alpha = 0
        }
        a.addCompletion { _ in done() }
        a.startAnimation()
    }
}

/// The flight's full-screen host: VoiceOver's escape (two-finger scrub) flies the copy home, as a
/// tap on the dim does.
private final class ScratchFlightHost: UIView {
    var onEscape: (() -> Void)?
    override func accessibilityPerformEscape() -> Bool {
        guard let onEscape else { return false }
        onEscape()
        return true
    }
}
