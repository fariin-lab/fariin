import Foundation
import UIKit
import FirebaseFunctions

/// One of the four message send effects (Fariin Plus `sendEffects`, owner 2026-11-19). The raw
/// value is what the message carries in `fx`, the same four ids on both apps and the server.
enum SendEffect: String, CaseIterable {
    case hearts, confetti, balloons, sparkles

    var title: String {
        switch self {
        case .hearts: return "Hearts"
        case .confetti: return "Confetti"
        case .balloons: return "Balloons"
        case .sparkles: return "Sparkles"
        }
    }

    var symbol: String {
        switch self {
        case .hearts: return "heart.fill"
        case .confetti: return "party.popper.fill"
        case .balloons: return "balloon.fill"
        case .sparkles: return "sparkles"
        }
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
            Self.play(effect)
        }
    }

    // MARK: - Drawing

    /// Plays `effect` over the whole screen for about two seconds. Touches pass through. With
    /// Reduce Motion on nothing moves: nothing is shown.
    ///
    /// ⛔ ITS OWN WINDOW, ABOVE EVERYTHING (owner 2026-11-20, build 1236: "completely not working").
    /// It used to be a view added to whatever window answered `isKeyWindow` at the moment the Send
    /// menu's row was picked. That is the moment the system menu is still on screen, and the keyboard
    /// windows sit above the app's window, so the effect could land in the wrong window or under the
    /// keys and menu. Now it gets a window of its own one level above the highest window on screen,
    /// never key (the field keeps its keyboard), that refuses every touch (the chat stays usable).
    static func play(_ effect: SendEffect) {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        EffectPlayer.start(effect)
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

/// One piece of an effect: a layer moved by hand every frame with simple physics (gravity or lift,
/// air drag, a side-to-side sway), so the motion has weight instead of a straight line.
private struct Particle {
    let layer: CALayer
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    /// Seconds after the start before it shows.
    let delay: CFTimeInterval
    /// Seconds it lives once shown.
    let life: CFTimeInterval
    /// Final size (1 = the picture's own size).
    let size: CGFloat
    var angle: CGFloat = 0
    var spin: CGFloat = 0
    var sway: CGFloat = 0
    var swayFreq: CGFloat = 0
    var swayPhase: CGFloat = 0
    var flipSpeed: CGFloat = 0
    var flipPhase: CGFloat = 0

    mutating func advance(dt: CGFloat, gravity: CGFloat, drag: CGFloat) {
        let k = CGFloat(exp(Double(-drag * dt)))
        vx *= k
        vy = vy * k + gravity * dt
        x += vx * dt
        y += vy * dt
    }

    func draw(age: CFTimeInterval, effect: SendEffect) {
        let a = CGFloat(age), life = CGFloat(self.life)
        let u = min(max(a / max(life, 0.001), 0), 1)
        let swing = sin(swayFreq * a + swayPhase)
        var scale = size
        var alpha: CGFloat = 1
        var rotation = angle + spin * a
        var flipY: CGFloat = 1
        switch effect {
        case .hearts:
            // Pops in with a little overshoot, beats softly, leans with its sway.
            scale *= Particle.backOut(min(a / 0.3, 1)) * (1 + 0.07 * sin(a * 11))
            rotation += 0.22 * swing
            alpha = Particle.fade(a, life, inTime: 0.05, outPart: 0.35)
        case .confetti:
            // Turns over about its long side as it flutters down.
            flipY = cos(flipPhase + flipSpeed * a)
            if abs(flipY) < 0.12 { flipY = flipY < 0 ? -0.12 : 0.12 }
            alpha = Particle.fade(a, life, inTime: 0.02, outPart: 0.2)
        case .balloons:
            // Leans the way it is swinging, like a balloon on a string.
            rotation += -0.16 * cos(swayFreq * a + swayPhase)
            alpha = Particle.fade(a, life, inTime: 0.1, outPart: 0.12)
        case .sparkles:
            // Grows, twinkles and shrinks away where it is.
            let bell = max(sin(.pi * u), 0)
            scale *= max(bell, 0.001)
            alpha = CGFloat(pow(Double(bell), 0.6))
        }
        layer.position = CGPoint(x: x + sway * swing, y: y)
        var t = CATransform3DMakeRotation(rotation, 0, 0, 1)
        t = CATransform3DScale(t, scale, scale * flipY, 1)
        layer.transform = t
        layer.opacity = Float(alpha)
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
}

/// Runs one effect: builds its pieces, steps them on the display's clock, then takes the window down.
@MainActor
private final class EffectPlayer: NSObject {
    private static var running: [EffectPlayer] = []

    static func start(_ effect: SendEffect) {
        // Two at once at most (two effects arriving together); the older one makes room.
        if running.count >= 2, let oldest = running.first { oldest.finish() }
        guard let window = EffectWindow.make(), let root = window.rootViewController?.view else { return }
        let p = EffectPlayer(effect: effect, window: window, root: root)
        running.append(p)
        p.begin()
    }

    private let effect: SendEffect
    private let window: UIWindow
    private let root: UIView
    private var parts: [Particle] = []
    private var link: CADisplayLink?
    private var startTime: CFTimeInterval = 0
    private var lastTime: CFTimeInterval = 0
    private var total: CFTimeInterval = 2.5
    private var gravity: CGFloat = 0
    private var drag: CGFloat = 0
    private var resignObserver: NSObjectProtocol?

    private init(effect: SendEffect, window: UIWindow, root: UIView) {
        self.effect = effect
        self.window = window
        self.root = root
        super.init()
    }

    private func begin() {
        let size = window.bounds.size
        let scale = max(window.traitCollection.displayScale, 1)
        switch effect {
        case .hearts: makeHearts(size, scale)
        case .confetti: makeConfetti(size, scale)
        case .balloons: makeBalloons(size, scale)
        case .sparkles: makeSparkles(size, scale)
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
            if age < 0 { continue }
            if age > parts[i].life {
                if parts[i].layer.opacity != 0 { parts[i].layer.opacity = 0 }
                continue
            }
            parts[i].advance(dt: dt, gravity: gravity, drag: drag)
            parts[i].draw(age: age, effect: effect)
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
        window.isHidden = true
        window.rootViewController = nil
        Self.running.removeAll { $0 === self }
    }

    private func layer(_ image: UIImage, anchor: CGPoint = CGPoint(x: 0.5, y: 0.5)) -> CALayer {
        let l = CALayer()
        l.contents = image.cgImage
        l.contentsScale = image.scale
        l.bounds = CGRect(origin: .zero, size: image.size)
        l.anchorPoint = anchor
        return l
    }

    private static func r(_ lo: CGFloat, _ hi: CGFloat) -> CGFloat { CGFloat.random(in: lo...hi) }
    private static func rt(_ lo: Double, _ hi: Double) -> CFTimeInterval { Double.random(in: lo...hi) }

    // MARK: Hearts: a burst from where the message goes, floating up on a light lift.

    private func makeHearts(_ s: CGSize, _ scale: CGFloat) {
        gravity = -60
        drag = 1.6
        let colors = [UIColor(red: 1, green: 0.18, blue: 0.38, alpha: 1),
                      UIColor(red: 1, green: 0.36, blue: 0.55, alpha: 1),
                      UIColor(red: 0.93, green: 0.1, blue: 0.24, alpha: 1),
                      UIColor(red: 1, green: 0.55, blue: 0.7, alpha: 1)]
        let images = colors.map { Art.symbol("heart.fill", color: $0, point: 34, scale: scale) }
        for _ in 0..<26 {
            guard let img = images.randomElement() ?? nil else { continue }
            var p = Particle(layer: layer(img),
                             x: s.width * Self.r(0.3, 0.85), y: s.height * Self.r(0.74, 0.86),
                             vx: Self.r(-170, 170), vy: -Self.r(650, 1050),
                             delay: Self.rt(0, 0.3), life: Self.rt(1.4, 1.8), size: Self.r(0.55, 1.25))
            p.sway = Self.r(8, 24)
            p.swayFreq = Self.r(3, 5.5)
            p.swayPhase = Self.r(0, .pi * 2)
            p.angle = Self.r(-0.2, 0.2)
            parts.append(p)
        }
    }

    // MARK: Confetti: two cannons at the bottom corners; gravity and air bring it fluttering down.

    private func makeConfetti(_ s: CGSize, _ scale: CGFloat) {
        gravity = 1500
        drag = 2.2
        let colors = [UIColor(red: 1, green: 0.27, blue: 0.33, alpha: 1), UIColor(red: 1, green: 0.62, blue: 0.1, alpha: 1),
                      UIColor(red: 1, green: 0.85, blue: 0.2, alpha: 1), UIColor(red: 0.3, green: 0.85, blue: 0.4, alpha: 1),
                      UIColor(red: 0.2, green: 0.6, blue: 1, alpha: 1), UIColor(red: 0.62, green: 0.4, blue: 1, alpha: 1),
                      UIColor(red: 1, green: 0.4, blue: 0.75, alpha: 1), UIColor(red: 0.2, green: 0.85, blue: 0.85, alpha: 1)]
        var images: [UIImage] = []
        for c in colors {
            images.append(Art.piece(c, CGSize(width: 7, height: 12), round: false, scale: scale))
            images.append(Art.piece(c, CGSize(width: 5, height: 15), round: false, scale: scale))
            images.append(Art.piece(c, CGSize(width: 8, height: 8), round: true, scale: scale))
        }
        for i in 0..<150 {
            guard let img = images.randomElement() else { continue }
            let fromLeft = i % 2 == 0
            let tilt = Self.r(0.18, 0.62)   // from straight up, toward the middle
            let speed = Self.r(1700, 2700)
            var p = Particle(layer: layer(img),
                             x: fromLeft ? -6 : s.width + 6, y: s.height * Self.r(0.8, 0.9),
                             vx: (fromLeft ? 1 : -1) * sin(tilt) * speed, vy: -cos(tilt) * speed,
                             delay: Self.rt(0, 0.12), life: Self.rt(1.9, 2.3), size: Self.r(0.8, 1.2))
            p.angle = Self.r(0, .pi * 2)
            p.spin = Self.r(-7, 7)
            p.flipSpeed = Self.r(6, 14)
            p.flipPhase = Self.r(0, .pi * 2)
            p.sway = Self.r(4, 16)
            p.swayFreq = Self.r(4, 8)
            p.swayPhase = Self.r(0, .pi * 2)
            parts.append(p)
        }
    }

    // MARK: Balloons: a bunch rising from below, swaying on their strings.

    private func makeBalloons(_ s: CGSize, _ scale: CGFloat) {
        gravity = -320   // lift
        drag = 0.15
        let colors = [UIColor(red: 0.96, green: 0.22, blue: 0.3, alpha: 1), UIColor(red: 0.2, green: 0.55, blue: 1, alpha: 1),
                      UIColor(red: 1, green: 0.78, blue: 0.15, alpha: 1), UIColor(red: 0.25, green: 0.8, blue: 0.45, alpha: 1),
                      UIColor(red: 0.65, green: 0.4, blue: 1, alpha: 1), UIColor(red: 1, green: 0.45, blue: 0.7, alpha: 1)]
        let images = colors.map { Art.balloon($0, scale: scale) }
        let count = 11
        for i in 0..<count {
            let img = images[i % images.count]
            let lane = (CGFloat(i) + 0.5) / CGFloat(count)
            var p = Particle(layer: layer(img, anchor: CGPoint(x: 0.5, y: 0.28)),
                             x: s.width * lane + Self.r(-14, 14), y: s.height + Self.r(70, 190),
                             vx: Self.r(-20, 20), vy: -Self.r(300, 430),
                             delay: Self.rt(0, 0.35), life: Self.rt(1.95, 2.1), size: Self.r(0.8, 1.15))
            p.sway = Self.r(12, 28)
            p.swayFreq = Self.r(2, 3.2)
            p.swayPhase = Self.r(0, .pi * 2)
            parts.append(p)
        }
    }

    // MARK: Sparkles: glints thrown out from where the message goes, then twinkles all over.

    private func makeSparkles(_ s: CGSize, _ scale: CGFloat) {
        gravity = 0
        drag = 2.6
        let colors = [UIColor(red: 1, green: 0.84, blue: 0.35, alpha: 1), UIColor.white,
                      UIColor(red: 1, green: 0.95, blue: 0.7, alpha: 1), UIColor(red: 0.85, green: 0.93, blue: 1, alpha: 1)]
        let images = colors.map { Art.star($0, scale: scale) }
        let origin = CGPoint(x: s.width * 0.62, y: s.height * 0.8)
        for _ in 0..<16 {
            let dir = Self.r(0, .pi * 2), speed = Self.r(320, 760)
            var p = Particle(layer: layer(images.randomElement()!),
                             x: origin.x, y: origin.y,
                             vx: cos(dir) * speed, vy: sin(dir) * speed,
                             delay: Self.rt(0, 0.05), life: Self.rt(0.7, 1.0), size: Self.r(0.35, 0.7))
            p.spin = Self.r(-4, 4)
            parts.append(p)
        }
        for _ in 0..<46 {
            var p = Particle(layer: layer(images.randomElement()!),
                             x: s.width * Self.r(0.08, 0.92), y: s.height * Self.r(0.12, 0.8),
                             vx: Self.r(-15, 15), vy: -Self.r(20, 60),
                             delay: Self.rt(0.05, 1.05), life: Self.rt(0.5, 0.9), size: Self.r(0.45, 1.3))
            p.angle = Self.r(-0.4, 0.4)
            p.spin = Self.r(-3, 3)
            parts.append(p)
        }
    }
}

// MARK: - The pictures

@MainActor
private enum Art {
    private static func format(_ scale: CGFloat) -> UIGraphicsImageRendererFormat {
        let f = UIGraphicsImageRendererFormat()
        f.scale = scale
        f.opaque = false
        return f
    }

    /// A filled SF Symbol drawn in one colour into a plain bitmap.
    static func symbol(_ name: String, color: UIColor, point: CGFloat, scale: CGFloat) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: point, weight: .regular)
        guard let img = UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(color, renderingMode: .alwaysOriginal) else { return nil }
        return UIGraphicsImageRenderer(size: img.size, format: format(scale)).image { _ in
            img.draw(in: CGRect(origin: .zero, size: img.size))
        }
    }

    /// One confetti piece: a strip, a square or a dot.
    static func piece(_ color: UIColor, _ size: CGSize, round: Bool, scale: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: size, format: format(scale)).image { _ in
            color.setFill()
            let r = CGRect(origin: .zero, size: size)
            (round ? UIBezierPath(ovalIn: r) : UIBezierPath(roundedRect: r, cornerRadius: 1.5)).fill()
        }
    }

    /// A shiny balloon with its knot and a curling string.
    static func balloon(_ color: UIColor, scale: CGFloat) -> UIImage {
        let w: CGFloat = 54, bodyH: CGFloat = 66, stringH: CGFloat = 48
        let size = CGSize(width: w, height: bodyH + 6 + stringH)
        return UIGraphicsImageRenderer(size: size, format: format(scale)).image { ctx in
            let cg = ctx.cgContext
            let bodyRect = CGRect(x: 1, y: 1, width: w - 2, height: bodyH)
            // String first, so the knot covers its top.
            let string = UIBezierPath()
            string.move(to: CGPoint(x: w / 2, y: bodyH + 5))
            string.addCurve(to: CGPoint(x: w / 2 + 2, y: size.height - 1),
                            controlPoint1: CGPoint(x: w / 2 - 9, y: bodyH + 5 + stringH * 0.35),
                            controlPoint2: CGPoint(x: w / 2 + 10, y: bodyH + 5 + stringH * 0.65))
            UIColor(white: 0.6, alpha: 0.85).setStroke()
            string.lineWidth = 1.2
            string.stroke()
            // The body: lit from the top left.
            cg.saveGState()
            UIBezierPath(ovalIn: bodyRect).addClip()
            let light = mix(color, .white, 0.45), dark = mix(color, .black, 0.25)
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                  colors: [light.cgColor, color.cgColor, dark.cgColor] as CFArray,
                                  locations: [0, 0.5, 1]) {
                cg.drawRadialGradient(g, startCenter: CGPoint(x: w * 0.36, y: bodyH * 0.3), startRadius: 0,
                                      endCenter: CGPoint(x: w * 0.5, y: bodyH * 0.5), endRadius: w * 0.72,
                                      options: [.drawsAfterEndLocation])
            }
            cg.restoreGState()
            // A soft shine.
            UIColor(white: 1, alpha: 0.5).setFill()
            UIBezierPath(ovalIn: CGRect(x: w * 0.2, y: bodyH * 0.13, width: w * 0.17, height: bodyH * 0.22)).fill()
            // The knot.
            let knot = UIBezierPath()
            knot.move(to: CGPoint(x: w / 2 - 4.5, y: bodyH + 6))
            knot.addLine(to: CGPoint(x: w / 2 + 4.5, y: bodyH + 6))
            knot.addLine(to: CGPoint(x: w / 2, y: bodyH - 1))
            knot.close()
            dark.setFill()
            knot.fill()
        }
    }

    /// A four-pointed sparkle with curved sides, a soft glow and a white heart.
    static func star(_ color: UIColor, scale: CGFloat) -> UIImage {
        let side: CGFloat = 40
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format(scale)).image { ctx in
            let cg = ctx.cgContext
            let c = CGPoint(x: side / 2, y: side / 2)
            if let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                     colors: [color.withAlphaComponent(0.5).cgColor, color.withAlphaComponent(0).cgColor] as CFArray,
                                     locations: [0, 1]) {
                cg.drawRadialGradient(glow, startCenter: c, startRadius: 0, endCenter: c, endRadius: side * 0.42, options: [])
            }
            let R = side * 0.48, k = R * 0.12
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
            UIColor(white: 1, alpha: 0.95).setFill()
            UIBezierPath(ovalIn: CGRect(x: c.x - 2.5, y: c.y - 2.5, width: 5, height: 5)).fill()
        }
    }

    /// `a` moved toward `b` by `f` (0...1), in plain RGB.
    private static func mix(_ a: UIColor, _ b: UIColor, _ f: CGFloat) -> UIColor {
        var r1: CGFloat = 0, g1: CGFloat = 0, b1: CGFloat = 0, a1: CGFloat = 0
        var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
        a.getRed(&r1, green: &g1, blue: &b1, alpha: &a1)
        b.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
        return UIColor(red: r1 + (r2 - r1) * f, green: g1 + (g2 - g1) * f, blue: b1 + (b2 - b1) * f, alpha: 1)
    }
}
