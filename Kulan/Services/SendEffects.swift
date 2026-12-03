import Foundation
import UIKit
import CoreImage
import FirebaseFunctions

/// One of the four message send effects (Fariin Plus `sendEffects`, owner 2026-11-19). The raw
/// value is what the message carries in `fx`, the same four ids on both apps and the server.
enum SendEffect: String, CaseIterable {
    case hearts, confetti, balloons
    /// ⛔ FIREWORKS KEEPS THE ID "sparkles" (owner 2026-11-20 replaced Sparkles with Fireworks).
    /// The server's `plusEffects` names an effect only when its id is in a fixed list (functions
    /// lib/plus.js `FX_IDS`: hearts, confetti, balloons, sparkles), and messages already sent carry
    /// "sparkles". So the id on the wire stays; only the label, icon and drawing changed.
    case fireworks = "sparkles"
    /// ⛔ THE BUBBLE EFFECTS (owner 2026-11-29, added after the first four, same menu, same look).
    /// These move the message's own bubble instead of drawing over the screen (`BubbleEffects`).
    /// An older build reads an id it does not know as no effect at all (`Message` drops it), so it
    /// shows a plain bubble.
    case slam, loud
    /// Invisible Ink: the words stay under dust until rubbed, every time (`InkCoverView`). It is
    /// drawn by the row from the message's `fx`, nothing plays at the send or the arrival.
    case ink
    /// Echo (owner 2026-11-29): copies of the message's bubble fly across the screen from right to
    /// left, in many sizes, for about three seconds. A screen effect, but it needs the bubble's
    /// picture, so it starts from the row like the bubble effects (`BubbleEffects`).
    case echo

    var title: String {
        switch self {
        case .hearts: return "Hearts"
        case .confetti: return "Confetti"
        case .balloons: return "Balloons"
        case .fireworks: return "Fireworks"
        case .slam: return "Slam"
        case .loud: return "Loud"
        case .ink: return "Invisible Ink"
        case .echo: return "Echo"
        }
    }

    var symbol: String {
        switch self {
        case .hearts: return "heart.fill"
        case .confetti: return "party.popper.fill"
        case .balloons: return "balloon.fill"
        case .fireworks: return "fireworks"
        case .slam: return "arrow.down.to.line"
        case .loud: return "speaker.wave.3.fill"
        case .ink: return "eye.slash.fill"
        case .echo: return "square.stack.fill"
        }
    }

    /// Played on the message's own bubble in the list (`BubbleEffects`), not in the effect window.
    var onBubble: Bool {
        switch self {
        case .slam, .loud: return true
        default: return false
        }
    }

    /// Started from the message's row in the list (`BubbleEffects`): the bubble effects, and Echo,
    /// which copies the bubble's picture.
    var needsRow: Bool { onBubble || self == .echo }

    /// The four that draw over the whole screen with no message of their own: the Plus feature
    /// preview plays these, as it always has.
    static let screenFour: [SendEffect] = [.hearts, .confetti, .balloons, .fireworks]

    /// What the Send with Effect menu offers (owner 2026-11-29: Echo, Invisible Ink and Loud taken
    /// out). Their cases stay so a message sent with one by an older build still plays.
    static let menu: [SendEffect] = [.hearts, .confetti, .balloons, .fireworks, .slam]

    /// The menu row's picture; a symbol this system does not have falls back to sparkles.
    var menuImage: UIImage? {
        UIImage(systemName: symbol) ?? UIImage(systemName: "sparkles")
    }
}

/// What holding Send offers: nothing, the four effects, or the locked row that opens the Plus page.
enum SendEffectsOffer: Equatable {
    case none, on, locked
}

/// ⛔ SEND EFFECTS: WHO SEES THEM (owner 2026-11-19, contract v1, feature `sendEffects`).
///
/// The sender picks an effect by holding Send. The message carries `fx` as a plain field beside the
/// text, like the bubble style (`bs`), so it reads the same in an end-to-end 1:1, a sealed group
/// and a plain group. The sender's own phone plays it once, at the tap.
///
/// A receiver plays it once, the first time the message is on screen while it is new: in the
/// unread block when the chat opens, or arriving live while the chat is open. Never on scroll-back,
/// never twice (ids played are kept on this phone, the newest 400).
///
/// The receiving phone does not trust `fx`: any app can write it. Before anything plays it asks the
/// `plusEffects` callable, which reads the message from the database and names it only when its
/// author is allowed to see Plus and has sendEffects on. So a modified app gets no effect shown on
/// anyone's phone. The receiver may be anyone; the answer is only "play this", nothing about Plus.
@MainActor
enum SendEffects {
    private static let playedKey = "sendEffects.played.v1"
    private static let keep = 400
    /// Only messages sent in the last 3 days count as new.
    private static let freshFor: TimeInterval = 3 * 24 * 3600
    private static var played: [String]?

    private static func playedList() -> [String] {
        if let played { return played }
        let list = UserDefaults.standard.stringArray(forKey: playedKey) ?? []
        played = list
        return list
    }

    private static func markPlayed(_ keys: [String]) {
        var list = playedList()
        let have = Set(list)
        for k in keys where !have.contains(k) { list.append(k) }
        if list.count > keep { list.removeFirst(list.count - keep) }
        played = list
        UserDefaults.standard.set(list, forKey: playedKey)
    }

    /// Sign-out (SessionWipe): the next account starts with nothing remembered.
    static func reset() {
        played = []
        UserDefaults.standard.removeObject(forKey: playedKey)
    }

    /// New messages now on screen in chat `cid`, oldest first. Those from someone else that carry an
    /// effect, were not played before and are recent are checked with the server in one ask; the
    /// newest one it names plays, if `stillShowing` says the chat is still in front. Each one is
    /// remembered at once, so it never plays twice, answer or not.
    static func consider(cid: String, messages: [Message], me: String,
                         stillShowing: @escaping @MainActor () -> Bool) {
        let seen = Set(playedList())
        let now = Date()
        let picks = messages.filter { m in
            guard let fx = m.fx, SendEffect(rawValue: fx) != nil else { return false }
            return !m.deleted && m.sendState == nil && !m.authorId.isEmpty && m.authorId != me
                && now.timeIntervalSince(m.createdAt) < freshFor
                && !seen.contains(cid + "/" + m.id)
        }
        guard !picks.isEmpty else { return }
        let ids = Array(picks.suffix(20)).map(\.id)
        markPlayed(picks.map { cid + "/" + $0.id })
        Task { @MainActor in
            var play: [String: String] = [:]
            do {
                let r = try await Functions.functions(region: "me-central1")
                    .httpsCallable("plusEffects").call(["cid": cid, "mids": ids])
                play = ((r.data as? [String: Any])?["play"] as? [String: String]) ?? [:]
            } catch {
                return   // offline or refused: no effect, and it is not asked again
            }
            guard let id = ids.last(where: { play[$0] != nil }),
                  let effect = play[id].flatMap(SendEffect.init(rawValue:)),
                  stillShowing(), UIApplication.shared.applicationState == .active else { return }
            Self.play(effect, mid: id, cid: cid)
        }
    }

    /// Plays `effect` for message `mid` of chat `cid`: a bubble effect on that message's bubble in
    /// the list (`BubbleEffects`), any other over the whole screen.
    static func play(_ effect: SendEffect, mid: String, cid: String) {
        if effect == .ink { return }   // the row draws it (`InkCoverView`)
        if effect.needsRow {
            BubbleEffects.play(effect, mid: mid, cid: cid)
        } else {
            play(effect)
        }
    }

    // MARK: - Drawing

    /// Plays `effect` over the whole screen for two to five seconds (Balloons is the longest).
    /// Touches pass through. With
    /// Reduce Motion on nothing moves: nothing is shown.
    ///
    /// ⛔ ITS OWN WINDOW, ABOVE EVERYTHING (owner 2026-11-20, build 1236: "completely not working").
    /// It used to be a view added to whatever window answered `isKeyWindow` at the moment the Send
    /// menu's row was picked. That is the moment the system menu is still on screen, and the keyboard
    /// windows sit above the app's window, so the effect could land in the wrong window or under the
    /// keys and menu. Now it gets a window of its own one level above the highest window on screen,
    /// never key (the field keeps its keyboard), that refuses every touch (the chat stays usable).
    static func play(_ effect: SendEffect) {
        guard !UIAccessibility.isReduceMotionEnabled, !effect.needsRow, effect != .ink else { return }
        EffectPlayer.start(effect)
    }

    /// Echo: `picture` (the message's bubble, drawn at `frame` in window coordinates) flies across
    /// the screen in about thirty copies. Reduce Motion: nothing is shown, like the other screen
    /// effects.
    static func playEcho(_ picture: UIImage, from frame: CGRect) {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        EffectPlayer.start(.echo, echo: (picture, frame))
    }

    /// The Fariin Plus feature preview: the same effect, drawn inside `view` (its size, its light or
    /// dark) instead of over the whole screen. Returns what stops it early (the preview went away).
    /// Reduce Motion: nothing is shown, as for a real message.
    @discardableResult
    static func play(_ effect: SendEffect, in view: UIView) -> () -> Void {
        guard !UIAccessibility.isReduceMotionEnabled, !effect.needsRow, effect != .ink else { return {} }
        let player = EffectPlayer.start(effect, in: view)
        return { [weak player] in player?.stop() }
    }
}

// MARK: - The effect's window

/// A window that only draws: never key, and every touch falls through to the windows below.
private final class EffectWindow: UIWindow {
    override var canBecomeKey: Bool { false }
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }

    static func make() -> EffectWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return nil }
        let w = EffectWindow(windowScene: scene)
        // One above the highest window showing (the keyboard's, a menu's), never below the alert level.
        var top = UIWindow.Level.alert.rawValue
        for other in scene.windows where other !== w && !other.isHidden { top = max(top, other.windowLevel.rawValue) }
        w.windowLevel = UIWindow.Level(rawValue: top + 1)
        // The app's own Light/Dark choice lives on its main window (set there by the Appearance
        // setting), not on the screen. A new window would follow the system instead, so the effect
        // copies the app window's style and draws its art for the chat actually on screen.
        let host = scene.windows.first(where: { $0 !== w && !($0 is EffectWindow) && $0.isKeyWindow && $0.windowLevel == .normal })
            ?? scene.windows.first(where: { $0 !== w && !($0 is EffectWindow) && $0.windowLevel == .normal })
        if let host { w.overrideUserInterfaceStyle = host.traitCollection.userInterfaceStyle }
        w.frame = scene.coordinateSpace.bounds
        w.backgroundColor = .clear
        w.isOpaque = false
        w.isUserInteractionEnabled = false
        w.accessibilityElementsHidden = true
        w.rootViewController = EffectRoot()
        w.isHidden = false   // ⛔ NOT makeKeyAndVisible: the field must keep its keyboard
        return w
    }
}

/// Root of the effect's window. Draws nothing and answers nothing about the status bar (UIKit takes
/// that from the key window, which this never is).
private final class EffectRoot: UIViewController {
    override func loadView() {
        let v = UIView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        view = v
    }
}

// MARK: - Particles

/// How a piece is drawn each frame.
private enum FXLook {
    case heart, confetti, balloon, rocket, ember, spark, flash, crackle, echo
}

/// One piece of an effect: a layer moved by hand every frame with simple physics (gravity or lift,
/// air drag, a side-to-side sway), so the motion has weight instead of a straight line. Its picture
/// is drawn once (`Art`, cached); per frame only position, transform and opacity change.
private struct Particle {
    let layer: CALayer
    let look: FXLook
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    /// Seconds after the start before it shows.
    let delay: CFTimeInterval
    /// Seconds it lives once shown.
    let life: CFTimeInterval
    /// Size (1 = the picture's own size).
    let size: CGFloat
    /// Peak opacity.
    var opacity: CGFloat = 1
    /// Downward pull in points/s² (negative = lift).
    var gravity: CGFloat = 0
    /// Air drag per second; `fallDrag` (when >= 0) replaces it while falling, so paper flutters.
    var drag: CGFloat = 0
    var fallDrag: CGFloat = -1
    var angle: CGFloat = 0
    var spin: CGFloat = 0
    var sway: CGFloat = 0
    var swayFreq: CGFloat = 0
    var swayPhase: CGFloat = 0
    var flipSpeed: CGFloat = 0
    var flipPhase: CGFloat = 0
    /// Index of the piece it starts from (a rocket for its sparks): on its first frame it moves to
    /// where that piece was last drawn. -1 = none.
    var parent: Int = -1
    /// Confetti: light, middle and dark shade of the same piece, swapped as it turns over.
    var shades: [CGImage] = []
    var shade = -1
    /// Balloons: the string, a shape sublayer hanging from the knot whose curve is redrawn each
    /// frame, and its length in the balloon's own points.
    var string: CAShapeLayer?
    var stringLength: CGFloat = 0
    var started = false
    var ended = false
    /// Where it was last drawn (what a child starts from).
    var drawn: CGPoint = .zero

    init(layer: CALayer, look: FXLook, x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat,
         delay: CFTimeInterval, life: CFTimeInterval, size: CGFloat) {
        self.layer = layer
        self.look = look
        self.x = x
        self.y = y
        self.vx = vx
        self.vy = vy
        self.delay = delay
        self.life = life
        self.size = size
        self.drawn = CGPoint(x: x, y: y)
    }

    mutating func advance(dt: CGFloat) {
        let d = (fallDrag >= 0 && vy > 0) ? fallDrag : drag
        let k = CGFloat(exp(Double(-d * dt)))
        vx *= k
        vy = vy * k + gravity * dt
        x += vx * dt
        y += vy * dt
    }

    mutating func draw(age: CFTimeInterval) {
        let a = CGFloat(age), life = CGFloat(self.life)
        let u = min(max(a / max(life, 0.001), 0), 1)
        let swing = sin(swayFreq * a + swayPhase)
        var sx = size, sy = size
        var alpha: CGFloat = 1
        var rotation = angle + spin * a
        switch look {
        case .heart:
            // Pops in with a little overshoot, beats softly, leans with its sway.
            let k = Particle.backOut(min(a / 0.35, 1)) * (1 + 0.06 * sin(a * 9 + flipPhase))
            sx *= k
            sy *= k
            rotation += 0.22 * swing
            alpha = Particle.fade(a, life, inTime: 0.06, outPart: 0.3)
        case .confetti:
            // Turns over about its long side; the face goes darker as it turns away from the light.
            let c = cos(flipPhase + flipSpeed * a)
            sx *= abs(c) < 0.08 ? (c < 0 ? -0.08 : 0.08) : c
            let s = c > 0.45 ? 0 : (c > -0.45 ? 1 : 2)
            if s != shade, shades.count == 3 {
                shade = s
                layer.contents = shades[s]
            }
            alpha = Particle.fade(a, life, inTime: 0.02, outPart: 0.2)
        case .balloon:
            // Tips a little toward the way it is swaying; the string hangs straight down against
            // that tilt and its lower part follows the sway late, so it trails and waves.
            let lean = 0.07 * cos(swayFreq * a + swayPhase)
            rotation += lean
            if let line = string {
                line.transform = CATransform3DMakeRotation(-lean, 0, 0, 1)
                line.path = Particle.stringPath(length: stringLength, age: a, sway: sway, freq: swayFreq,
                                                phase: swayPhase, wave: flipPhase, size: size)
            }
            // Starts below the screen and ends above it: only a short fade at the very top.
            alpha = Particle.fade(a, life, inTime: 0.05, outPart: 0.05)
        case .rocket:
            // Points where it flies; the head flickers like a burning fuse.
            rotation = atan2(vy, vx) + .pi / 2
            alpha = min(a / 0.05, 1) * (0.85 + 0.15 * sin(a * 50))
        case .ember:
            sx *= 1 - 0.6 * u
            sy *= 1 - 0.6 * u
            alpha = pow(1 - u, 1.4)
        case .spark:
            // A streak along its flight, longer while fast; it shimmers as it dies.
            let speed = hypot(vx, vy)
            rotation = atan2(vy, vx) + .pi / 2
            let shrink = 1 - 0.5 * u
            sx *= shrink
            sy *= shrink * (1 + min(speed / 260, 1.6))
            alpha = pow(1 - u, 1.2)
            if u > 0.6 { alpha *= 0.55 + 0.45 * sin(a * 48 + swayPhase) }
        case .echo:
            // A copy of the bubble gliding straight across: in fast, steady, out at the end.
            alpha = Particle.fade(a, life, inTime: life * 0.08, outPart: 0.15)
        case .flash:
            let k = 0.5 + (1 - (1 - u) * (1 - u))
            sx *= k
            sy *= k
            alpha = (1 - u) * (1 - u)
        case .crackle:
            // Dark until the burst opens, then pops on and off.
            if a < 0.45 {
                alpha = 0
            } else {
                let on: CGFloat = sin(a * 70 + swayPhase) > 0.1 ? 1 : 0.15
                alpha = on * max(0, 1 - (a - 0.45) / max(life - 0.45, 0.001))
                sx *= 0.7 + 0.3 * on
                sy *= 0.7 + 0.3 * on
            }
        }
        let pos = CGPoint(x: x + sway * swing, y: y)
        drawn = pos
        layer.position = pos
        var t = CATransform3DMakeRotation(rotation, 0, 0, 1)
        t = CATransform3DScale(t, sx, sy, 1)
        layer.transform = t
        layer.opacity = Float(max(0, min(1, alpha * opacity)))
    }

    static func fade(_ a: CGFloat, _ life: CGFloat, inTime: CGFloat, outPart: CGFloat) -> CGFloat {
        let fadeIn = inTime > 0 ? min(a / inTime, 1) : 1
        let outStart = life * (1 - outPart)
        let fadeOut = a > outStart ? max(0, 1 - (a - outStart) / max(life - outStart, 0.001)) : 1
        return max(0, min(1, fadeIn * fadeOut))
    }

    /// Ease-out with a small overshoot: 0 → 1.1 → 1.
    static func backOut(_ x: CGFloat) -> CGFloat {
        let c1: CGFloat = 1.70158
        let c3 = c1 + 1
        let p = x - 1
        return 1 + c3 * p * p * p + c1 * p * p
    }

    /// A balloon's string at `age`, in the balloon's own points, from the knot (0, 0) straight down
    /// `length`. A point lower on the string sits where the knot's sway had it up to 0.45 s ago, so
    /// the end trails the swing; a soft wave travels down it on top of that.
    static func stringPath(length: CGFloat, age a: CGFloat, sway: CGFloat, freq: CGFloat,
                           phase: CGFloat, wave: CGFloat, size: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.move(to: .zero)
        let n = 12
        let now = sin(freq * a + phase)
        let k = 1 / max(size, 0.01)   // screen points to the balloon's own (it is drawn scaled)
        var prev = CGPoint.zero
        for i in 1...n {
            let f = CGFloat(i) / CGFloat(n)
            let trail = sway * (sin(freq * (a - 0.45 * f) + phase) - now) * k
            let wiggle = length * 0.045 * f * sin(f * 2 * .pi * 1.4 - a * 5 + wave)
            let pt = CGPoint(x: trail + wiggle, y: length * f)
            path.addQuadCurve(to: CGPoint(x: (prev.x + pt.x) / 2, y: (prev.y + pt.y) / 2), control: prev)
            prev = pt
        }
        path.addLine(to: prev)
        return path
    }
}

/// `hex` as an opaque colour.
private func fxColor(_ hex: UInt) -> UIColor {
    UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
}

/// Runs one effect: builds its pieces, steps them on the display's clock, then takes the window down.
@MainActor
private final class EffectPlayer: NSObject {
    private static var running: [EffectPlayer] = []

    static func start(_ effect: SendEffect, echo: (UIImage, CGRect)? = nil) {
        // Two at once at most (two effects arriving together); the older one makes room.
        if running.count >= 2, let oldest = running.first { oldest.finish() }
        guard let window = EffectWindow.make(), let root = window.rootViewController?.view else { return }
        let p = EffectPlayer(effect: effect, window: window, root: root)
        p.echo = echo
        running.append(p)
        p.begin()
    }

    /// The Plus preview's player: drawn into `host`, sized to it, with no window of its own. Not in
    /// `running`, so a preview never takes the place of a real message's effect; its display link
    /// keeps it alive until it ends.
    static func start(_ effect: SendEffect, in host: UIView) -> EffectPlayer {
        let p = EffectPlayer(effect: effect, window: nil, root: host)
        p.begin()
        return p
    }

    /// Ends it now (the preview left the screen).
    func stop() { finish() }

    private let effect: SendEffect
    /// Nil for the Plus preview, which draws into a view of the page instead.
    private let window: UIWindow?
    private let root: UIView
    private var parts: [Particle] = []
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var lastTime: CFTimeInterval = 0
    private var total: CFTimeInterval = 2.5
    private var dark = false
    private var resignObserver: NSObjectProtocol?
    /// Echo's picture of the bubble and where the bubble is (window coordinates).
    private var echo: (UIImage, CGRect)?

    private init(effect: SendEffect, window: UIWindow?, root: UIView) {
        self.effect = effect
        self.window = window
        self.root = root
        super.init()
    }

    private func begin() {
        if let window {
            let size = window.bounds.size
            let scale = max(window.traitCollection.displayScale, window.windowScene?.screen.scale ?? 2, 1)
            dark = window.overrideUserInterfaceStyle == .unspecified
                ? window.traitCollection.userInterfaceStyle == .dark
                : window.overrideUserInterfaceStyle == .dark
            makeParts(size, scale)
        } else {
            // The preview's own view: its size and its light or dark.
            let scale = max(root.traitCollection.displayScale, root.window?.windowScene?.screen.scale ?? 2, 1)
            dark = root.traitCollection.userInterfaceStyle == .dark
            makeParts(root.bounds.size, scale)
        }
        startClock()
    }

    private func makeParts(_ size: CGSize, _ scale: CGFloat) {
        switch effect {
        case .hearts: makeHearts(size, scale)
        case .confetti: makeConfetti(size, scale)
        case .balloons: makeBalloons(size, scale)
        case .fireworks: makeFireworks(size, scale)
        case .echo: makeEcho(size, scale)
        case .slam, .loud, .ink: break   // played on the bubble (`BubbleEffects`), never in this window
        }
        total = (parts.map { $0.delay + $0.life }.max() ?? 0) + 0.05
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for p in parts {
            p.layer.opacity = 0
            p.layer.position = CGPoint(x: p.x, y: p.y)
            root.layer.addSublayer(p.layer)
        }
        CATransaction.commit()
    }

    private func startClock() {
        // Leaving the app ends it at once: it never sits over the app switcher's picture.
        resignObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
        startTime = CACurrentMediaTime()
        lastTime = startTime
        let l = CADisplayLink(target: self, selector: #selector(step(_:)))
        l.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        l.add(to: .main, forMode: .common)
        link = l
    }

    @objc private func step(_ l: CADisplayLink) {
        let now = CACurrentMediaTime()
        let dt = CGFloat(min(max(now - lastTime, 0), 1.0 / 30))
        lastTime = now
        let t = now - startTime
        guard t < total else { finish(); return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in parts.indices {
            let age = t - parts[i].delay
            if age < 0 || parts[i].ended { continue }
            if age > parts[i].life {
                parts[i].ended = true
                parts[i].layer.opacity = 0
                continue
            }
            if !parts[i].started {
                parts[i].started = true
                let from = parts[i].parent
                if from >= 0, from < i {
                    let o = parts[from].drawn
                    parts[i].x = o.x
                    parts[i].y = o.y
                }
            }
            parts[i].advance(dt: dt)
            parts[i].draw(age: age)
        }
        CATransaction.commit()
    }

    private func finish() {
        link?.invalidate()
        link = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        for p in parts { p.layer.removeFromSuperlayer() }
        parts = []
        window?.isHidden = true
        window?.rootViewController = nil
        Self.running.removeAll { $0 === self }
        // The big balloon bodies (7 colours, about 4.7 MB at 3x) are not kept after the effect:
        // a layer still playing holds its own picture, and drawing them again costs a few ms.
        Art.dropBalloons()
    }

    private func layer(_ image: UIImage, anchor: CGPoint = CGPoint(x: 0.5, y: 0.5), glow: Bool = false) -> CALayer {
        let l = CALayer()
        l.contents = image.cgImage
        l.contentsScale = image.scale
        l.bounds = CGRect(origin: .zero, size: image.size)
        l.anchorPoint = anchor
        // Light that adds up where sparks cross. Only on a dark screen: on a light one it would wash
        // out to white, so there the pictures carry a deeper colour instead.
        if glow && dark { l.compositingFilter = "screenBlendMode" }
        return l
    }

    private static func r(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat { CGFloat.random(in: lo...hi) }
    private static func rt(_ lo: Double, _ hi: Double) -> CFTimeInterval { Double.random(in: lo...hi) }

    // MARK: Echo: copies of the bubble flying right to left, near ones big and on top.

    private func makeEcho(_ s: CGSize, _ scale: CGFloat) {
        guard let echo else { return }
        let (picture, from) = echo
        guard picture.size.width > 1, picture.size.height > 1 else { return }
        let n = s.width < 420 ? 30 : 38
        var pieces: [Particle] = []
        for i in 0..<n {
            let first = i == 0
            // Most copies small, a few big (the square of a random number leans low).
            let k: CGFloat = first ? 1 : 0.45 + Self.r(0, 1) * Self.r(0, 1) * 2.1 + Self.r(0, 0.3)
            let w = picture.size.width * k
            // The first one is the message itself, leaving its place up and to the left.
            let y0 = first ? from.midY : 30 + Self.r(0, 1) * max(1, s.height - 110)
            let y1 = first ? from.midY - 120 : y0 + Self.r(-45, 45)
            let x0 = first ? from.midX : s.width + 10 + Self.r(0, 60) + w / 2
            let x1 = -w / 2 - 40
            let life = 1.1 + 0.7 * Self.rt(0, 1) / Double(k + 0.4)
            var p = Particle(layer: layer(picture), look: .echo, x: x0, y: y0,
                             vx: (x1 - x0) / CGFloat(life), vy: (y1 - y0) / CGFloat(life),
                             delay: first ? 0 : 0.06 + Double(i) / Double(n) * 1.0 + Self.rt(0, 0.15),
                             life: life, size: k)
            p.opacity = 0.96
            pieces.append(p)
        }
        // Bigger copies are nearer: added last, drawn on top.
        parts.append(contentsOf: pieces.sorted { $0.size < $1.size })
    }

    // MARK: Hearts: glossy hearts rising from the bottom, far ones small and soft, near ones crisp.

    private func makeHearts(_ s: CGSize, _ scale: CGFloat) {
        let palette = [0xFF2D55, 0xFF4F7B, 0xE5193F, 0xFF7A9C].map(fxColor)
        // Far layer first, so it sits behind: smaller, slower, out of focus, a little see-through.
        for _ in 0..<10 {
            guard let c = palette.randomElement() else { continue }
            var p = Particle(layer: layer(Art.heart(c, side: 26, blur: 2.4, scale: scale)), look: .heart,
                             x: s.width * Self.r(0.04, 0.96), y: s.height * Self.r(0.8, 1.0) + 30,
                             vx: Self.r(-20, 20), vy: -Self.r(300, 420),
                             delay: Self.rt(0, 0.35), life: Self.rt(2.0, 2.25), size: Self.r(0.7, 1.0))
            p.opacity = 0.55
            p.gravity = -90
            p.drag = 0.5
            p.sway = Self.r(6, 14)
            p.swayFreq = Self.r(2, 3.5)
            p.swayPhase = Self.r(0, .pi * 2)
            p.angle = Self.r(-0.2, 0.2)
            p.flipPhase = Self.r(0, .pi * 2)
            parts.append(p)
        }
        // Near layer: half from across the bottom, half from where the message goes.
        for i in 0..<18 {
            guard let c = palette.randomElement() else { continue }
            let fromSend = i % 2 == 0
            var p = Particle(layer: layer(Art.heart(c, side: 46, blur: 0, scale: scale)), look: .heart,
                             x: fromSend ? s.width * Self.r(0.55, 0.92) : s.width * Self.r(0.06, 0.94),
                             y: fromSend ? s.height * Self.r(0.8, 0.88) : s.height + Self.r(10, 50),
                             vx: Self.r(-90, 90), vy: -Self.r(520, 860),
                             delay: Self.rt(0, 0.4), life: Self.rt(1.9, 2.2), size: Self.r(0.55, 1.15))
            p.gravity = -160
            p.drag = 0.9
            p.sway = Self.r(10, 26)
            p.swayFreq = Self.r(2.5, 4.5)
            p.swayPhase = Self.r(0, .pi * 2)
            p.angle = Self.r(-0.25, 0.25)
            p.spin = Self.r(-0.25, 0.25)
            p.flipPhase = Self.r(0, .pi * 2)
            parts.append(p)
        }
    }

    // MARK: Confetti: two bursts from the bottom corners; air brings it fluttering down.

    private func makeConfetti(_ s: CGSize, _ scale: CGFloat) {
        let colors = [0xFF4554, 0xFF9F1A, 0xFFD933, 0x4CD964, 0x0590F7, 0x9E66FF, 0xFF66BF, 0x33D9D9].map(fxColor)
        // Every colour and shape in its three shades, drawn once.
        var kinds: [(shape: Art.PieceShape, shades: [CGImage])] = []
        for c in colors {
            for shape in Art.PieceShape.allCases {
                let imgs = (0..<3).compactMap { Art.piece(c, shape, shade: $0, scale: scale).cgImage }
                if imgs.count == 3 { kinds.append((shape: shape, shades: imgs)) }
            }
        }
        guard !kinds.isEmpty else { return }
        for (start, perSide, power) in [(0.0, 70, CGFloat(1)), (0.32, 40, CGFloat(0.85))] {
            for i in 0..<(perSide * 2) {
                guard let kind = kinds.randomElement() else { continue }
                let fromLeft = i % 2 == 0
                let tilt = Self.r(0.12, 0.55)   // from straight up, toward the middle
                let speed = Self.r(1700, 2600) * power
                let l = CALayer()
                l.contents = kind.shades[1]
                l.contentsScale = scale
                l.bounds = CGRect(x: 0, y: 0, width: CGFloat(kind.shades[1].width) / scale,
                                  height: CGFloat(kind.shades[1].height) / scale)
                var p = Particle(layer: l, look: .confetti,
                                 x: fromLeft ? -6 : s.width + 6, y: s.height * Self.r(0.86, 0.94),
                                 vx: (fromLeft ? 1 : -1) * sin(tilt) * speed, vy: -cos(tilt) * speed,
                                 delay: start + Self.rt(0, 0.1),
                                 life: start > 0 ? Self.rt(1.75, 2.0) : Self.rt(1.9, 2.2), size: Self.r(0.8, 1.15))
                p.shades = kind.shades
                p.shade = 1
                p.gravity = 1500
                p.drag = 2.0
                p.fallDrag = 5.2
                p.angle = Self.r(0, .pi * 2)
                p.spin = kind.shape == .curl ? Self.r(-9, 9) : Self.r(-5, 5)
                p.flipSpeed = kind.shape == .curl ? Self.r(4, 8) : Self.r(7, 15)
                p.flipPhase = Self.r(0, .pi * 2)
                p.sway = Self.r(4, 14)
                p.swayFreq = Self.r(3, 7)
                p.swayPhase = Self.r(0, .pi * 2)
                parts.append(p)
            }
        }
    }

    // MARK: Balloons: about twenty big glossy balloons rising over the whole screen, each on a long
    // wavy string, swaying side to side, and floating off the top.

    private func makeBalloons(_ s: CGSize, _ scale: CGFloat) {
        let colors = [0xF2283B, 0xFFC81E, 0x1E7BF0, 0xFF8A1E, 0x2EC45A, 0x8E4BE8, 0xFF5FA8].map(fxColor)
        let count = s.width < 420 ? 20 : 22
        // Balloons 70...140 pt wide on a phone; smaller in a small view (the Plus preview).
        let fit = min(1, max(0.45, min(s.width, s.height) / 390))
        let bodyW = Art.balloonBody.width, bodyH = Art.balloonBody.height
        let stringLength: CGFloat = 170
        // The Plus preview moves on to the next effect after 2.8 s (`PlusFeaturePreviews`
        // `effectGap`), so there the same rise is played quicker and ends in about 2.75 s.
        let quick = window == nil
        let timeK = quick ? 0.58 : 1.0
        let spread = quick ? 0.35 : 1.0
        // Lanes across the full width, shuffled, so they spread out but in no order.
        let lanes = (0..<count).map { (CGFloat($0) + 0.5) / CGFloat(count) }.shuffled()
        var pieces: [Particle] = []
        for i in 0..<count {
            let color = colors[i % colors.count]
            let body = Art.balloon(color, scale: scale)
            let l = layer(body, anchor: CGPoint(x: 0.5, y: (bodyH / 2) / body.size.height))
            let line = CAShapeLayer()
            line.contentsScale = scale
            line.position = CGPoint(x: body.size.width / 2, y: body.size.height - 1)
            line.fillColor = nil
            line.strokeColor = Art.mix(color, .black, 0.38).cgColor
            line.lineWidth = 1.6
            line.lineCap = .round
            line.lineJoin = .round
            l.addSublayer(line)
            // 0 = the smallest, 1 = the biggest; bigger ones are nearer and rise a little faster.
            let near = Self.r(0, 1)
            let size = (70 + 70 * near) / bodyW * fit
            let x = s.width * (0.04 + 0.92 * lanes[i]) + Self.r(-0.4, 0.4) * s.width / CGFloat(count)
            // From just under the bottom edge until the string's end is past the top.
            let y0 = s.height + (bodyH / 2 + 8) * size + Self.r(0, 40)
            let y1 = -(bodyH / 2 + Art.balloonKnot + stringLength) * size - 8
            let life = min(4.0, max(3.0, 3.9 - 0.8 * Double(near) + Self.rt(-0.15, 0.15))) * timeK
            let t = CGFloat(life)
            // Gentle lift: starts at 80% of the average speed and speeds up to arrive on time.
            let d = y1 - y0
            var p = Particle(layer: l, look: .balloon, x: x, y: y0, vx: Self.r(-6, 6), vy: 0.8 * d / t,
                             delay: Double(i) / Double(count) * spread + Self.rt(0, 0.08), life: life, size: size)
            p.gravity = 0.4 * d / (t * t)
            p.sway = Self.r(8, 18) * fit
            p.swayFreq = Self.r(1.6, 2.4)
            p.swayPhase = Self.r(0, .pi * 2)
            p.angle = Self.r(-0.06, 0.06)
            p.flipPhase = Self.r(0, .pi * 2)
            p.string = line
            p.stringLength = stringLength
            pieces.append(p)
        }
        // Bigger balloons are nearer: added last, drawn on top.
        parts.append(contentsOf: pieces.sorted { $0.size < $1.size })
    }

    // MARK: Fireworks: rockets climb from the bottom on a faint trail and burst into glowing sparks.

    private func makeFireworks(_ s: CGSize, _ scale: CGFloat) {
        let light = !dark
        let blue = fxColor(0x0590F7)
        let white = light ? fxColor(0xBFE3FF) : UIColor.white   // white on a white screen would vanish
        let accents = [0xFFD60A, 0xFF5E7A, 0x34E0A1, 0xB38CFF, 0xFF9F0A].map(fxColor).shuffled()
        let g: CGFloat = 2200
        let launches: [CFTimeInterval] = Bool.random() ? [0, 0.22, 0.45, 0.68] : [0, 0.18, 0.36, 0.55, 0.72]
        let count = launches.count
        let lanes = (0..<count).map { (CGFloat($0) + 0.5) / CGFloat(count) }.shuffled()
        let blueSpark = Art.spark(blue, light: light, scale: scale)
        let whiteSpark = Art.spark(white, light: light, scale: scale)
        for (n, start) in launches.enumerated() {
            let accent = accents[n % accents.count]
            let accentSpark = Art.spark(accent, light: light, scale: scale)
            let bx = s.width * (0.12 + 0.76 * lanes[n]) + Self.r(-12, 12)
            let by = s.height * Self.r(0.16, 0.4)
            let x0 = min(max(bx + Self.r(-50, 50), 20), s.width - 20)
            let y0 = s.height + 12
            // Launched just hard enough to stop at the burst point: v² = 2 g h.
            let vy0 = -sqrt(2 * g * max(y0 - by, 40))
            let flight = CFTimeInterval(-vy0 / g)
            let rocketImg = Art.rocket(Art.mix(accent, .white, 0.5), light: light, scale: scale)
            var rocket = Particle(layer: layer(rocketImg, anchor: CGPoint(x: 0.5, y: 5 / rocketImg.size.height), glow: true),
                                  look: .rocket, x: x0, y: y0, vx: (bx - x0) / CGFloat(flight), vy: vy0,
                                  delay: start, life: flight, size: 1)
            rocket.gravity = g
            let ri = parts.count
            parts.append(rocket)
            // The trail: embers dropped where the rocket is, fading as they fall.
            let emberImg = Art.spark(Art.mix(accent, .white, 0.6), light: light, scale: scale)
            var k: CFTimeInterval = 0.03
            while k < flight - 0.02 {
                var e = Particle(layer: layer(emberImg, glow: true), look: .ember, x: x0, y: y0,
                                 vx: Self.r(-25, 25), vy: Self.r(40, 110),
                                 delay: start + k, life: Self.rt(0.3, 0.45), size: Self.r(0.4, 0.6))
                e.parent = ri
                e.opacity = 0.55
                e.gravity = 300
                e.drag = 2
                parts.append(e)
                k += 0.04
            }
            let burstAt = start + flight
            // The flash where it bursts.
            var flash = Particle(layer: layer(Art.flash(accent, light: light, scale: scale), glow: true), look: .flash,
                                 x: bx, y: by, vx: 0, vy: 0, delay: burstAt, life: 0.3, size: 1)
            flash.parent = ri
            flash.opacity = dark ? 0.9 : 0.55
            parts.append(flash)
            // The sphere of sparks: an even ring with a few slower ones inside, so it reads round.
            let sparks = 40
            let base = Self.r(330, 430)
            for j in 0..<sparks {
                let dir = CGFloat(j) / CGFloat(sparks) * .pi * 2 + Self.r(-0.08, 0.08)
                let speed = base * (j % 3 == 0 ? Self.r(0.45, 0.7) : Self.r(0.88, 1.05))
                let roll = j % 20
                let img = roll < 8 ? blueSpark : (roll < 13 ? whiteSpark : accentSpark)
                var p = Particle(layer: layer(img, glow: true), look: .spark, x: bx, y: by,
                                 vx: cos(dir) * speed, vy: sin(dir) * speed,
                                 delay: burstAt, life: Self.rt(0.85, 1.0), size: Self.r(0.8, 1.1))
                p.parent = ri
                p.gravity = 260
                p.drag = 1.7
                p.swayPhase = Self.r(0, .pi * 2)
                parts.append(p)
            }
            // The crackle: small glints that light up late, on and off, as the burst opens.
            let crackleImg = Art.crackle(light ? accent : UIColor.white, scale: scale)
            for _ in 0..<12 {
                let dir = Self.r(0, .pi * 2)
                let speed = base * Self.r(0.5, 0.95)
                var p = Particle(layer: layer(crackleImg, glow: true), look: .crackle, x: bx, y: by,
                                 vx: cos(dir) * speed, vy: sin(dir) * speed,
                                 delay: burstAt, life: Self.rt(0.95, 1.1), size: Self.r(0.7, 1.1))
                p.parent = ri
                p.gravity = 260
                p.drag = 1.7
                p.swayPhase = Self.r(0, .pi * 2)
                parts.append(p)
            }
        }
    }
}

// MARK: - The pictures

/// Every sprite is drawn once and kept (per colour, size and screen scale), so a second effect
/// costs no drawing at all.
@MainActor
private enum Art {
    enum PieceShape: Int, CaseIterable { case strip, square, dot, curl }

    private static var cache: [String: UIImage] = [:]
    private static let blurContext = CIContext(options: nil)

    private static func cached(_ key: String, _ scale: CGFloat, _ make: () -> UIImage) -> UIImage {
        let k = key + "@" + String(format: "%.2f", Double(scale))
        if let hit = cache[k] { return hit }
        let img = make()
        cache[k] = img
        return img
    }

    /// Frees the cached balloon bodies (the only large sprites). See `EffectPlayer.finish`.
    static func dropBalloons() {
        cache = cache.filter { !$0.key.hasPrefix("balloon2/") }
    }

    private static func render(_ size: CGSize, _ scale: CGFloat, _ draw: (CGContext) -> Void) -> UIImage {
        let f = UIGraphicsImageRendererFormat()
        f.scale = scale
        f.opaque = false
        return UIGraphicsImageRenderer(size: size, format: f).image { ctx in draw(ctx.cgContext) }
    }

    private static func gradient(_ colors: [UIColor], _ locations: [CGFloat]) -> CGGradient? {
        CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                   colors: colors.map { $0.cgColor } as CFArray, locations: locations)
    }

    private static func key(_ c: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        return String(format: "%.3f,%.3f,%.3f", Double(r), Double(g), Double(b))
    }

    /// The picture softened, as if out of focus.
    private static func blurred(_ img: UIImage, radius: CGFloat) -> UIImage {
        guard let cg = img.cgImage else { return img }
        let input = CIImage(cgImage: cg)
        let out = input.clampedToExtent().applyingGaussianBlur(sigma: Double(radius * img.scale)).cropped(to: input.extent)
        guard let res = blurContext.createCGImage(out, from: input.extent) else { return img }
        return UIImage(cgImage: res, scale: img.scale, orientation: .up)
    }

    // MARK: Hearts

    private static func heartPath(_ r: CGRect) -> UIBezierPath {
        let w = r.width, h = r.height, x = r.minX, y = r.minY
        let p = UIBezierPath()
        p.move(to: CGPoint(x: x + w * 0.5, y: y + h * 0.95))
        p.addCurve(to: CGPoint(x: x, y: y + h * 0.3),
                   controlPoint1: CGPoint(x: x + w * 0.2, y: y + h * 0.75),
                   controlPoint2: CGPoint(x: x, y: y + h * 0.55))
        p.addArc(withCenter: CGPoint(x: x + w * 0.25, y: y + h * 0.3), radius: w * 0.25,
                 startAngle: .pi, endAngle: 0, clockwise: true)
        p.addArc(withCenter: CGPoint(x: x + w * 0.75, y: y + h * 0.3), radius: w * 0.25,
                 startAngle: .pi, endAngle: 0, clockwise: true)
        p.addCurve(to: CGPoint(x: x + w * 0.5, y: y + h * 0.95),
                   controlPoint1: CGPoint(x: x + w, y: y + h * 0.55),
                   controlPoint2: CGPoint(x: x + w * 0.8, y: y + h * 0.75))
        p.close()
        return p
    }

    /// A glossy heart: lit from the top left, darker below, a soft shadow, a sharp shine.
    static func heart(_ color: UIColor, side: CGFloat, blur: CGFloat, scale: CGFloat) -> UIImage {
        cached("heart/\(key(color))/\(side)/\(blur)", scale) {
            let pad: CGFloat = 6 + blur * 2
            let size = CGSize(width: side + pad * 2, height: side + pad * 2)
            let img = render(size, scale) { cg in
                let r = CGRect(x: pad, y: pad, width: side, height: side)
                let path = heartPath(r)
                cg.saveGState()
                cg.setShadow(offset: CGSize(width: 0, height: side * 0.06), blur: side * 0.12,
                             color: mix(color, .black, 0.6).withAlphaComponent(0.35).cgColor)
                color.setFill()
                path.fill()
                cg.restoreGState()
                cg.saveGState()
                path.addClip()
                if let g = gradient([mix(color, .white, 0.35), color, mix(color, .black, 0.32)], [0, 0.45, 1]) {
                    cg.drawLinearGradient(g, start: CGPoint(x: r.minX + side * 0.3, y: r.minY),
                                          end: CGPoint(x: r.midX + side * 0.2, y: r.maxY), options: [])
                }
                if let g = gradient([UIColor(white: 1, alpha: 0.45), UIColor(white: 1, alpha: 0)], [0, 1]) {
                    let c = CGPoint(x: r.minX + side * 0.3, y: r.minY + side * 0.3)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: side * 0.32, options: [])
                }
                // A darker edge, inside only (the clip cuts the outer half of the stroke).
                mix(color, .black, 0.45).withAlphaComponent(0.35).setStroke()
                path.lineWidth = max(1, side * 0.05)
                path.stroke()
                cg.restoreGState()
                // The shine on the left lobe, and a small glint on the right.
                cg.saveGState()
                cg.translateBy(x: r.minX + side * 0.27, y: r.minY + side * 0.24)
                cg.rotate(by: -0.6)
                UIColor(white: 1, alpha: 0.8).setFill()
                UIBezierPath(ovalIn: CGRect(x: -side * 0.09, y: -side * 0.05, width: side * 0.18, height: side * 0.1)).fill()
                cg.restoreGState()
                UIColor(white: 1, alpha: 0.55).setFill()
                UIBezierPath(ovalIn: CGRect(x: r.minX + side * 0.68, y: r.minY + side * 0.17,
                                            width: side * 0.07, height: side * 0.07)).fill()
            }
            return blur > 0 ? blurred(img, radius: blur) : img
        }
    }

    // MARK: Confetti

    /// One confetti piece in one of three shades (0 lit, 1 plain, 2 turned away).
    static func piece(_ color: UIColor, _ shape: PieceShape, shade: Int, scale: CGFloat) -> UIImage {
        cached("piece/\(key(color))/\(shape.rawValue)/\(shade)", scale) {
            let c = shade == 0 ? mix(color, .white, 0.28) : (shade == 1 ? color : mix(color, .black, 0.3))
            let size: CGSize
            switch shape {
            case .strip: size = CGSize(width: 6, height: 14)
            case .square: size = CGSize(width: 9, height: 9)
            case .dot: size = CGSize(width: 8, height: 8)
            case .curl: size = CGSize(width: 18, height: 10)
            }
            return render(size, scale) { cg in
                let r = CGRect(origin: .zero, size: size)
                switch shape {
                case .strip, .square:
                    let path = UIBezierPath(roundedRect: r.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.2)
                    c.setFill()
                    path.fill()
                    // A paper sheen across the face.
                    if shade != 2, let g = gradient([UIColor(white: 1, alpha: 0.35), UIColor(white: 1, alpha: 0)], [0, 1]) {
                        cg.saveGState()
                        path.addClip()
                        cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: size.width, y: size.height * 0.6), options: [])
                        cg.restoreGState()
                    }
                case .dot:
                    c.setFill()
                    UIBezierPath(ovalIn: r.insetBy(dx: 0.5, dy: 0.5)).fill()
                    if shade != 2 {
                        UIColor(white: 1, alpha: 0.4).setFill()
                        UIBezierPath(ovalIn: CGRect(x: size.width * 0.22, y: size.height * 0.18,
                                                    width: size.width * 0.3, height: size.height * 0.3)).fill()
                    }
                case .curl:
                    let w = size.width, h = size.height
                    let p = UIBezierPath()
                    p.move(to: CGPoint(x: 2, y: h / 2))
                    for i in 1...24 {
                        let f = CGFloat(i) / 24
                        p.addLine(to: CGPoint(x: 2 + (w - 4) * f, y: h / 2 + (h / 2 - 2) * sin(f * 2 * .pi * 1.25)))
                    }
                    p.lineWidth = 2.6
                    p.lineCapStyle = .round
                    p.lineJoinStyle = .round
                    c.setStroke()
                    p.stroke()
                }
            }
        }
    }

    // MARK: Balloons

    /// The balloon body's size before scaling, and the knot's height under it.
    static let balloonBody = CGSize(width: 120, height: 146)
    static let balloonKnot: CGFloat = 10

    /// A glossy balloon: an egg-shaped body, wider at the top, lit from the upper left with a soft
    /// white shine, and a small triangle knot underneath (the string is a shape layer of its own so
    /// it can wave).
    static func balloon(_ color: UIColor, scale: CGFloat) -> UIImage {
        cached("balloon2/\(key(color))", scale) {
            let w = balloonBody.width, h = balloonBody.height
            return render(CGSize(width: w, height: h + balloonKnot), scale) { cg in
                let body = UIBezierPath()
                body.move(to: CGPoint(x: w / 2, y: 1))
                body.addCurve(to: CGPoint(x: w - 1, y: h * 0.40),
                              controlPoint1: CGPoint(x: w * 0.78, y: 1), controlPoint2: CGPoint(x: w - 1, y: h * 0.17))
                body.addCurve(to: CGPoint(x: w / 2, y: h - 1),
                              controlPoint1: CGPoint(x: w - 1, y: h * 0.68), controlPoint2: CGPoint(x: w * 0.64, y: h * 0.93))
                body.addCurve(to: CGPoint(x: 1, y: h * 0.40),
                              controlPoint1: CGPoint(x: w * 0.36, y: h * 0.93), controlPoint2: CGPoint(x: 1, y: h * 0.68))
                body.addCurve(to: CGPoint(x: w / 2, y: 1),
                              controlPoint1: CGPoint(x: 1, y: h * 0.17), controlPoint2: CGPoint(x: w * 0.22, y: 1))
                body.close()
                let shade = mix(color, .black, 0.28)
                // The knot first, so the body overlaps its tip: a small triangle with soft sides.
                let knot = UIBezierPath()
                knot.move(to: CGPoint(x: w / 2, y: h - 4))
                knot.addQuadCurve(to: CGPoint(x: w / 2 + 6, y: h + balloonKnot - 1),
                                  controlPoint: CGPoint(x: w / 2 + 1.5, y: h + 3))
                knot.addLine(to: CGPoint(x: w / 2 - 6, y: h + balloonKnot - 1))
                knot.addQuadCurve(to: CGPoint(x: w / 2, y: h - 4),
                                  controlPoint: CGPoint(x: w / 2 - 1.5, y: h + 3))
                knot.close()
                mix(color, .black, 0.18).setFill()
                knot.fill()
                cg.saveGState()
                body.addClip()
                // Solid bright colour, lit from the upper left, rolling into shade at the edge.
                if let g = gradient([mix(color, .white, 0.22), color, color, shade], [0, 0.3, 0.7, 1]) {
                    cg.drawRadialGradient(g, startCenter: CGPoint(x: w * 0.38, y: h * 0.32), startRadius: 0,
                                          endCenter: CGPoint(x: w * 0.46, y: h * 0.44), endRadius: w * 0.8,
                                          options: [.drawsAfterEndLocation])
                }
                // Light bounced back up into the lower right.
                if let g = gradient([UIColor(white: 1, alpha: 0.22), UIColor(white: 1, alpha: 0)], [0, 1]) {
                    let c = CGPoint(x: w * 0.7, y: h * 0.76)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: w * 0.18, options: [])
                }
                // The soft white shine on the upper left: an oval glow leaning with the curve.
                if let g = gradient([UIColor(white: 1, alpha: 0.75), UIColor(white: 1, alpha: 0.25), UIColor(white: 1, alpha: 0)],
                                    [0, 0.45, 1]) {
                    cg.saveGState()
                    cg.translateBy(x: w * 0.31, y: h * 0.25)
                    cg.rotate(by: 0.5)
                    cg.scaleBy(x: 0.62, y: 1)
                    cg.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero,
                                          endRadius: w * 0.2, options: [])
                    cg.restoreGState()
                }
                // A thin darker edge, inside only (the clip cuts the outer half of the stroke).
                shade.withAlphaComponent(0.35).setStroke()
                body.lineWidth = 2
                body.stroke()
                cg.restoreGState()
                // And a small sharp glint inside the shine.
                cg.saveGState()
                cg.translateBy(x: w * 0.25, y: h * 0.2)
                cg.rotate(by: 0.45)
                UIColor(white: 1, alpha: 0.85).setFill()
                UIBezierPath(ovalIn: CGRect(x: -w * 0.035, y: -h * 0.06, width: w * 0.07, height: h * 0.12)).fill()
                cg.restoreGState()
            }
        }
    }

    // MARK: Fireworks

    /// A rocket: a bright head with a tapering, fading tail below it.
    static func rocket(_ color: UIColor, light: Bool, scale: CGFloat) -> UIImage {
        cached("rocket/\(key(color))/\(light)", scale) {
            render(CGSize(width: 10, height: 52), scale) { cg in
                let tail = UIBezierPath()
                tail.move(to: CGPoint(x: 3, y: 5))
                tail.addLine(to: CGPoint(x: 7, y: 5))
                tail.addLine(to: CGPoint(x: 5, y: 52))
                tail.close()
                cg.saveGState()
                tail.addClip()
                if let g = gradient([color.withAlphaComponent(0.9), color.withAlphaComponent(0)], [0, 1]) {
                    cg.drawLinearGradient(g, start: CGPoint(x: 5, y: 5), end: CGPoint(x: 5, y: 52), options: [])
                }
                cg.restoreGState()
                let core = light ? mix(color, .white, 0.3) : UIColor.white
                if let g = gradient([core, color.withAlphaComponent(0.6), color.withAlphaComponent(0)], [0, 0.45, 1]) {
                    let c = CGPoint(x: 5, y: 5)
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: 5, options: [])
                }
            }
        }
    }

    /// A round glowing spark: a hot core, its colour, a soft halo. Stretched along its flight when drawn.
    static func spark(_ color: UIColor, light: Bool, scale: CGFloat) -> UIImage {
        cached("spark/\(key(color))/\(light)", scale) {
            let side: CGFloat = 14
            return render(CGSize(width: side, height: side), scale) { cg in
                let c = CGPoint(x: side / 2, y: side / 2)
                let core = light ? mix(color, .white, 0.35) : UIColor.white
                if let g = gradient([core, color, color.withAlphaComponent(light ? 0.35 : 0.25), color.withAlphaComponent(0)],
                                    [0, 0.22, 0.45, 1]) {
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: side / 2, options: [])
                }
            }
        }
    }

    /// The soft light of a burst.
    static func flash(_ color: UIColor, light: Bool, scale: CGFloat) -> UIImage {
        cached("flash/\(key(color))/\(light)", scale) {
            let side: CGFloat = 140
            return render(CGSize(width: side, height: side), scale) { cg in
                let c = CGPoint(x: side / 2, y: side / 2)
                let core = light ? mix(color, .white, 0.5).withAlphaComponent(0.7) : UIColor(white: 1, alpha: 0.85)
                if let g = gradient([core, color.withAlphaComponent(0.35), color.withAlphaComponent(0)], [0, 0.3, 1]) {
                    cg.drawRadialGradient(g, startCenter: c, startRadius: 0, endCenter: c, endRadius: side / 2, options: [])
                }
            }
        }
    }

    /// A small four-pointed glint with a soft glow, for the crackle.
    static func crackle(_ color: UIColor, scale: CGFloat) -> UIImage {
        cached("crackle/\(key(color))", scale) {
            let side: CGFloat = 12
            return render(CGSize(width: side, height: side), scale) { cg in
                let c = CGPoint(x: side / 2, y: side / 2)
                if let glow = gradient([color.withAlphaComponent(0.6), color.withAlphaComponent(0)], [0, 1]) {
                    cg.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: side * 0.45, options: [])
                }
                let R = side * 0.48, k = R * 0.14
                let tips = [CGPoint(x: c.x, y: c.y - R), CGPoint(x: c.x + R, y: c.y),
                            CGPoint(x: c.x, y: c.y + R), CGPoint(x: c.x - R, y: c.y)]
                let pulls = [CGPoint(x: c.x + k, y: c.y - k), CGPoint(x: c.x + k, y: c.y + k),
                             CGPoint(x: c.x - k, y: c.y + k), CGPoint(x: c.x - k, y: c.y - k)]
                let star = UIBezierPath()
                star.move(to: tips[0])
                for i in 0..<4 { star.addQuadCurve(to: tips[(i + 1) % 4], controlPoint: pulls[i]) }
                star.close()
                color.setFill()
                star.fill()
            }
        }
    }

    /// `a` moved toward `b` by `f` (0...1), in plain RGB.
    static func mix(_ a: UIColor, _ b: UIColor, _ f: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * f, green: g1 + (g2 - g1) * f, blue: b1 + (b2 - b1) * f, alpha: 1)
    }
}
