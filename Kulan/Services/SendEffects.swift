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

    /// Plays `effect` over the whole window for about two seconds. Touches pass through. With
    /// Reduce Motion on nothing moves: nothing is shown.
    static func play(_ effect: SendEffect) {
        guard !UIAccessibility.isReduceMotionEnabled, let window = keyWindow() else { return }
        let host = UIView(frame: window.bounds)
        host.isUserInteractionEnabled = false
        host.backgroundColor = .clear
        host.accessibilityElementsHidden = true
        window.addSubview(host)
        let layer = emitter(effect, in: host.bounds.size, scale: max(window.traitCollection.displayScale, 1))
        host.layer.addSublayer(layer)
        // Particles are born for a moment only; the last ones are gone by about 2.3 s.
        DispatchQueue.main.asyncAfter(deadline: .now() + emitFor(effect)) { layer.birthRate = 0 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4) {
            UIView.animate(withDuration: 0.15, animations: { host.alpha = 0 }) { _ in host.removeFromSuperview() }
        }
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        return active?.windows.first { $0.isKeyWindow } ?? active?.windows.first
    }

    private static func emitFor(_ effect: SendEffect) -> TimeInterval {
        switch effect {
        case .hearts: return 0.6
        case .confetti: return 0.35
        case .balloons: return 0.5
        case .sparkles: return 0.6
        }
    }

    private static func emitter(_ effect: SendEffect, in size: CGSize, scale: CGFloat) -> CAEmitterLayer {
        let e = CAEmitterLayer()
        e.frame = CGRect(origin: .zero, size: size)
        e.beginTime = CACurrentMediaTime()
        e.renderMode = .unordered
        switch effect {
        case .hearts:
            // Rise from the bottom edge and fade on the way up.
            e.emitterShape = .line
            e.emitterPosition = CGPoint(x: size.width / 2, y: size.height + 20)
            e.emitterSize = CGSize(width: size.width * 0.8, height: 1)
            e.emitterCells = [UIColor.systemPink, .systemRed].map { color in
                let c = cell(symbol("heart.fill", color: color, point: 30, scale: scale), scale: scale)
                c.birthRate = 9
                c.lifetime = 2.0; c.lifetimeRange = 0.3
                c.velocity = 420; c.velocityRange = 120
                c.emissionLongitude = -.pi / 2; c.emissionRange = .pi / 8
                c.yAcceleration = 60
                c.scale = 0.9; c.scaleRange = 0.35
                c.spinRange = 0.8
                c.alphaSpeed = -0.45
                return c
            }
        case .confetti:
            // A burst from above the top edge that tumbles down.
            e.emitterShape = .line
            e.emitterPosition = CGPoint(x: size.width / 2, y: -10)
            e.emitterSize = CGSize(width: size.width, height: 1)
            let colors: [UIColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemBlue, .systemPurple, .systemPink]
            e.emitterCells = colors.map { color in
                let c = cell(piece(color, scale: scale), scale: scale)
                c.birthRate = 22
                c.lifetime = 2.2; c.lifetimeRange = 0.2
                c.velocity = 240; c.velocityRange = 120
                c.emissionLongitude = .pi / 2; c.emissionRange = .pi / 5
                c.yAcceleration = 260
                c.spin = 3; c.spinRange = 6
                c.scale = 1; c.scaleRange = 0.4
                return c
            }
        case .balloons:
            // A few balloons float up, swaying a little.
            e.emitterShape = .line
            e.emitterPosition = CGPoint(x: size.width / 2, y: size.height + 50)
            e.emitterSize = CGSize(width: size.width * 0.9, height: 1)
            let colors: [UIColor] = [.systemRed, .systemBlue, .systemYellow, .systemGreen, .systemPurple]
            e.emitterCells = colors.map { color in
                let c = cell(symbol("balloon.fill", color: color, point: 54, scale: scale), scale: scale)
                c.birthRate = 2.4
                c.lifetime = 2.3
                c.velocity = 560; c.velocityRange = 110
                c.emissionLongitude = -.pi / 2; c.emissionRange = .pi / 14
                c.xAcceleration = 0
                c.scale = 1; c.scaleRange = 0.25
                c.spinRange = 0.3
                return c
            }
        case .sparkles:
            // Twinkles across the middle of the screen that grow and fade where they are.
            e.emitterShape = .rectangle
            e.emitterPosition = CGPoint(x: size.width / 2, y: size.height / 2)
            e.emitterSize = CGSize(width: size.width * 0.9, height: size.height * 0.7)
            e.emitterCells = [UIColor.systemYellow, .white, UIColor(red: 1, green: 0.85, blue: 0.4, alpha: 1)].map { color in
                let c = cell(symbol("sparkle", color: color, point: 26, scale: scale), scale: scale)
                c.birthRate = 14
                c.lifetime = 1.4; c.lifetimeRange = 0.4
                c.velocity = 18; c.velocityRange = 18
                c.emissionRange = .pi * 2
                c.scale = 0.3; c.scaleSpeed = 0.5; c.scaleRange = 0.2
                c.alphaSpeed = -0.7
                c.spinRange = 1.2
                return c
            }
        }
        return e
    }

    private static func cell(_ image: UIImage?, scale: CGFloat) -> CAEmitterCell {
        let c = CAEmitterCell()
        c.contents = image?.cgImage
        c.contentsScale = scale
        return c
    }

    /// A filled SF Symbol drawn in one colour into a plain bitmap (an emitter needs a CGImage).
    private static func symbol(_ name: String, color: UIColor, point: CGFloat, scale: CGFloat) -> UIImage? {
        let config = UIImage.SymbolConfiguration(pointSize: point, weight: .regular)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        guard let img = UIImage(systemName: name, withConfiguration: config)?
            .withTintColor(color, renderingMode: .alwaysOriginal) else {
            // A symbol this system does not have: a plain dot, so the effect still shows.
            let side = point * 0.8
            return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: format).image { _ in
                color.setFill()
                UIBezierPath(ovalIn: CGRect(x: 0, y: 0, width: side, height: side)).fill()
            }
        }
        return UIGraphicsImageRenderer(size: img.size, format: format).image { _ in
            img.draw(in: CGRect(origin: .zero, size: img.size))
        }
    }

    /// One confetti piece: a small rounded strip.
    private static func piece(_ color: UIColor, scale: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let size = CGSize(width: 8, height: 13)
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            color.setFill()
            UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: 2).fill()
        }
    }
}
