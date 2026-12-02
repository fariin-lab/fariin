import SwiftUI
import UIKit
import FirebaseFirestore   // `Timestamp`, for the sample chats' times

// FARIIN PLUS, THE PICTURES (owner 2026-11-20). The Plus page's header star and the live preview of
// each feature inside the feature sheet's box, drawn from the app's own pieces (the Plus star, the
// Plus icons, the Plus bubble colours): no photos, no people. The header star is the vector asset;
// PlusStarScene.swift (the old 3D star) is no longer used.
// Reduce Motion: every loop stops on a still frame that still shows the feature.

// MARK: - The header

/// The Plus page's header picture (owner 2026-11-20, build 1237: "the badge takes half the screen,
/// the logo is low quality"): the Plus star drawn from its vector asset `ic_plus_badge` at native
/// resolution, so its edges stay sharp at any size. A light-to-deep blue fill, a thin highlight on
/// its upper edges, a small soft glow that is clear well inside the frame (no box), and calm motion:
/// it settles in once, a narrow light sweeps across it every few seconds, it floats a little, and a
/// drag tilts it in 3D and springs back. Reduce Motion: a still star, no sweep, no float, no tilt.
struct PlusHeaderArt: View {
    var height: CGFloat = 104
    /// The star's square box. The art inside it is wide and short (about 0.63 of the box tall).
    var side: CGFloat = 92
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    /// The header is on screen: the clock that drives the sweep and the float runs only then.
    @State private var onScreen = true
    // Drawn at once, no pop-in while the page pushes (owner 2026-11-20).
    @State private var appeared = true
    /// Where the clock starts, so the first sweep comes a moment after the star has settled.
    @State private var start = Date()
    @State private var drag: CGSize = .zero

    /// Light blue, the brand blue, deep blue: top to bottom.
    private var fill: LinearGradient {
        LinearGradient(
        stops: [
            .init(color: Color(hex: 0x4FB3FF), location: 0),
            .init(color: Color(hex: 0x0590F7), location: 0.5),
            .init(color: Color(hex: 0x0A57D6), location: 1),
        ],
        // The art fills roughly 0.19 ... 0.82 of its box from top to bottom.
        startPoint: UnitPoint(x: 0.5, y: 0.18), endPoint: UnitPoint(x: 0.5, y: 0.83))
    }

    /// Seconds between the starts of two sweeps, and how long one sweep takes.
    private static let sweepEvery: Double = 5
    private static let sweepTime: Double = 1.2
    /// Biggest tilt under the finger, in degrees.
    private static let maxTilt: Double = 18

    private var moving: Bool { !reduceMotion }

    var body: some View {
        let dark = colorScheme == .dark
        ZStack {
            // The glow: small, low, and fully clear before the frame's edge.
            RadialGradient(stops: [
                .init(color: PlusBadgeStyle.color.opacity(dark ? 0.30 : 0.16), location: 0),
                .init(color: PlusBadgeStyle.color.opacity(dark ? 0.10 : 0.05), location: 0.55),
                .init(color: PlusBadgeStyle.color.opacity(0), location: 1),
            ], center: .center, startRadius: 0, endRadius: min(height, side) * 0.5 - 2)
            .frame(width: side * 1.5, height: height)
            .opacity(appeared ? 1 : 0)
            .allowsHitTesting(false)

            TimelineView(.animation(minimumInterval: nil,
                                    paused: !moving || !onScreen || scenePhase != .active)) { ctx in
                let t = ctx.date.timeIntervalSince(start)
                star(sweep: moving ? sweepPhase(t) : nil)
                    .offset(y: moving ? -2 * sin(t * 2 * .pi / 4) : 0)
            }
            .frame(width: side, height: side)
            // No 3D tilt (owner 2026-11-20: no 3D star, our own look): flat, sharp, a slow shine.
            .scaleEffect(appeared || !moving ? 1 : 0.85)
            .opacity(appeared ? 1 : 0)
            .contentShape(Rectangle())
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .onScrollVisibilityChange(threshold: 0.05) { visible in
            onScreen = visible
        }
        .onAppear {
            // The first sweep about 1.4 s after the star appears.
            start = Date().addingTimeInterval(Self.sweepEvery - 1.4)
            withAnimation(moving ? .spring(response: 0.6, dampingFraction: 0.72) : .easeOut(duration: 0.2)) {
                appeared = true
            }
        }
        .accessibilityHidden(true)
    }

    /// The star's outline as a mask: the vector asset, template, scaled to the box.
    private var shape: some View {
        Image("ic_plus_badge")
            .renderingMode(.template)
            .resizable()
            .interpolation(.high)
            .scaledToFit()
            .frame(width: side, height: side)
    }

    /// The filled star with its upper-edge highlight and, while `sweep` is set (0 ... 1), the light
    /// band crossing it.
    private func star(sweep: Double?) -> some View {
        ZStack {
            Rectangle().fill(fill)
            // A thin bright rim along the upper edges: the star minus itself moved down a hair,
            // fading out toward the bottom.
            Rectangle()
                .fill(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0)],
                                     startPoint: UnitPoint(x: 0.5, y: 0.2),
                                     endPoint: UnitPoint(x: 0.5, y: 0.6)))
                .mask {
                    ZStack {
                        shape
                        shape.offset(y: 1.1).blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
            if let sweep {
                Rectangle()
                    .fill(LinearGradient(colors: [.white.opacity(0), .white.opacity(0.6), .white.opacity(0)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: side * 0.22, height: side * 1.6)
                    .rotationEffect(.degrees(22))
                    .offset(x: CGFloat(sweep * 2 - 1) * side * 0.8)
            }
        }
        .frame(width: side, height: side)
        .mask { shape }
    }

    /// Where the light band is in its sweep (0 ... 1), or nil between sweeps.
    private func sweepPhase(_ t: Double) -> Double? {
        guard t >= 0 else { return nil }
        let p = t.truncatingRemainder(dividingBy: Self.sweepEvery)
        guard p < Self.sweepTime else { return nil }
        let x = p / Self.sweepTime
        return x * x * (3 - 2 * x)
    }

    /// The tilt in degrees from the finger's travel: sideways turns it about the vertical axis,
    /// up and down about the horizontal one.
    private var tilt: (x: Double, y: Double) {
        func clamp(_ v: Double) -> Double { max(-Self.maxTilt, min(Self.maxTilt, v)) }
        return (x: clamp(-Double(drag.height) / 60 * Self.maxTilt),
                y: clamp(Double(drag.width) / 60 * Self.maxTilt))
    }

    private var tiltGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                withAnimation(.interactiveSpring(response: 0.25, dampingFraction: 0.85)) {
                    drag = value.translation
                }
            }
            .onEnded { _ in
                withAnimation(.spring(response: 0.5, dampingFraction: 0.55)) {
                    drag = .zero
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            }
    }
}

// MARK: - The feature previews
//
// ⛔ REDESIGN, owner 2026-11-20 (build 1236): "All preview features of Fariin Plus look ugly, basic
// and AI slop; make professional ones." Each preview is now a piece of the real Fariin screen where
// the feature lives (the chat list row, the chat bubbles, the story ring, the viewers sheet, the
// Chat Key card, the folder chips, the picture bubbles), standing on a soft stage that melts into the sheet, and playing
// the feature once per loop. No letters in circles: faces are the app's own avatar gradients with
// soft light shapes, like an out-of-focus photo. No photos, no people.

/// ONE MOTION SYSTEM for all thirteen previews. Every preview plays one loop of `loop` seconds that
/// shows its feature happening, holds the result, puts things back at `reset`, and starts again.
/// Everything that moves uses one of these three curves.
enum PlusMotion {
    /// A piece moving into its place: a row, a thumb, a card.
    static let settle = Animation.spring(response: 0.55, dampingFraction: 0.86)
    /// A small mark arriving: a star, a pin, a count.
    static let pop = Animation.spring(response: 0.38, dampingFraction: 0.66)
    /// A colour or a picture changing.
    static let blend = Animation.easeInOut(duration: 0.5)
    /// Each preview's loop, in seconds.
    static let loop: Double = 5.2
    /// Where every loop puts things back, just before it starts again.
    static let reset: Double = 4.8
}

/// 0 before `a`, 1 after `b`, eased in between.
private func plusRamp(_ s: Double, _ a: Double, _ b: Double) -> Double {
    guard b > a else { return s >= b ? 1 : 0 }
    let x = min(1, max(0, (s - a) / (b - a)))
    return x * x * (3 - 2 * x)
}

/// A steady number in 0..<1 for particle `k`: the same on every frame, so nothing flickers.
private func plusSeeded(_ k: Int, _ salt: Int) -> Double {
    let x = sin(Double(k) * 12.9898 + Double(salt) * 78.233) * 43758.5453
    return x - x.rounded(.down)
}

/// Which step of a stepped scene is picked at `s`: one step every `step` seconds, back to the first
/// at `PlusMotion.reset`.
private func plusStep(_ s: Double, step: Double, count: Int) -> Int {
    guard count > 0, s < PlusMotion.reset else { return 0 }
    return min(count - 1, Int(s / step))
}

/// How visible step `i` of a stepped scene is at `s` (0 ... 1), straight from the clock.
/// ⛔ Owner 2026-11-20: the swaps used `.id` + `.transition` inside the preview's TimelineView, and
/// the outgoing rows were left showing through the new ones. Now every step is drawn from `s`: the
/// outgoing one fades out first (`out` s), then the incoming one fades in (`fadeIn` s), so two steps
/// never show together and at rest only the picked one is visible.
private func plusStepOpacity(_ s: Double, index i: Int, count: Int, step: Double,
                             out: Double = 0.12, fadeIn: Double = 0.25) -> Double {
    let reset = PlusMotion.reset
    let end = i >= count - 1 ? reset : min(Double(i + 1) * step, reset)
    if i == 0 {
        if s >= reset { return plusRamp(s, reset + out, reset + out + fadeIn) }
        return 1 - plusRamp(s, end, end + out)
    }
    let start = Double(i) * step
    return plusRamp(s, start + out, start + out + fadeIn) * (1 - plusRamp(s, end, end + out))
}

/// A live picture of one Plus feature, filling the top of its page in the feature sheet. Only the
/// page in view plays (the others hold their first frame and use no clock), and it starts from the
/// beginning each time it comes into view. Reduce Motion: one still frame where the feature has
/// already happened.
struct PlusFeaturePreview: View {
    /// Seconds between two effects on the Send Effects page (one effect runs about two).
    static let effectGap: Double = 2.8
    let id: String
    /// The real pinned-chat limit, when the server sent one.
    var pins: Int?
    /// The page in view.
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()
    /// Send Effects: the round playing now (-1 = none yet).
    @State private var effectRound = -1

    var body: some View {
        // owner 2026-11-28: picked pictures, no phone screens. A feature with an approved still
        // picture shows only that picture (no stage, no card); the animated scene stays for the rest.
        if id == "sendEffects" {
            // owner 2026-11-28: "send effect use real animation". The bubble is the picture; the
            // app's own effects (`SendEffects.play(_:in:)`) play over it, one after another.
            // ⛔ owner 2026-11-29 (build 1273): the effect played once, then the page sat on the bare
            // pill. A periodic TimelineView did not tick again here, so a plain loop now counts the
            // rounds while the page is in view: a new number plays the next effect, every
            // `effectGap` seconds, until the page leaves (the task is cancelled with it).
            // Reduce Motion: the still picture only, no effect, like the other pages.
            let all = SendEffect.screenFour
            let plays = active && !reduceMotion
            PlusFeaturePicture(id: id, active: active)
                .overlay {
                    PlusEffectHost(effect: all[max(0, effectRound) % all.count],
                                   fire: plays ? effectRound : -1)
                }
                .accessibilityHidden(true)
                .task(id: plays) {
                    effectRound = -1
                    guard plays else { return }
                    var round = 0
                    while !Task.isCancelled {
                        effectRound = round
                        round += 1
                        try? await Task.sleep(for: .seconds(Self.effectGap))
                    }
                }
        } else if PlusFeaturePicture.has(id) {
            PlusFeaturePicture(id: id, active: active)
                .accessibilityHidden(true)
        } else {
            scene
        }
    }

    @ViewBuilder private var scene: some View {
        // The sample people's pictures, in the image cache before any avatar asks for one.
        let _ = PlusPreviewPeople.prepare()
        PlusStage {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: reduceMotion || !active)) { ctx in
                let now = clock(at: ctx.date)
                PlusPreviewScene(id: id, s: now.s, round: now.round)
            }
        }
        .accessibilityHidden(true)
        .onAppear { startedAt = Date() }
        .onChange(of: active) { _, on in
            if on { startedAt = Date() }
        }
    }

    /// Seconds into the loop, and how many loops have played.
    private func clock(at now: Date) -> (s: Double, round: Int) {
        if reduceMotion { return (PlusPreviewScene.still(id), 0) }
        guard active else { return (0, 0) }
        let t = max(0, now.timeIntervalSince(startedAt))
        return (t.truncatingRemainder(dividingBy: PlusMotion.loop), Int(t / PlusMotion.loop))
    }
}

/// owner 2026-11-28: picked pictures, no phone screens. The owner's approved still picture for a
/// feature (asset `plus_pic_<id>`, drawn at 340x230 points), fitted to the room the scene had and
/// centred in it. Each picture's tint colours the top of the feature sheet (`PlusSheetGlow`).
struct PlusFeaturePicture: View {
    let id: String

    /// The picture's drawn size in points.
    static let size = CGSize(width: 340, height: 230)

    /// Every feature with a picture, and the tint that goes with it.
    static let tints: [String: UInt32] = [
        "badge": 0x0590F7, "storyExpiry": 0x0590F7, "appIcons": 0x22C55E, "morePins": 0x2F6BFF,
        "profileVisitors": 0x10B981, "animatedAvatar": 0xEC4899, "storyRewatch": 0x6366F1,
        "pictureBubbles": 0xF472B6, "sharedWallpaper": 0x0EA5E9, "sendEffects": 0xF59E0B,
        "chatKey": 0xF59E0B, "chatFolders": 0x2563EB, "channelWallpaper": 0xF97316,
        "scratchCard": 0xEC4899,
    ]

    static func has(_ id: String) -> Bool { tints[id] != nil }

    /// A 0xRRGGBB tint as a colour.
    static func color(_ rgb: UInt32) -> Color {
        Color(red: Double((rgb >> 16) & 0xFF) / 255,
              green: Double((rgb >> 8) & 0xFF) / 255,
              blue: Double(rgb & 0xFF) / 255)
    }

    /// The page in view: only it moves (owner 2026-11-29, "add small animation to all feature
    /// previews"). Off the page, and with Reduce Motion, the picture stands still as drawn.
    var active: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()
    /// The loop second drawn, still, while nothing in the picture moves (`PlusPictureMotion.holds`);
    /// nil while it moves. The 60 fps timeline only runs outside the holds.
    @State private var holdAt: Double?

    private var moving: Bool { active && !reduceMotion && PlusPictureMotion.moves.contains(id) }

    var body: some View {
        GeometryReader { g in
            let k = min(g.size.width / Self.size.width, g.size.height / Self.size.height)
            Group {
                if moving, let h = holdAt {
                    PlusPictureMotion(id: id, t: h, k: max(k, 0.01), moving: true)
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: !moving)) { ctx in
                        PlusPictureMotion(id: id, t: clock(ctx.date), k: max(k, 0.01), moving: moving)
                    }
                }
            }
            .frame(width: Self.size.width * k, height: Self.size.height * k)
            .frame(width: g.size.width, height: g.size.height)
        }
        .onAppear { startedAt = Date() }
        .onChange(of: active) { _, on in
            if on { startedAt = Date() }
        }
        // perf (2026-11-29): most pictures move for a second or two and then hold for about three.
        // Every frame of the hold drew the same masked stacks again; it is now one still frame,
        // and this wakes the timeline when the next move starts.
        .task(id: "\(moving)|\(startedAt.timeIntervalSince1970)") { await runHolds() }
    }

    /// Switches between the timeline and the still frame at the hold edges, until the page stops.
    private func runHolds() async {
        guard moving, let holds = PlusPictureMotion.holds[id], !holds.isEmpty else {
            holdAt = nil
            return
        }
        while !Task.isCancelled {
            let s = clock(Date())
            let wait: Double
            if let h = holds.first(where: { s >= $0.from && s < $0.to }) {
                // Mid-hold the still frame is the hold's own (every second of it draws the same).
                let at = (h.from + h.to) / 2
                if holdAt != at { holdAt = at }
                wait = h.to - s
            } else {
                if holdAt != nil { holdAt = nil }
                let next = holds.map { $0.from }.filter { $0 > s }.min() ?? PlusMotion.loop
                wait = next - s
            }
            try? await Task.sleep(for: .seconds(max(0.02, wait)))
        }
    }

    /// Seconds into the picture's loop; it starts again each time the page comes into view.
    private func clock(_ now: Date) -> Double {
        max(0, now.timeIntervalSince(startedAt)).truncatingRemainder(dividingBy: PlusMotion.loop)
    }
}

/// owner 2026-11-29: "add small animation to all feature previews", then "don't change the Plus UI"
/// and no decoration. Each picture stays exactly as drawn; only its own parts move, one calm motion
/// per page that hints at the feature, then a long hold. A moving part is the same image cut to that
/// part's outline (`PlusCut`, in the picture's own 340x230 points); the cuts together cover the
/// whole picture, so at rest every page is the plain image. Everything is drawn from `t` alone.
private struct PlusPictureMotion: View {
    let id: String
    /// Seconds into the loop (`PlusMotion.loop`).
    let t: Double
    /// Points per picture point.
    let k: CGFloat
    let moving: Bool

    /// The pictures with a loop of their own (Send Effects plays the real effect over its picture
    /// instead). The rest never start the clock.
    static let moves: Set<String> = [
        "badge", "storyExpiry", "appIcons", "morePins", "profileVisitors", "animatedAvatar",
        "storyRewatch", "pictureBubbles", "chatKey", "chatFolders", "channelWallpaper",
        "sharedWallpaper", "scratchCard",
    ]

    /// The stretches of each loop (seconds, `from ..< to`) in which nothing in the picture changes,
    /// read off the timings in the scenes below; keep them in step when a timing changes. The
    /// cosine pictures (animatedAvatar, pictureBubbles) never hold.
    static let holds: [String: [(from: Double, to: Double)]] = [
        "badge": [(0.8, 4.7)],
        "storyExpiry": [(0, 0.9), (3.05, 4.6)],
        "appIcons": [(0, 0.4), (2.3, PlusMotion.loop)],
        "morePins": [(0, 0.3), (1.5, 4.7)],
        "profileVisitors": [(1.2, 4.7)],
        "storyRewatch": [(1.6, 4.7)],
        "chatKey": [(0, 0.3), (1.6, PlusMotion.loop)],
        "chatFolders": [(0, 0.3), (0.9, 2.6), (3.3, PlusMotion.loop)],
        "channelWallpaper": [(0, 0.6), (1.4, 3.0), (3.8, PlusMotion.loop)],
        "sharedWallpaper": [(2.5, 4.7)],
        "scratchCard": [(3.0, 4.7)],   // after the fingertip has faded (2.6 ... 3.0)
    ]

    var body: some View {
        if id == "sharedWallpaper" {
            // Drawn, not an image: off the page and with Reduce Motion it is the finished picture.
            PlusSharedWallpaperPicture(t: moving ? t : PlusSharedWallpaperPicture.still)
        } else if id == "scratchCard" {
            // Drawn too (no picture asset): the owner 2026-11-29 found this sheet empty, a lone star.
            PlusScratchCardPicture(t: moving ? t : PlusScratchCardPicture.still)
        } else if moving {
            scene
        } else {
            picture
        }
    }

    @ViewBuilder private var scene: some View {
        switch id {
        case "badge": badge
        case "storyExpiry": storyLength
        case "appIcons": appIcons
        case "morePins": morePins
        case "profileVisitors": visitors
        case "animatedAvatar": animatedAvatar
        case "storyRewatch": rewatch
        case "pictureBubbles": bubbles
        case "chatKey": chatKey
        case "chatFolders": folders
        case "channelWallpaper": channelWallpaper
        default: picture
        }
    }

    // MARK: Pieces

    private var picture: some View {
        Image("plus_pic_\(id)").resizable().interpolation(.high)
    }

    /// The picture cut to one piece (even-odd, so a cut can have holes).
    private func part(_ cut: PlusCut) -> some View {
        picture.mask { cut.fill(style: FillStyle(eoFill: true)) }
    }

    /// A point of the picture as a unit point, for scale and turn anchors.
    private func at(_ x: CGFloat, _ y: CGFloat) -> UnitPoint {
        UnitPoint(x: x / PlusFeaturePicture.size.width, y: y / PlusFeaturePicture.size.height)
    }

    /// 0 before `start`, then a spring with no bounce (critically damped) that reaches 1 after
    /// `length` seconds and stays there.
    private func settle(_ start: Double, _ length: Double) -> Double {
        let u = min(1, max(0, (t - start) / length))
        let a = 7.0
        let done = 1 - (1 + a) * exp(-a)
        return min(1, (1 - (1 + a * u) * exp(-a * u)) / done)
    }

    /// Eased 0 ... 1 between two times (the loop's quiet way back to its first frame).
    private func ease(_ a: Double, _ b: Double) -> Double { plusRamp(t, a, b) }

    // MARK: The pictures

    /// Plus Badge: the star settles in from a little smaller and tilted, then rests.
    private var badge: some View {
        let v = settle(0.1, 0.7) * (1 - ease(4.7, 5.2))
        return picture
            .scaleEffect(0.9 + 0.1 * v, anchor: at(183, 111))
            .rotationEffect(.degrees(-6 * (1 - v)), anchor: at(183, 111))
            .opacity(0.4 + 0.6 * v)
    }

    /// Story Length: the blue line steps under 6h, 12h, 24h and lands on 48h.
    private var storyLength: some View {
        // Centre and width of each label; the line is drawn under 48h, 82 points wide, centred at 273.
        let centres: [Double] = [62, 122, 187, 273]
        let widths: [Double] = [30, 42, 46, 82]
        let steps = [settle(0.9, 0.55), settle(1.7, 0.55), settle(2.5, 0.55), ease(4.6, 5.2)]
        let order = [1, 2, 3, 0]
        var c = centres[0], w = widths[0]
        for (i, f) in steps.enumerated() {
            c += (centres[order[i]] - c) * f
            w += (widths[order[i]] - w) * f
        }
        return ZStack {
            part(.box(0, 0, 340, 142))
            part(.box(0, 142, 218.5, 88))
            part(.box(218.5, 142, 121.5, 88))
                .scaleEffect(x: w / 82, y: 1, anchor: at(273, 154))
                .offset(x: (c - 273) * k)
        }
    }

    /// App Icons: the two icons behind close in a few degrees and fan back out. Each turns about
    /// the top of the front icon's edge, so its hidden side only ever goes further behind it.
    private var appIcons: some View {
        let v = settle(0.4, 0.7) - settle(1.5, 0.8)
        let front = CGRect(x: 104.3, y: 38.7, width: 131, height: 131)
        let shadow = CGRect(x: 134, y: 169.7, width: 71, height: 60.3)
        return ZStack {
            part(.sides(CGRect(x: 0, y: 0, width: 170, height: 230), front, 30, shadow))
                .rotationEffect(.degrees(-2.5 * v), anchor: at(104.3, 38.7))
            part(.sides(CGRect(x: 170, y: 0, width: 170, height: 230), front, 30, shadow))
                .rotationEffect(.degrees(2.5 * v), anchor: at(235.3, 38.7))
            part(.box(shadow.minX, shadow.minY, shadow.width, shadow.height))
            part(.round(front, 30))
        }
    }

    /// More Pins: the arrow slides out of the 5, then the 10 settles in.
    private var morePins: some View {
        let out = 1 - ease(4.7, 5.2)
        let arrow = settle(0.3, 0.6) * out
        let ten = settle(0.8, 0.7) * out
        return ZStack {
            part(.box(0, 0, 131, 230))
            part(.box(131, 0, 70, 230))
                .offset(x: -10 * k * (1 - arrow))
                .opacity(arrow)
            part(.box(201, 0, 139, 230))
                .scaleEffect(0.9 + 0.1 * ten, anchor: at(250.5, 114))
                .opacity(ten)
        }
    }

    /// Profile Visitors: the visitor rows arrive one by one.
    private var visitors: some View {
        let out = 1 - ease(4.7, 5.2)
        let tops: [CGFloat] = [0, 92, 156]
        let heights: [CGFloat] = [92, 64, 74]
        return ZStack {
            ForEach(0..<3, id: \.self) { i in
                let v = settle(0.1 + 0.25 * Double(i), 0.6) * out
                part(.box(0, tops[i], 340, heights[i]))
                    .offset(x: 24 * k * (1 - v))
                    .opacity(v)
            }
        }
    }

    /// Animated Avatar: the photo inside the ring slowly zooms in and out. The zoom is centred on
    /// the play button, so the button in the photo stays under the button drawn on top.
    private var animatedAvatar: some View {
        let zoom = 1 + 0.05 * (0.5 - 0.5 * cos(2 * Double.pi * t / PlusMotion.loop))
        let play = at(275.5, 173.5)
        return ZStack {
            picture
            part(.oval(CGPoint(x: 222.2, y: 120.2), 77.4))
                .scaleEffect(zoom, anchor: play)
                .mask { PlusCut.oval(CGPoint(x: 222.2, y: 120.2), 77.4) }
            part(.oval(CGPoint(x: 275.5, y: 173.5), 19.6))
                .scaleEffect(zoom, anchor: play)
        }
    }

    /// Story Rewatch: the ring's own colour runs once round the photo, then rests.
    private var rewatch: some View {
        let run = settle(0.3, 1.3)
        let shown = 1 - ease(4.7, 5.2)
        return ZStack {
            // The picture without its ring, the ring drawn back along its own path, the 2x chip on top.
            picture
                .mask {
                    ZStack {
                        Rectangle()
                        ring(to: 1).blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
            picture
                .mask { ring(to: run) }
                .opacity(shown)
            part(.round(CGRect(x: 213.4, y: 159.7, width: 69.2, height: 31.9), 15.95))
        }
    }

    /// The story ring's band, from the top clockwise to `to` (0 ... 1).
    private func ring(to: Double) -> some View {
        Circle()
            .trim(from: 0, to: max(0.0001, to))
            .stroke(lineWidth: 6.6 * k)
            .rotationEffect(.degrees(-90))
            .frame(width: 148.3 * k, height: 148.3 * k)
            .position(x: 170 * k, y: 115.7 * k)
    }

    /// Picture Bubbles: the bubbles drift a few points, up and back.
    private var bubbles: some View {
        let drift = 0.5 - 0.5 * cos(2 * Double.pi * t / PlusMotion.loop)
        return picture.offset(x: 1.5 * k * drift, y: -3 * k * drift)
    }

    /// Chat Key: the shield turns a little, like a key, and back.
    private var chatKey: some View {
        let turn = settle(0.3, 0.5) - settle(1.0, 0.6)
        return picture.rotationEffect(.degrees(-8 * turn), anchor: at(170, 90))
    }

    /// Chat Folders: the folder in front lifts once, holds, and settles back.
    private var folders: some View {
        let lift = settle(0.3, 0.6) - settle(2.6, 0.7)
        let front: [CGPoint] = [
            CGPoint(x: 141, y: 77.5), CGPoint(x: 269, y: 77.5), CGPoint(x: 279, y: 90),
            CGPoint(x: 276.5, y: 130), CGPoint(x: 267, y: 178), CGPoint(x: 250, y: 185.6),
            CGPoint(x: 160, y: 185.6), CGPoint(x: 143, y: 178), CGPoint(x: 133.5, y: 130),
            CGPoint(x: 131, y: 90),
        ]
        return ZStack {
            picture
            // Lifts less than it grows, so the still folder never shows under it.
            part(.poly(front))
                .scaleEffect(1 + 0.04 * lift, anchor: at(205, 131))
                .offset(y: -2 * k * lift)
                .opacity(lift > 0.001 ? 1 : 0)
        }
    }

    /// Channel Wallpaper: the front card's wallpaper crossfades to pink and back. The cut runs
    /// through the card's white edge, which a hue turn leaves white.
    private var channelWallpaper: some View {
        let pink = ease(0.6, 1.4) * (1 - ease(3.0, 3.8))
        return ZStack {
            picture
            part(.round(CGRect(x: 238.2 - 60.95, y: 115.8 - 84.5, width: 121.9, height: 169), 23.5, turn: 10))
                .hueRotation(.degrees(55))
                .opacity(pink)
        }
    }
}

/// One piece's outline on a feature picture, in the picture's own 340x230 points; drawn scaled to
/// whatever size the picture has.
private enum PlusCut: Shape {
    case box(CGFloat, CGFloat, CGFloat, CGFloat)
    /// A rounded rectangle, turned `turn` degrees about its centre.
    case round(CGRect, CGFloat, turn: Double = 0)
    case oval(CGPoint, CGFloat)
    case poly([CGPoint])
    /// A side of the App Icons fan: `area` minus the front icon and the shadow under it.
    case sides(CGRect, CGRect, CGFloat, CGRect)

    func path(in rect: CGRect) -> Path {
        let size = PlusFeaturePicture.size
        let fit = CGAffineTransform(scaleX: rect.width / size.width, y: rect.height / size.height)
            .concatenating(CGAffineTransform(translationX: rect.minX, y: rect.minY))
        var p = Path()
        switch self {
        case let .box(x, y, w, h):
            p.addRect(CGRect(x: x, y: y, width: w, height: h))
        case let .round(r, corner, turn):
            var q = Path(roundedRect: r, cornerRadius: corner, style: .continuous)
            if turn != 0 {
                let turnAbout = CGAffineTransform(translationX: -r.midX, y: -r.midY)
                    .concatenating(CGAffineTransform(rotationAngle: turn * .pi / 180))
                    .concatenating(CGAffineTransform(translationX: r.midX, y: r.midY))
                q = q.applying(turnAbout)
            }
            p.addPath(q)
        case let .oval(c, r):
            p.addEllipse(in: CGRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        case let .poly(points):
            p.addLines(points)
            p.closeSubpath()
        case let .sides(area, front, corner, shadow):
            p = Path(area)
                .subtracting(Path(roundedRect: front, cornerRadius: corner, style: .continuous))
                .subtracting(Path(shadow))
        }
        return p.applying(fit)
    }
}

/// owner 2026-11-29: the Shared Wallpaper picture, options A + F from the design page. One big
/// speech bubble with "New look?" in it and two friends' faces below; once per loop a paint roller
/// rolls across the bubble and paints the new wallpaper (violet with white stars) over the old
/// plain fill, "Love it!" settles in, and the finished bubble holds. Drawn from `t` alone, in the
/// picture's 340x230 points (the shapes are laid out in the design page's 340x300 frame and
/// fitted in by `fit`). No image asset.
private struct PlusSharedWallpaperPicture: View {
    /// Seconds into the loop (`PlusMotion.loop`).
    let t: Double

    /// The finished picture's second (inside the hold): bubble painted, roller gone, both pills.
    static let still: Double = 3.6

    private static let fit: CGFloat = 0.81
    private static let oldFill = PlusFeaturePicture.color(0xC4B5FD)
    private static let grape = PlusFeaturePicture.color(0x8B5CF6)
    private static let sun = PlusFeaturePicture.color(0xFBBF24)
    private static let deep = PlusFeaturePicture.color(0x2563EB)
    private static let mint = PlusFeaturePicture.color(0x34D399)
    private static let sky = PlusFeaturePicture.color(0x0EA5E9)
    private static let ink = PlusFeaturePicture.color(0x0F172A)
    private static let shade = Color(red: 0.36, green: 0.30, blue: 0.75).opacity(0.18)

    /// The bubble: a rounded body and a tail pointing down between the two faces.
    private static let bubble: Path = {
        let body = Path(roundedRect: CGRect(x: 32, y: 50, width: 276, height: 156),
                        cornerRadius: 28, style: .continuous)
        var tail = Path()
        tail.move(to: CGPoint(x: 148.5, y: 204))
        tail.addLine(to: CGPoint(x: 191.5, y: 204))
        tail.addLine(to: CGPoint(x: 170, y: 232))
        tail.closeSubpath()
        return body.union(tail)
    }()

    /// The wallpaper's stars, one every 34 points, over the whole bubble (clipped to it when drawn).
    private static let stars: Path = {
        let star: [CGPoint] = [
            CGPoint(x: 17, y: 7), CGPoint(x: 20, y: 14), CGPoint(x: 27, y: 15), CGPoint(x: 22, y: 20),
            CGPoint(x: 23, y: 27), CGPoint(x: 17, y: 24), CGPoint(x: 11, y: 27), CGPoint(x: 12, y: 20),
            CGPoint(x: 7, y: 15), CGPoint(x: 14, y: 14),
        ]
        var p = Path()
        for i in 0..<10 {
            for j in 1..<7 {
                let dx = CGFloat(i) * 34, dy = CGFloat(j) * 34
                p.addLines(star.map { CGPoint(x: $0.x + dx, y: $0.y + dy) })
                p.closeSubpath()
            }
        }
        return p
    }()

    var body: some View {
        Canvas { ctx, size in
            let size0 = PlusFeaturePicture.size
            ctx.scaleBy(x: size.width / size0.width, y: size.height / size0.height)
            ctx.translateBy(x: 170, y: 6)
            ctx.scaleBy(x: Self.fit, y: Self.fit)
            ctx.translateBy(x: -170, y: -20)

            // 0 ... 0.3 the roller fades in left of the bubble, 0.3 ... 2.1 it rolls across,
            // 2.1 ... 2.5 it lifts away; "Love it!" settles in 2.0 ... 2.5; hold; 4.7 ... 5.2 the
            // new wallpaper and "Love it!" fade back to the first frame.
            let back = 1 - plusRamp(t, PlusMotion.reset - 0.1, PlusMotion.loop)
            let rollerX = 22 + 296 * plusRamp(t, 0.3, 2.1)
            let rollerShown = plusRamp(t, 0, 0.3) * (1 - plusRamp(t, 2.1, 2.5))
            let rollerLift = 10 * plusRamp(t, 2.1, 2.5)
            let love = plusRamp(t, 2.0, 2.5) * back

            // The bubble, old plain fill, with a soft shadow like the other pictures.
            ctx.drawLayer { l in
                l.addFilter(.shadow(color: Self.shade, radius: 14, x: 0, y: 8))
                l.fill(Self.bubble, with: .color(Self.oldFill))
            }
            // The new wallpaper, painted up to the roller.
            if rollerX > 32, back > 0 {
                ctx.drawLayer { l in
                    l.opacity = back
                    l.clip(to: Self.bubble)
                    l.clip(to: Path(CGRect(x: 0, y: 0, width: rollerX, height: 300)))
                    l.fill(Self.bubble, with: .color(Self.grape))
                    l.fill(Self.stars, with: .color(.white.opacity(0.45)))
                }
            }

            // "New look?"
            ctx.fill(Path(roundedRect: CGRect(x: 60, y: 80, width: 96, height: 30), cornerRadius: 15),
                     with: .color(.white))
            ctx.draw(Text("New look?").font(.system(size: 13, weight: .medium)).foregroundColor(Self.ink),
                     at: CGPoint(x: 108, y: 95))

            // "Love it!"
            if love > 0 {
                ctx.drawLayer { l in
                    l.opacity = love
                    let scale = 0.9 + 0.1 * love
                    l.translateBy(x: 232, y: 161)
                    l.scaleBy(x: scale, y: scale)
                    l.translateBy(x: -232, y: -161)
                    l.fill(Path(roundedRect: CGRect(x: 184, y: 146, width: 96, height: 30), cornerRadius: 15),
                           with: .color(Self.sun))
                    l.draw(Text("Love it!").font(.system(size: 13, weight: .semibold)).foregroundColor(Self.ink),
                           at: CGPoint(x: 232, y: 161))
                }
            }

            // The two friends.
            for (x, color, letter) in [(CGFloat(118), Self.mint, "A"), (CGFloat(222), Self.sky, "H")] {
                let ring = Path(ellipseIn: CGRect(x: x - 24, y: 238, width: 48, height: 48))
                ctx.drawLayer { l in
                    l.addFilter(.shadow(color: Self.shade, radius: 8, x: 0, y: 4))
                    l.fill(ring, with: .color(color))
                }
                ctx.stroke(ring, with: .color(.white), lineWidth: 4)
                ctx.draw(Text(verbatim: letter).font(.system(size: 18, weight: .bold)).foregroundColor(.white),
                         at: CGPoint(x: x, y: 262))
            }

            // The paint roller: the yellow roller with its blue handle on top.
            if rollerShown > 0 {
                ctx.drawLayer { l in
                    l.opacity = rollerShown
                    l.translateBy(x: 0, y: -rollerLift)
                    l.fill(Path(roundedRect: CGRect(x: rollerX - 10, y: 40, width: 20, height: 176), cornerRadius: 10),
                           with: .color(Self.sun))
                    l.fill(Path(roundedRect: CGRect(x: rollerX - 18, y: 32, width: 36, height: 20), cornerRadius: 8),
                           with: .color(Self.deep))
                }
            }
        }
    }
}

/// Scratch Card (owner 2026-11-29: "scratch card plus sheet is empty"): a photo under the Love
/// cover; a finger rubs a path across it and the photo shows through, then a hold, then the cover
/// fades back for the next loop. Drawn in the picture's own 340x230 points like the wallpaper one.
private struct PlusScratchCardPicture: View {
    let t: Double

    /// The finished picture's second (inside the hold): most of the cover rubbed away.
    static let still: Double = 3.6

    private static let card = CGRect(x: 100, y: 10, width: 140, height: 210)
    private static let shape = Path(roundedRect: card, cornerRadius: 24, style: .continuous)
    private static let shade = Color(red: 0.55, green: 0.15, blue: 0.35).opacity(0.20)

    /// The finger's path: a zigzag down the card.
    private static let rub: Path = {
        var p = Path()
        p.move(to: CGPoint(x: 122, y: 42))
        p.addLine(to: CGPoint(x: 214, y: 58))
        p.addLine(to: CGPoint(x: 126, y: 92))
        p.addLine(to: CGPoint(x: 218, y: 112))
        p.addLine(to: CGPoint(x: 124, y: 146))
        p.addLine(to: CGPoint(x: 216, y: 166))
        p.addLine(to: CGPoint(x: 130, y: 196))
        return p
    }()

    private static func c(_ rgb: UInt32) -> Color { PlusFeaturePicture.color(rgb) }

    var body: some View {
        Canvas { ctx, size in
            let size0 = PlusFeaturePicture.size
            ctx.scaleBy(x: size.width / size0.width, y: size.height / size0.height)

            // 0.4 ... 2.6 the finger rubs along the path; hold; 4.7 ... 5.2 the cover fades back.
            let done = plusRamp(t, 0.4, 2.6)
            let back = plusRamp(t, PlusMotion.reset - 0.1, PlusMotion.loop)
            let finger = plusRamp(t, 0.1, 0.4) * (1 - plusRamp(t, 2.6, 3.0))

            // The photo: sky, sun, two hills, with a soft shadow.
            ctx.drawLayer { l in
                l.addFilter(.shadow(color: Self.shade, radius: 14, x: 0, y: 8))
                l.fill(Self.shape, with: .color(.white))
            }
            ctx.drawLayer { l in
                l.clip(to: Self.shape)
                l.fill(Self.shape, with: .linearGradient(Gradient(colors: [Self.c(0x7DD3FC), Self.c(0xFDE68A)]),
                                                         startPoint: CGPoint(x: 170, y: 10), endPoint: CGPoint(x: 170, y: 220)))
                l.fill(Path(ellipseIn: CGRect(x: 182, y: 46, width: 38, height: 38)), with: .color(Self.c(0xFBBF24)))
                l.fill(Path(ellipseIn: CGRect(x: 60, y: 150, width: 170, height: 120)), with: .color(Self.c(0x34D399)))
                l.fill(Path(ellipseIn: CGRect(x: 150, y: 166, width: 150, height: 110)), with: .color(Self.c(0x10B981)))
            }

            // The Love cover, rubbed away along the finger's path so far.
            let cover = { (l: inout GraphicsContext) in
                l.fill(Self.shape, with: .linearGradient(Gradient(colors: [Self.c(0xFFE1EB), Self.c(0xFFB0C7), Self.c(0xFFD2DF)]),
                                                         startPoint: CGPoint(x: 100, y: 10), endPoint: CGPoint(x: 240, y: 220)))
                for (e, x, y) in [("💗", 130.0, 40.0), ("💖", 206.0, 84.0), ("💕", 136.0, 132.0), ("❤️", 204.0, 178.0)] {
                    l.draw(Text(verbatim: e).font(.system(size: 22)), at: CGPoint(x: x, y: y))
                }
            }
            ctx.drawLayer { l in
                l.clip(to: Self.shape)
                cover(&l)
                if done > 0 {
                    l.blendMode = .destinationOut
                    l.stroke(Self.rub.trimmedPath(from: 0, to: done), with: .color(.black),
                             style: StrokeStyle(lineWidth: 36, lineCap: .round, lineJoin: .round))
                }
            }
            // The cover coming back at the end of the loop.
            if back > 0 {
                ctx.drawLayer { l in
                    l.opacity = back
                    l.clip(to: Self.shape)
                    cover(&l)
                }
            }

            // The fingertip.
            if finger > 0, let at = Self.rub.trimmedPath(from: 0, to: max(done, 0.001)).currentPoint {
                ctx.drawLayer { l in
                    l.opacity = finger
                    l.addFilter(.shadow(color: .black.opacity(0.25), radius: 6, x: 0, y: 3))
                    l.fill(Path(ellipseIn: CGRect(x: at.x - 13, y: at.y - 13, width: 26, height: 26)),
                           with: .color(.white))
                }
            }
        }
    }
}

/// owner 2026-11-28: the sheet's top carries the feature's colour. A vertical wash of the tint from
/// the top edge, clear by about the middle (under the title). Every tint is drawn and only the page
/// in view shows, so paging between features cross-fades the colour.
struct PlusSheetGlow: View {
    /// The feature in view.
    let id: String
    /// Every feature the sheet can show (one feature for the gate sheet).
    var ids: [String] = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let strength = scheme == .dark ? 0.35 : 0.27
        let all = ids.isEmpty ? [id] : ids
        ZStack {
            ForEach(Array(Set(all.map(Self.key)).sorted()), id: \.self) { key in
                LinearGradient(stops: [.init(color: Self.color(key).opacity(strength), location: 0),
                                       .init(color: Self.color(key).opacity(0), location: 0.5)],
                               startPoint: .top, endPoint: .bottom)
                    .opacity(key == Self.key(id) ? 1 : 0)
            }
        }
        .animation(.easeInOut(duration: 0.35), value: Self.key(id))
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Features sharing a tint share one layer, so the colour does not flicker between them.
    private static func key(_ id: String) -> String {
        guard let rgb = PlusFeaturePicture.tints[id] else { return "plus" }
        return String(rgb, radix: 16)
    }

    private static func color(_ key: String) -> Color {
        guard key != "plus", let rgb = UInt32(key, radix: 16) else { return PlusBadgeStyle.color }
        return PlusFeaturePicture.color(rgb)
    }
}

/// The stage every preview stands on: the sheet's own grey with a soft light of the Plus blue from
/// the top, melting into the sheet's colour at the bottom, so there is no box edge anywhere.
private struct PlusStage<Content: View>: View {
    let content: Content
    @Environment(\.colorScheme) private var scheme

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        let dark = scheme == .dark
        let sheet = Color(uiColor: .systemBackground)
        ZStack {
            Color(uiColor: .secondarySystemBackground)
            RadialGradient(colors: [PlusBadgeStyle.color.opacity(dark ? 0.26 : 0.13), PlusBadgeStyle.color.opacity(0)],
                           center: .top, startRadius: 10, endRadius: 340)
            LinearGradient(stops: [.init(color: sheet.opacity(0), location: 0.45),
                                   .init(color: sheet, location: 1)],
                           startPoint: .top, endPoint: .bottom)
            content
        }
        .clipped()
    }
}

/// A piece of a phone screen rising from the bottom of the stage: the app's own page colour, the
/// rounded top corners of a screen, a soft shadow, and the bottom fading into the stage.
private struct PlusScreenSlice<Content: View>: View {
    var width: CGFloat
    var radius: CGFloat
    var top: CGFloat
    var fill: Color?
    let content: Content
    @Environment(\.colorScheme) private var scheme

    init(width: CGFloat = 288, radius: CGFloat = 34, top: CGFloat = 34, fill: Color? = nil,
         @ViewBuilder content: () -> Content) {
        self.width = width
        self.radius = radius
        self.top = top
        self.fill = fill
        self.content = content()
    }

    var body: some View {
        let dark = scheme == .dark
        let shape = UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: 0,
                                           bottomTrailingRadius: 0, topTrailingRadius: radius,
                                           style: .continuous)
        content
            .frame(width: width)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(fill ?? Theme.bg(dark))
            .clipShape(shape)
            .overlay(shape.stroke(Color.primary.opacity(dark ? 0.14 : 0.06), lineWidth: 1))
            .mask(LinearGradient(stops: [.init(color: .black, location: 0),
                                         .init(color: .black, location: 0.7),
                                         .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .shadow(color: .black.opacity(dark ? 0.5 : 0.10), radius: 22, x: 0, y: 8)
            .padding(.top, top)
    }
}

/// The app's own marks and pictures, made once.
@MainActor
private enum PlusPreviewArt {
    /// Fariin's own icon, for the official channel's face and the home screen.
    static let appIcon: UIImage? = UIImage(named: "icon-1024") ?? primaryIcon()
    /// The Plus icons the picker offers, in its order (`PlusAppIcons.offered`: every Plus icon
    /// except Plus Black and Plus Blue, which the picker no longer lists).
    static let plusIcons: [UIImage?] = PlusAppIcons.offered.map { UIImage(named: $0.name) }
    /// The verified seal at the chat list's 15pt slot (`VerifiedMark`'s own drawing and measure).
    static let tick: UIImage = VerifiedMark.badge(size: 15 * VerifiedMark.scale, blue: VerifiedMark.blue,
                                                  weight: VerifiedMark.weight)

    private static func primaryIcon() -> UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let last = files.last else { return nil }
        return UIImage(named: last)
    }

    /// The Plus star at a name, drawn the way `PlusBadge` draws it in a `side` slot.
    static func star(_ side: CGFloat) -> some View {
        PlusBadgeImage(size: PlusBadgeStyle.side(slot: side))
            .frame(width: PlusBadgeStyle.width(slot: side), height: side)
    }

    /// The verified seal in the chat list's 15pt slot.
    static func verified() -> some View {
        Image(uiImage: tick).frame(width: 15, height: 15)
    }

    /// The Plus star in white, for places on the Plus blue.
    static func whiteStar(_ side: CGFloat) -> some View {
        Image("ic_plus_badge").renderingMode(.template).resizable().scaledToFit()
            .foregroundStyle(.white)
            .frame(width: side, height: side)
    }
}

// MARK: Shared pieces (the real screens' look, at the previews' size)

/// A face without a person in it: one of the app's own avatar gradients (`AvatarPalette`) with two
/// soft light shapes, like an out-of-focus photo. `seed` picks the gradient; -1 is Fariin's own icon
/// (the official channel).
private struct MiniFace: View {
    let seed: Int
    var size: CGFloat = 44

    var body: some View {
        Group {
            if seed < 0 {
                if let icon = PlusPreviewArt.appIcon {
                    Image(uiImage: icon).resizable().scaledToFill()
                } else {
                    Color.black
                }
            } else {
                art
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(Circle().stroke(Color.primary.opacity(0.06), lineWidth: 0.5))
    }

    private var art: some View {
        let colors = AvatarPalette.gradients[seed % AvatarPalette.gradients.count]
        return ZStack {
            LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle()
                .fill(.white.opacity(0.22))
                .frame(width: size * 0.95, height: size * 0.95)
                .offset(x: size * 0.34, y: size * 0.4)
            Circle()
                .fill(.white.opacity(0.16))
                .frame(width: size * 0.42, height: size * 0.42)
                .offset(x: -size * 0.2, y: -size * 0.2)
        }
    }
}

/// A chat's header: the back arrow, the name with "online" under it, the face on the right.
private struct MiniChatHeader: View {
    let seed: Int
    let name: String
    var compact = false

    var body: some View {
        ZStack {
            HStack {
                Image(systemName: "chevron.left")
                    .font(.system(size: compact ? 11 : 15, weight: .semibold))
                Spacer()
                MiniFace(seed: seed, size: compact ? 20 : 30)
            }
            VStack(spacing: 0) {
                Text(name).font(.system(size: compact ? 11 : 14, weight: .semibold))
                Text("online").font(.system(size: compact ? 9 : 11)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, compact ? 10 : 14)
        .padding(.top, compact ? 10 : 14)
        .padding(.bottom, compact ? 4 : 6)
    }
}

// MARK: Fariin's own screens, fed with sample data
//
// ⛔ THE PREVIEWS ARE FARIIN'S OWN SCREENS (owner 2026-11-21, a screenshot of "Animated Profile
// Picture": a gradient orb, "Ayaan" and round Message/Call/Video buttons, not how Fariin's profile
// looks). Each scene draws the app's real views (the profile poster header, the chat list's rows,
// the chat's bubbles, the viewers panel, the pickers and pages), fed with the sample people below,
// at a phone's own width and scaled down (`PlusPhone`). Nothing in a preview can be tapped and
// nothing asks the server: the sample uids are answered on the phone (`PlusStore.showsBadge`,
// `AvatarVideoIndex.playable`), their pictures are drawn here and put in the image cache under a
// local address, the chats are demo chats (plain text, no keys) and the pages take a preview value.

/// The previews' sample people. Their pictures hold no people: one of the app's own avatar
/// gradients with two soft light shapes, like an out-of-focus photo.
enum PlusPreviewPeople {
    /// Every sample uid starts with this, which is how the stores know not to ask about it.
    static let prefix = "plusprev-"
    static func isSample(_ uid: String) -> Bool { uid.hasPrefix(prefix) }
    /// The sample people who wear the Plus star.
    static let plusUids: Set<String> = [prefix + "ayaan"]

    struct Person {
        let key: String
        let name: String
        let seed: Int
        /// Another sample person's picture (the same face, a different account), else its own.
        var face: String? = nil
        var uid: String { PlusPreviewPeople.prefix + key }
        var photo: String { "https://fariin.local/plusprev-\(face ?? key).png" }
    }

    static let ayaan = Person(key: "ayaan", name: "Ayaan", seed: 0)
    /// Ayaan before Plus: the same face, no star.
    static let ayaanFree = Person(key: "ayaan-free", name: "Ayaan", seed: 0, face: "ayaan")
    static let hodan = Person(key: "hodan", name: "Hodan", seed: 1)
    static let maryan = Person(key: "maryan", name: "Maryan", seed: 2)
    static let yusuf = Person(key: "yusuf", name: "Yusuf", seed: 3)
    static let abdi = Person(key: "abdi", name: "Abdi", seed: 4)
    static let sagal = Person(key: "sagal", name: "Sagal", seed: 5)
    static let nimco = Person(key: "nimco", name: "Nimco", seed: 6)
    static let liban = Person(key: "liban", name: "Liban", seed: 7)
    static let mum = Person(key: "mum", name: "Mum", seed: 8)
    static let family = Person(key: "family", name: "Family", seed: 9)
    static let team = Person(key: "team", name: "Team", seed: 10)
    static let design = Person(key: "design", name: "Design", seed: 11)
    static let fariin = Person(key: "fariin", name: "Fariin", seed: 2)
    static let techSomali = Person(key: "tech-somali", name: "Tech Somali", seed: 3)
    static let dailyNews = Person(key: "daily-news", name: "Daily News", seed: 6)

    /// Everyone whose picture is drawn (Ayaan's second account shares Ayaan's).
    private static let drawnPeople: [Person] = [ayaan, hodan, maryan, yusuf, abdi, sagal, nimco, liban,
                                                mum, family, team, design, fariin, techSomali, dailyNews]

    /// Me, as the sample chats know me: the signed-in uid, so my bubbles sit on my side with my
    /// ticks; a sample one before sign-in.
    static var me: String { AuthService.shared.uid ?? prefix + "me" }

    @MainActor private static var drawn = false

    /// Draws every sample picture once and puts it in the image cache under its local address, so
    /// the app's own avatar views find it at once and nothing is downloaded.
    @MainActor static func prepare() {
        guard !drawn else { return }
        drawn = true
        for p in drawnPeople {
            let image = face(p.seed)
            DiskImageCache.shared.store(image, data: image.pngData(), for: p.photo)
        }
    }

    /// The gradient and the two soft light shapes (`MiniFace`'s drawing, as a picture).
    @MainActor private static func face(_ seed: Int) -> UIImage {
        let side: CGFloat = 240
        let colors = AvatarPalette.gradients[seed % AvatarPalette.gradients.count].map { UIColor($0).cgColor }
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
            let cg = ctx.cgContext
            if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray,
                                  locations: nil) {
                cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: side, y: side), options: [])
            }
            cg.setFillColor(UIColor.white.withAlphaComponent(0.22).cgColor)
            cg.fillEllipse(in: CGRect(x: side * 0.365, y: side * 0.425, width: side * 0.95, height: side * 0.95))
            cg.setFillColor(UIColor.white.withAlphaComponent(0.16).cgColor)
            cg.fillEllipse(in: CGRect(x: side * 0.09, y: side * 0.09, width: side * 0.42, height: side * 0.42))
        }
    }
}

/// The sample chats and messages, built the way a demo chat is (`DemoMode`): the `demo-` id keeps
/// the last line plain text, so nothing is decrypted and nothing can be opened.
enum PlusPreviewChats {
    static let cid = "demo-plusprev"

    /// A one-to-one chat with `p`, as the chat list holds it.
    static func chat(_ p: PlusPreviewPeople.Person, last: String, minutesAgo: Double, mine: Bool = false,
                     unread: Int = 0, pinned: Bool = false) -> Conversation {
        let me = PlusPreviewPeople.me
        let at = Date().addingTimeInterval(-minutesAgo * 60)
        var data: [String: Any] = [
            "users": [me, p.uid],
            "names": [p.uid: p.name, me: "You"],
            "photos": [p.uid: p.photo],
            "lastSender": mine ? me : p.uid,
            "lastMessage": last,
            "updatedAt": Timestamp(date: at),
        ]
        if mine { data["delivered"] = [p.uid: (at.timeIntervalSince1970 + 5) * 1000] }
        if unread > 0 { data["unreadCount"] = [me: unread] }
        if pinned { data["pinnedBy"] = [me: true] }
        return Conversation(id: "\(cid)-\(p.key)", data: data)
    }

    /// A group chat: its own picture and title, the last line with who wrote it.
    static func group(_ g: PlusPreviewPeople.Person, sender: PlusPreviewPeople.Person, last: String,
                      minutesAgo: Double, unread: Int = 0, pinned: Bool = false) -> Conversation {
        let me = PlusPreviewPeople.me
        var data: [String: Any] = [
            "type": "group", "title": g.name, "avatarUrl": g.photo,
            "users": [me, sender.uid], "names": [me: "You", sender.uid: sender.name],
            "lastSender": sender.uid, "lastMessage": last,
            "updatedAt": Timestamp(date: Date().addingTimeInterval(-minutesAgo * 60)),
            "createdBy": sender.uid,
        ]
        if unread > 0 { data["unreadCount"] = [me: unread] }
        if pinned { data["pinnedBy"] = [me: true] }
        return Conversation(id: "\(cid)-\(g.key)", data: data)
    }

    /// A plain text message, as an opened chat holds it.
    static func message(_ id: String, from author: String, _ text: String, minutesAgo: Double) -> Message {
        Message(demoId: PlusPreviewPeople.prefix + id, from: author, text,
                Date().addingTimeInterval(-minutesAgo * 60))
    }

    /// The shared-wallpaper notice, worded per reader by the chat ("You set …" / "Ayaan set …").
    static func wallpaperNotice(setBy author: String) -> Message {
        var m = message("wallpaper", from: author, "Ayaan " + ChatService.pairWallpaperSetAction, minutesAgo: 1)
        m.type = "system"
        return m
    }
}

/// A phone's own width: the real views draw at the sizes they were made for, and `PlusPhone`
/// scales the result down to the preview.
enum PlusScreen {
    static let width: CGFloat = 390
}

/// A real screen at a phone's width, scaled down to `width` × `height` on the stage. `shift` moves a
/// tall page up by that many of its own points, so the part that matters shows. Nothing in it takes
/// a tap.
private struct PlusPhone<Content: View>: View {
    let width: CGFloat
    let height: CGFloat
    let shift: CGFloat
    let content: Content

    init(width: CGFloat = 288, height: CGFloat = 326, shift: CGFloat = 0,
         @ViewBuilder content: () -> Content) {
        self.width = width
        self.height = height
        self.shift = shift
        self.content = content()
    }

    var body: some View {
        let k = width / PlusScreen.width
        let h = height / k
        content
            .frame(width: PlusScreen.width, height: h + shift, alignment: .top)
            .offset(y: -shift)
            .frame(width: PlusScreen.width, height: h, alignment: .top)
            .clipped()
            .scaleEffect(k)
            .frame(width: width, height: height)
            .allowsHitTesting(false)
    }
}

/// One of the chat's real rows (`MessageRowCell`, built by `MessageRowModelBuilder` and laid out by
/// `MessageRowLayout`, as in a chat) for a sample message: a picture style, a bubble colour, a
/// wallpaper, a notice and a channel post all come out as the chat draws them. Built again only when
/// what it shows changes, not on every frame of the preview's clock.
private struct PlusMessageRow: UIViewRepresentable {
    let message: Message
    let dark: Bool
    /// Whose phone: the signed-in account unless the scene shows someone else's.
    var me: String? = nil
    var chatColor: ChatColorSpec? = nil
    var onWallpaper = false
    /// The channel's title for a channel post; nil in a one-to-one chat.
    var channel: String? = nil
    var names: [String: String] = [:]

    final class Host: UIView {
        let cell = MessageRowCell(frame: .zero)
        var key = ""
        var height: CGFloat = 1

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            addSubview(cell)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func layoutSubviews() {
            super.layoutSubviews()
            cell.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        }
    }

    func makeUIView(context: Context) -> Host { Host(frame: .zero) }

    func updateUIView(_ host: Host, context: Context) { show(in: host) }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Host, context: Context) -> CGSize? {
        show(in: uiView)
        return CGSize(width: PlusScreen.width, height: uiView.height)
    }

    private func show(in host: Host) {
        let viewer = me ?? PlusPreviewPeople.me
        let key = [message.id, message.text, message.bubbleStyle ?? "", message.type ?? "", viewer,
                   dark ? "d" : "l", onWallpaper ? "w" : "p", chatColor?.stored ?? "", channel ?? ""]
            .joined(separator: "|")
        guard key != host.key else { return }
        host.key = key
        host.overrideUserInterfaceStyle = dark ? .dark : .light
        guard let model = MessageRowModelBuilder.model(for: message, at: 0, ctx: rowContext(viewer),
                                                       isFirstInCluster: true, isLastInCluster: true,
                                                       dateHeader: nil, topSpacing: 0) else {
            host.height = 1
            return
        }
        var plan = MessageRowLayout.plan(model, width: PlusScreen.width)
        // No live wallpaper blur behind a preview row: the plain incoming fill, as the chat's own
        // screenshot pictures draw it (`ShotRowUIView`).
        if case .bubble(var b) = plan.body, b.fill.isWallpaperBlur {
            b.fill = .received
            plan.body = .bubble(b)
        }
        host.height = plan.height
        host.cell.frame = CGRect(x: 0, y: 0, width: PlusScreen.width, height: plan.height)
        host.cell.configure(model, plan: plan, cid: PlusPreviewChats.cid)
        host.cell.setOnScreen(true)
        host.setNeedsLayout()
    }

    private func rowContext(_ viewer: String) -> MessageRowContext {
        let names = self.names
        let isChannel = channel != nil
        return MessageRowContext(
            me: viewer, cid: PlusPreviewChats.cid, isGroup: isChannel, isChannel: isChannel,
            channelTitle: channel ?? "", channelVerified: isChannel,
            channelReactionsOn: false, channelCanReact: false,
            dark: dark, selecting: false, wasSelecting: false, selectedIds: [],
            highlightId: nil, firstUnreadId: nil, chatColor: chatColor,
            onWallpaper: onWallpaper, wallpaperBlur: nil,
            // Read a minute from now, so my sample messages carry the read ticks.
            otherLastReadMillis: (Date().timeIntervalSince1970 + 60) * 1000, iBlocked: false,
            searchTerm: "",
            nameFor: { names[$0] ?? "" }, avatarFor: { _ in nil },
            resolveOriginal: { _ in nil })
    }
}

/// The story viewers panel itself (`StoryViewersPanelView`, UIKit, always dark), with sample viewers
/// and the rewatch counts handed in (`previewRewatch`, so nothing is asked of the server).
private struct PlusViewersPanel: UIViewRepresentable {
    let viewers: [StoryViewerInfo]
    let rewatch: [String: Int]

    func makeUIView(context: Context) -> StoryViewersPanelView {
        let panel = StoryViewersPanelView(storyId: PlusPreviewPeople.prefix + "story")
        panel.isUserInteractionEnabled = false
        panel.previewRewatch = rewatch
        panel.viewers = viewers
        return panel
    }

    func updateUIView(_ panel: StoryViewersPanelView, context: Context) {
        panel.previewRewatch = rewatch
    }
}

/// A view the real send effect plays inside (`SendEffects.play(_:in:)`): a new `fire` number plays
/// it once; -1 is "not sent yet". Reduce Motion: nothing plays, as for a real message.
private struct PlusEffectHost: UIViewRepresentable {
    let effect: SendEffect
    let fire: Int

    @MainActor final class Coordinator {
        var fired = -1
        var stop: () -> Void = {}
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let v = UIView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.clipsToBounds = true
        return v
    }

    func updateUIView(_ v: UIView, context: Context) {
        let c = context.coordinator
        guard fire >= 0 else { c.fired = -1; return }
        guard fire != c.fired else { return }
        c.fired = fire
        c.stop()
        let effect = self.effect
        // After this layout pass, so the view has its size.
        Task { @MainActor in c.stop = SendEffects.play(effect, in: v) }
    }

    static func dismantleUIView(_ v: UIView, coordinator: Coordinator) {
        coordinator.stop()
    }
}

/// The top of a chat at a phone's size: the back chevron and the face, the name and its line between
/// them on glass. Drawn to the chat header's look (the header itself is UIKit with live state).
private struct PlusChatTopBar: View {
    let person: PlusPreviewPeople.Person
    var subtitle = "online"
    var verified = false

    var body: some View {
        ZStack {
            HStack {
                Image(systemName: "chevron.left")
                    .font(.system(size: 19, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle())
                Spacer()
                AvatarView(name: person.name, photoUrl: person.photo, size: 44)
            }
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Text(person.name).font(.headline).lineLimit(1)
                    if verified { VerifiedTick(size: 15) }
                }
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .liquidGlass(Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }
}

/// The chat list's screen: its own bar (the filter menu, "Chats", Explore and the compose button,
/// as `MainShell` builds it) over the rows.
private struct PlusChatList<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                content
            }
            .scrollDisabled(true)
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {} label: { Image(systemName: "line.3.horizontal.decrease") }
                        .tint(.primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {} label: {
                        Image(systemName: "safari").frame(width: 44, height: 44)
                    }
                    .tint(.primary)
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button {} label: {
                        Image(systemName: "square.and.pencil").foregroundStyle(Color.onFariinAction).offset(y: -1.5)
                    }
                    .buttonStyle(.glassProminent)
                    .tint(Color.fariinAction)
                }
            }
        }
    }
}

/// One of the app's own chat wallpapers (`ChatWallpapers`, the built-in ones).
private struct PlusChatWallpaper: View {
    let dark: Bool
    var index = 0

    var body: some View {
        let all = ChatWallpapers.all
        if all.isEmpty {
            Theme.bg(dark)
        } else {
            GradientWallpaperView(g: all[index % all.count], dark: dark)
        }
    }
}

/// The finger at a phone's size: a soft white circle that shrinks a little and brightens while it
/// presses.
private struct PlusTapMark: View {
    let pressed: Double

    var body: some View {
        Circle()
            .fill(Color.white.opacity(0.42 + 0.2 * pressed))
            .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 2))
            .frame(width: 40, height: 40)
            .scaleEffect(1 - 0.18 * CGFloat(pressed))
            .shadow(color: .black.opacity(0.25), radius: 5, x: 0, y: 2)
    }
}

/// 0 outside `a ..< b`, rising to 1 halfway and back to 0: one press, drawn from the clock.
private func plusBump(_ s: Double, _ a: Double, _ b: Double) -> Double {
    guard s > a, s < b, b > a else { return 0 }
    return sin(Double.pi * (s - a) / (b - a))
}

// MARK: The scenes

/// Picks the scene for a feature id.
private struct PlusPreviewScene: View {
    let id: String
    /// Seconds into the loop.
    let s: Double
    /// Loops played so far (Send Effects shows the next effect each time).
    let round: Int

    /// The Reduce Motion frame: a moment where the feature has already happened.
    static func still(_ id: String) -> Double {
        switch id {
        case "storyExpiry": return 2.1       // the menu open, 48 Hours ticked
        case "appIcons": return 1.0          // the first Plus icon ringed in the picker
        case "pictureBubbles": return 3.0    // a picture bubble on
        case "sendEffects": return 2.2       // the effect in the air
        case "chatFolders": return 1.5       // a folder picked
        case "chatKey": return 4.0           // the own key typed
        default: return 3.4
        }
    }

    var body: some View {
        switch id {
        case "badge": BadgeScene(s: s)
        case "storyExpiry": StoryLengthScene(s: s)
        case "appIcons": AppIconsScene(s: s)
        case "morePins": PinsScene(s: s)
        case "profileVisitors": VisitorsScene(s: s)
        case "animatedAvatar": AnimatedAvatarScene(s: s)
        case "storyRewatch": RewatchScene(s: s)
        case "pictureBubbles": PictureBubblesScene(s: s)
        case "sharedWallpaper": WallpaperScene(s: s, round: round)
        case "sendEffects": SendEffectsScene(s: s, round: round)
        case "chatKey": ChatKeyScene(s: s)
        case "gifts": GiftScene(s: s)
        case "chatFolders": FoldersScene(s: s)
        case "tagSearch": TagSearchScene(s: s)
        default: PlusBadgeImage(size: 64)
        }
    }
}

/// Story Length: the story editor itself, small (owner 2026-11-20: the ring and the segmented
/// control were too abstract). A tap lands on the dashed ring at the caption bar's end, the ring's
/// menu opens from it, the tap moves to "48 Hours", the menu closes and the ring reads 48.
/// Everything stands on one fixed grid (`Geo`) so the tap knows where the ring and the rows are.
/// Reduce Motion: the menu open with 48 Hours ticked (`still` = 2.1).
private struct StoryLengthScene: View {
    let s: Double

    /// The mini editor's measures, in points: the black screen, the photo card on it, the caption
    /// pill inside the card, the ring at the pill's end, the menu above it and the tool row under it.
    private enum Geo {
        static let screen = CGSize(width: 214, height: 330)
        static let card = CGRect(x: 5, y: 5, width: 204, height: 270)
        static let pill = CGRect(x: 15, y: 237, width: 184, height: 28)
        static let ring = CGPoint(x: 183, y: 251)
        static let toolRowY: CGFloat = 302.5
        static let menuWidth: CGFloat = 172
        static let headerHeight: CGFloat = 36
        static let rowHeight: CGFloat = 26
        static let menuBottom: CGFloat = 231
        static let menuTrailing: CGFloat = 199
        static var menuHeight: CGFloat { headerHeight + rowHeight * 4 }
        static var menuTop: CGFloat { menuBottom - menuHeight }
        static func rowCenterY(_ i: Int) -> CGFloat { menuTop + headerHeight + rowHeight * (CGFloat(i) + 0.5) }
    }

    private static let hours = [6, 12, 24, 48]

    /// 0 outside `a ..< b`, rising to 1 halfway and back to 0: one press, drawn from the clock.
    private static func bump(_ s: Double, _ a: Double, _ b: Double) -> Double {
        guard s > a, s < b, b > a else { return 0 }
        return sin(Double.pi * (s - a) / (b - a))
    }

    var body: some View {
        let reset = PlusMotion.reset
        // 0.85 the menu opens, 1.25-1.8 the tap travels to 48, 2.05 the tick moves,
        // 2.25 the menu closes, 2.35 the ring reads 48, held until the reset.
        let open = s >= 0.85 && s < 2.25
        let ticked = (s >= 2.05 && s < reset) ? 48 : 24
        let shown = (s >= 2.35 && s < reset) ? 48 : 24
        let fingerOpacity = plusRamp(s, 0.4, 0.6) * (1 - plusRamp(s, 2.3, 2.6))
        let move = CGFloat(plusRamp(s, 1.25, 1.8))
        let press = Self.bump(s, 0.68, 0.9) + Self.bump(s, 1.92, 2.14)
        let target = CGPoint(x: Geo.menuTrailing - 46, y: Geo.rowCenterY(3))
        let finger = CGPoint(x: Geo.ring.x + (target.x - Geo.ring.x) * move,
                             y: Geo.ring.y + (target.y - Geo.ring.y) * move)
        let menuLeft = Geo.menuTrailing - Geo.menuWidth
        let anchor = UnitPoint(x: (Geo.ring.x - menuLeft) / Geo.menuWidth, y: 1)
        let screenShape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        ZStack(alignment: .topLeading) {
            Color.black
            photo
                .frame(width: Geo.card.width, height: Geo.card.height)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .position(x: Geo.card.midX, y: Geo.card.midY)
            closeButton
                .position(x: Geo.card.minX + 24, y: Geo.card.minY + 24)
            captionPill
                .position(x: Geo.pill.midX, y: Geo.pill.midY)
            ring(hours: shown, pop: Self.bump(s, 2.35, 2.75))
                .position(Geo.ring)
            toolRow
                .position(x: Geo.screen.width / 2, y: Geo.toolRowY)
            menu(ticked: ticked, lit: s >= 1.95 && s < 2.25)
                .scaleEffect(open ? 1 : 0.2, anchor: anchor)
                .opacity(open ? 1 : 0)
                .animation(open ? PlusMotion.pop : PlusMotion.settle, value: open)
                .position(x: menuLeft + Geo.menuWidth / 2, y: Geo.menuTop + Geo.menuHeight / 2)
            tapMark(pressed: press)
                .opacity(fingerOpacity)
                .position(finger)
        }
        .frame(width: Geo.screen.width, height: Geo.screen.height)
        .clipShape(screenShape)
        .overlay(screenShape.stroke(Color.white.opacity(0.10), lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 22, x: 0, y: 8)
        // The editor is always black, so its glass, menu and words are the dark ones in both modes.
        .environment(\.colorScheme, .dark)
    }

    /// The story's picture: a soft evening sky over two hills. No people.
    private var photo: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x6FA8DC), Color(hex: 0xB9C9E6),
                                    Color(hex: 0xF5C9A6), Color(hex: 0xF29E7C)],
                           startPoint: .top, endPoint: .bottom)
            Circle()
                .fill(Color.white.opacity(0.35))
                .frame(width: 110, height: 110)
                .blur(radius: 18)
                .offset(y: 30)
            Circle()
                .fill(Color(hex: 0xFFF1D6))
                .frame(width: 54, height: 54)
                .blur(radius: 2)
                .offset(y: 32)
            Ellipse()
                .fill(Color(hex: 0x7C6A8E))
                .frame(width: 300, height: 120)
                .offset(x: -60, y: 118)
            Ellipse()
                .fill(Color(hex: 0x4E4A6E))
                .frame(width: 330, height: 130)
                .offset(x: 90, y: 140)
        }
    }

    /// The round X at the card's top-left.
    private var closeButton: some View {
        Image(systemName: "xmark")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .liquidGlass(Circle())
    }

    /// The caption pill: the add button, "Add a caption…", and room at the end for the ring.
    private var captionPill: some View {
        HStack(spacing: 2) {
            Image("ic_add_media")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 12, height: 12)
                .foregroundStyle(.white)
                .frame(width: 24, height: Geo.pill.height)
            Text("Add a caption…")
                .font(.system(size: 11))
                .foregroundStyle(Color.white.opacity(0.6))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 4)
        .frame(width: Geo.pill.width, height: Geo.pill.height)
        .liquidGlass(Capsule(), tint: Color.black.opacity(0.35))
    }

    /// The editor's own dashed ring (`StoryLifetimeRing`, its 20 pt), at this small editor's size.
    private func ring(hours: Int, pop: Double) -> some View {
        StoryLifetimeRing(hours: hours)
            .shadow(color: .black.opacity(0.35), radius: 1.5)
            .scaleEffect(17.0 / 20.0 * (1 + 0.3 * CGFloat(pop)))
            .frame(width: 17, height: 17)
    }

    /// Aa, stickers and the pen in their glass capsule, and the white NEXT pill.
    private var toolRow: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "textformat")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 20, height: 20)
                Image("ic_sticker")
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                    .frame(width: 20, height: 20)
                Image(systemName: "pencil.tip.crop.circle")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 20, height: 20)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 30)
            .liquidGlass(Capsule())
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                Text("NEXT")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .fixedSize()
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(.black)
            .padding(.horizontal, 12)
            .frame(height: 30)
            .liquidGlass(Capsule(), tint: .white)
        }
        .padding(.horizontal, 10)
        .frame(width: Geo.screen.width)
    }

    /// The ring's menu as it opens on the phone: dark glass, the heading, the four lengths, the tick.
    private func menu(ticked: Int, lit: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        return VStack(spacing: 0) {
            Text("Choose how long the story will be visible.")
                .font(.system(size: 9.5))
                .foregroundStyle(Color.white.opacity(0.55))
                .multilineTextAlignment(.leading)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .frame(height: Geo.headerHeight)
                .overlay(alignment: .bottom) { hairline }
            ForEach(Self.hours.indices, id: \.self) { i in
                let h = Self.hours[i]
                HStack(spacing: 6) {
                    Text("\(h) Hours")
                        .font(.system(size: 11.5))
                    Spacer(minLength: 6)
                    if h == ticked {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: Geo.rowHeight)
                .background(lit && h == 48 ? Color.white.opacity(0.14) : Color.clear)
                .overlay(alignment: .top) {
                    if i > 0 { hairline }
                }
            }
        }
        .frame(width: Geo.menuWidth, height: Geo.menuHeight, alignment: .top)
        .background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color(white: 0.11).opacity(0.72))
            }
        }
        .clipShape(shape)
        .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 16, x: 0, y: 6)
    }

    private var hairline: some View {
        Rectangle()
            .fill(Color.white.opacity(0.10))
            .frame(height: 0.5)
    }

    /// The finger: a soft white circle that shrinks a little and brightens while it presses.
    private func tapMark(pressed: Double) -> some View {
        Circle()
            .fill(Color.white.opacity(0.42 + 0.2 * pressed))
            .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
            .frame(width: 28, height: 28)
            .scaleEffect(1 - 0.18 * CGFloat(pressed))
            .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 2)
    }
}

/// The animated picture: soft shapes in the app's blues drifting on one closed path, so the loop
/// has no seam.
private struct MovingAvatarArt: View {
    let angle: Double
    /// Its size against the 100 pt circle it was drawn for (the profile poster is much larger).
    var k: CGFloat = 1

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x0A3D91), PlusBadgeStyle.color],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle()
                .fill(Color(hex: 0x06B6D4))
                .frame(width: 66 * k, height: 66 * k)
                .offset(x: CGFloat(cos(angle)) * 24 * k, y: CGFloat(sin(angle)) * 18 * k)
                .blur(radius: 14 * k)
            Circle()
                .fill(Color(hex: 0x6366F1))
                .frame(width: 58 * k, height: 58 * k)
                .offset(x: CGFloat(cos(angle * 2 + 2)) * 20 * k, y: CGFloat(sin(angle + 1)) * 22 * k)
                .blur(radius: 12 * k)
            Circle()
                .fill(.white.opacity(0.5))
                .frame(width: 26 * k, height: 26 * k)
                .offset(x: CGFloat(sin(angle)) * 20 * k, y: CGFloat(cos(angle * 2)) * 14 * k)
                .blur(radius: 8 * k)
        }
    }
}

/// Shared Wallpaper: the real flow, on the real screens (owner 2026-11-20: the two phones with a
/// blue and a dark background did not explain it). The chat with Hodan on the plain dark
/// background; a tap on the header opens its menu and "Change Wallpaper"; the wallpaper sheet rises
/// (its strip of wallpapers, the Bubble Color row, the bottom button); the finger picks a colourful
/// wallpaper, the bottom bar turns into "Set for Me" / "Set for Both" with the Plus star, and the
/// finger taps Set for Both. The sheet closes, the chat fades to the wallpaper and the notice pill
/// says "You set a new wallpaper for this chat". Then Hodan's phone slides in and the same
/// wallpaper and "Ayaan set a new wallpaper for this chat" arrive there. Hold, loop.
/// The story needs more room than one shared loop, so this scene plays over TWO of them (`round`
/// picks the half). Every step is read from the clock. Reduce Motion: the end, both phones changed.
private struct WallpaperScene: View {
    let s: Double
    let round: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The mini chat's measures, in points: the screen, the header's tap, the menu row, the sheet
    /// (its strip of tiles and its bottom bar), and where Hodan's smaller phone stands.
    private enum Geo {
        static let screen = CGSize(width: 200, height: 316)
        static let header = CGPoint(x: 100, y: 30)
        static let menuRow = CGPoint(x: 100, y: 70)
        static let menuWidth: CGFloat = 150
        static let menuRowHeight: CGFloat = 34
        static let sheetHeight: CGFloat = 200
        static var sheetTop: CGFloat { screen.height - sheetHeight }
        static let tileSize = CGSize(width: 36, height: 50)
        static let tileGap: CGFloat = 6
        static let tileLead: CGFloat = 12
        static let tileCount = 5
        /// The colourful wallpaper the finger picks.
        static let picked = 2
        /// The strip's centre line, in the sheet.
        static let tileRowY: CGFloat = 78
        /// The bottom bar's centre line, in the sheet.
        static let barY: CGFloat = 172
        static let barPad: CGFloat = 10
        static let barGap: CGFloat = 6
        static let barHeight: CGFloat = 30
        static var buttonWidth: CGFloat { (screen.width - barPad * 2 - barGap) / 2 }
        static func tileCenterX(_ i: Int) -> CGFloat {
            tileLead + tileSize.width / 2 + CGFloat(i) * (tileSize.width + tileGap)
        }
        static var stripWidth: CGFloat {
            CGFloat(tileCount) * tileSize.width + CGFloat(tileCount - 1) * tileGap
        }
        /// The picked tile and the Set for Both button, in the screen's points.
        static var pickedTile: CGPoint { CGPoint(x: tileCenterX(picked), y: sheetTop + tileRowY) }
        static var bothButton: CGPoint {
            CGPoint(x: barPad + buttonWidth + barGap + buttonWidth / 2, y: sheetTop + barY)
        }
        /// Your phone steps left and a little back; Hodan's comes in at the right, smaller and lower.
        static let mineShift: CGFloat = -54
        static let mineShrink: CGFloat = 0.06
        static let theirScale: CGFloat = 0.72
        static let theirShift: CGFloat = 88
        static let theirDrop: CGFloat = 34
        static let theirStart: CGFloat = 260
    }

    /// Two shared loops long.
    private static let length = PlusMotion.loop * 2
    /// Everything goes back here, while the scene is faded out.
    private static let reset = length - 0.5
    /// The Reduce Motion frame: both phones changed, both notes showing.
    private static let still = 8.0

    /// One stop of the finger: from the stop before, it glides here by `t` seconds.
    private struct Stop {
        let t: Double
        let p: CGPoint
    }

    /// Where the finger is at each moment: on the header, on "Change Wallpaper", on the colourful
    /// tile, on Set for Both. Between two stops it glides; on one point it rests.
    private static let path: [Stop] = [
        Stop(t: 0.0, p: Geo.header), Stop(t: 1.0, p: Geo.header),
        Stop(t: 1.4, p: Geo.menuRow), Stop(t: 2.2, p: Geo.menuRow),
        Stop(t: 2.8, p: Geo.pickedTile), Stop(t: 3.5, p: Geo.pickedTile),
        Stop(t: 4.0, p: Geo.bothButton),
    ]

    /// The Bubble Color row's swatches.
    private static let swatches: [UInt] = [0x0A84FF, 0x8E5CF6, 0xF2558F, 0xFF9F0A, 0x30C76A, 0x3AC7D0]

    /// Seconds into this scene's own loop.
    private var clock: Double {
        if reduceMotion { return Self.still }
        return Double(round % 2) * PlusMotion.loop + s
    }

    /// 0 outside `a ..< b`, rising to 1 halfway and back to 0: one press, drawn from the clock.
    private static func bump(_ s: Double, _ a: Double, _ b: Double) -> Double {
        guard s > a, s < b, b > a else { return 0 }
        return sin(Double.pi * (s - a) / (b - a))
    }

    /// The finger's point at `k`, along `path`.
    private static func finger(at k: Double) -> CGPoint {
        var p = path[0].p
        for i in 1..<path.count {
            let a = path[i - 1]
            let b = path[i]
            let x = CGFloat(plusRamp(k, a.t, b.t))
            if x <= 0 { break }
            p = CGPoint(x: a.p.x + (b.p.x - a.p.x) * x, y: a.p.y + (b.p.y - a.p.y) * x)
        }
        return p
    }

    var body: some View {
        let k = clock
        let reset = Self.reset
        let live = k < reset
        // 0.6 tap on the header, 0.75 the menu opens, 1.5 tap on Change Wallpaper, 1.75 the sheet
        // rises, 3.0 tap on the colourful tile, 4.1 tap on Set for Both, 4.3 the sheet closes,
        // 4.45 the chat fades to the wallpaper, 4.95 the note, 5.6 Hodan's phone slides in,
        // 6.4 the wallpaper arrives there, 6.9 its note. Held until the reset.
        let menuOpen = k >= 0.75 && k < 1.7
        let rowLit = k >= 1.55 && k < 1.7
        let sheetUp = k >= 1.75 && k < 4.3
        let picked = k >= 3.12 && live
        let bothLit = k >= 4.12 && k < 4.3
        let mineOn = k >= 4.45 && live
        let minePill = k >= 4.95 && live
        let theirsIn = k >= 5.6 && live
        let theirsOn = k >= 6.4 && live
        let theirsPill = k >= 6.9 && live
        let press: Double = Self.bump(k, 0.6, 0.85) + Self.bump(k, 1.5, 1.75)
            + Self.bump(k, 3.0, 3.25) + Self.bump(k, 4.08, 4.33)
        let fingerOpacity = plusRamp(k, 0.2, 0.4) * (1 - plusRamp(k, 4.5, 4.8))
        let fade = live ? 1 - plusRamp(k, reset - 0.3, reset) : plusRamp(k, reset + 0.1, Self.length)
        let slide: CGFloat = theirsIn ? 1 : 0
        let slideMotion: Animation? = theirsIn ? PlusMotion.settle : nil
        let theirX = Geo.theirShift + (1 - slide) * Geo.theirStart
        let mineTop = -Geo.screen.height * (1 - Geo.mineShrink) / 2 - 12
        let theirTop = Geo.theirDrop - Geo.screen.height * Geo.theirScale / 2 - 12
        ZStack {
            phone(seed: 1, name: "Hodan", mine: true, wall: mineOn, pill: minePill) {
                menu(lit: rowLit)
                    .scaleEffect(menuOpen ? 1 : 0.3, anchor: .top)
                    .opacity(menuOpen ? 1 : 0)
                    .animation(menuOpen ? PlusMotion.pop : PlusMotion.settle, value: menuOpen)
                    .position(Geo.menuRow)
                sheet(picked: picked, bothLit: bothLit)
                    .offset(y: sheetUp ? 0 : Geo.sheetHeight + 24)
                    .animation(PlusMotion.settle, value: sheetUp)
                    .position(x: Geo.screen.width / 2, y: Geo.sheetTop + Geo.sheetHeight / 2)
                tapMark(pressed: press)
                    .opacity(fingerOpacity)
                    .position(Self.finger(at: k))
            }
            .scaleEffect(1 - Geo.mineShrink * slide)
            .offset(x: Geo.mineShift * slide)
            .animation(slideMotion, value: theirsIn)

            phone(seed: 0, name: "Ayaan", mine: false, wall: theirsOn, pill: theirsPill) {
                EmptyView()
            }
            .scaleEffect(Geo.theirScale)
            .offset(x: theirX, y: Geo.theirDrop)
            .opacity(Double(slide))
            .animation(slideMotion, value: theirsIn)

            caption("You")
                .offset(x: Geo.mineShift, y: mineTop)
                .opacity(Double(slide))
                .animation(slideMotion, value: theirsIn)
            caption("Hodan")
                .offset(x: theirX, y: theirTop)
                .opacity(Double(slide))
                .animation(slideMotion, value: theirsIn)
        }
        .opacity(fade)
    }

    /// Whose phone it is, over it once both show. In the stage's own colours, not the dark phone's,
    /// so it reads in light mode too.
    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.secondary)
            .fixedSize()
    }

    /// One phone's chat: the plain dark background, the wallpaper fading in over it, the header,
    /// two bubbles, the notice pill and the composer, with `overlay` (the menu, the sheet, the
    /// finger) on top. `mine` is your phone; on Hodan's the bubbles swap sides.
    /// The wallpaper is the app's own (`GradientWallpaperView`, a built-in one), and the bubbles and
    /// the notice are the chat's real rows (`PlusMessageRow`), drawn at a phone's width and scaled.
    private func phone<Overlay: View>(seed: Int, name: String, mine: Bool, wall: Bool, pill: Bool,
                                      @ViewBuilder overlay: () -> Overlay) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let top = overlay()
        return ZStack(alignment: .topLeading) {
            Theme.bg(true)
            if let g = Self.picked {
                GradientWallpaperView(g: g, dark: true)
                    .opacity(wall ? 1 : 0)
                    .animation(wall ? PlusMotion.blend : nil, value: wall)
            }
            VStack(spacing: 6) {
                MiniChatHeader(seed: seed, name: name)
                PlusPhone(width: Geo.screen.width, height: 170) {
                    Self.chatRows(mine: mine, wall: wall, pill: pill)
                }
                Spacer(minLength: 0)
                composer
            }
            .frame(width: Geo.screen.width, height: Geo.screen.height)
            top
        }
        .frame(width: Geo.screen.width, height: Geo.screen.height)
        .clipShape(shape)
        .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 1))
        // The chat is drawn dark in both modes, like the story editor's preview.
        .environment(\.colorScheme, .dark)
        .shadow(color: .black.opacity(0.25), radius: 18, x: 0, y: 8)
    }

    /// The built-in wallpapers in the strip, in the picker's order (`ChatWallpapers.all`); the finger
    /// picks the one at `Geo.picked`.
    private static func strip(_ i: Int) -> WallpaperGradient? {
        let all = ChatWallpapers.all
        guard !all.isEmpty else { return nil }
        return all[(i - 1) % all.count]
    }

    /// The wallpaper the finger picks.
    static var picked: WallpaperGradient? { strip(Geo.picked) }

    /// The chat's real rows on one phone: the two messages, then the notice pill. On your phone you
    /// are "You"; on Hodan's the same notice names you ("Ayaan").
    @ViewBuilder static func chatRows(mine: Bool, wall: Bool, pill: Bool) -> some View {
        let you = PlusPreviewPeople.me
        let hodan = PlusPreviewPeople.hodan.uid
        let me = mine ? you : hodan
        let other = mine ? hodan : you
        let names = [you: "Ayaan", hodan: "Hodan"]
        let color = wall ? picked?.autoColor : nil
        VStack(spacing: 2) {
            PlusMessageRow(message: PlusPreviewChats.message("wp-1", from: other, "How are you?", minutesAgo: 3),
                           dark: true, me: me, chatColor: color, onWallpaper: wall, names: names)
            PlusMessageRow(message: PlusPreviewChats.message("wp-2", from: me, "Good, you?", minutesAgo: 2),
                           dark: true, me: me, chatColor: color, onWallpaper: wall, names: names)
            PlusMessageRow(message: PlusPreviewChats.wallpaperNotice(setBy: you),
                           dark: true, me: me, onWallpaper: wall, names: names)
                .scaleEffect(pill ? 1 : 0.6)
                .opacity(pill ? 1 : 0)
                .animation(pill ? PlusMotion.pop : nil, value: pill)
                .padding(.top, 10)
            Spacer(minLength: 0)
        }
        .padding(.top, 8)
    }

    /// The composer at the chat's foot: the attach button and the message field, in glass.
    private var composer: some View {
        HStack(spacing: 6) {
            Image(systemName: "plus")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 28, height: 28)
                .liquidGlass(Circle())
            Text("Message")
                .font(.system(size: 12))
                .foregroundStyle(Color.white.opacity(0.5))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .liquidGlass(Capsule())
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 12)
    }

    /// The header's menu, opened under it, at its "Change Wallpaper" row.
    private func menu(lit: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        return HStack(spacing: 8) {
            Image("ic_wallpaper")
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 13, height: 13)
            Text("Change Wallpaper")
                .font(.system(size: 11.5))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(width: Geo.menuWidth, height: Geo.menuRowHeight)
        .background(lit ? Color.white.opacity(0.14) : Color.clear)
        .background {
            ZStack {
                shape.fill(.ultraThinMaterial)
                shape.fill(Color(white: 0.11).opacity(0.72))
            }
        }
        .clipShape(shape)
        .overlay(shape.stroke(Color.white.opacity(0.10), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.35), radius: 14, x: 0, y: 6)
    }

    /// The wallpaper sheet, small: the grabber, the X and "Chat Wallpaper", the strip of wallpapers
    /// (None ringed until the pick), the Bubble Color row, and the bottom bar, which turns from
    /// "Choose Wallpaper from Photos" into "Set for Me" / "Set for Both" once a wallpaper is picked.
    private func sheet(picked: Bool, bothLit: Bool) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 0,
                                           bottomTrailingRadius: 0, topTrailingRadius: 22,
                                           style: .continuous)
        let w = Geo.screen.width
        return ZStack(alignment: .topLeading) {
            shape.fill(Color(white: 0.11))
            Capsule()
                .fill(Color.white.opacity(0.25))
                .frame(width: 30, height: 4)
                .position(x: w / 2, y: 7)
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 26, height: 26)
                .liquidGlass(Circle())
                .position(x: 25, y: 31)
            Text("Chat Wallpaper")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .fixedSize()
                .position(x: w / 2, y: 31)
            HStack(spacing: Geo.tileGap) {
                ForEach(0..<Geo.tileCount, id: \.self) { i in
                    tile(i, selected: picked ? i == Geo.picked : i == 0)
                }
            }
            .fixedSize()
            .position(x: Geo.tileLead + Geo.stripWidth / 2, y: Geo.tileRowY)
            Text("Bubble Color")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.white)
                .fixedSize()
                .position(x: 42, y: 118)
            HStack(spacing: 8) {
                ForEach(Self.swatches.indices, id: \.self) { i in
                    Circle()
                        .fill(Color(hex: Self.swatches[i]))
                        .frame(width: 16, height: 16)
                }
            }
            .fixedSize()
            .position(x: w / 2, y: 138)
            ZStack {
                photosButton
                    .opacity(picked ? 0 : 1)
                bothButtons(lit: bothLit)
                    .opacity(picked ? 1 : 0)
            }
            .animation(picked ? PlusMotion.blend : nil, value: picked)
            .position(x: w / 2, y: Geo.barY)
        }
        .frame(width: w, height: Geo.sheetHeight)
        .clipShape(shape)
        .shadow(color: .black.opacity(0.4), radius: 16, x: 0, y: -2)
    }

    /// One wallpaper tile; the picked one wears the ring and the tick at once, as in the sheet.
    private func tile(_ i: Int, selected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return Self.tileFill(i)
            .frame(width: Geo.tileSize.width, height: Geo.tileSize.height)
            .clipShape(shape)
            .overlay {
                if selected { shape.stroke(Color.white, lineWidth: 2) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 10))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white)
                        .padding(3)
                }
            }
    }

    /// What a tile shows: None first, then the app's own wallpapers, the picked one at `Geo.picked`.
    @ViewBuilder private static func tileFill(_ i: Int) -> some View {
        if i > 0, let g = strip(i) {
            GradientWallpaperView(g: g, dark: true)
        } else {
            ZStack {
                Theme.bg(true)
                VStack(spacing: 2) {
                    Image(systemName: "slash.circle")
                        .font(.system(size: 10))
                    Text("None")
                        .font(.system(size: 7, weight: .medium))
                }
                .foregroundStyle(Color.white.opacity(0.55))
            }
        }
    }

    /// The bottom bar before a pick.
    private var photosButton: some View {
        HStack(spacing: 5) {
            Image(systemName: "photo.on.rectangle.angled")
            Text("Choose Wallpaper from Photos")
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: Geo.screen.width - Geo.barPad * 2, height: Geo.barHeight)
        .liquidGlass(Capsule())
    }

    /// The bottom bar after a pick: "Set for Me", and "Set for Both" in the Plus blue with the white
    /// Plus star after the words (the locked look a non-member sees).
    private func bothButtons(lit: Bool) -> some View {
        HStack(spacing: Geo.barGap) {
            Text("Set for Me")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: Geo.buttonWidth, height: Geo.barHeight)
                .liquidGlass(Capsule())
            HStack(spacing: 4) {
                Text("Set for Both")
                    .font(.system(size: 10.5, weight: .semibold))
                    .lineLimit(1)
                PlusPreviewArt.whiteStar(10)
            }
            .foregroundStyle(.white)
            .frame(width: Geo.buttonWidth, height: Geo.barHeight)
            .liquidGlass(Capsule(), tint: Color(hex: 0x3DA1FD))
            .brightness(lit ? 0.12 : 0)
        }
    }

    /// The finger: a soft white circle that shrinks a little and brightens while it presses.
    private func tapMark(pressed: Double) -> some View {
        Circle()
            .fill(Color.white.opacity(0.42 + 0.2 * pressed))
            .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 1.5))
            .frame(width: 28, height: 28)
            .scaleEffect(1 - 0.18 * CGFloat(pressed))
            .shadow(color: .black.opacity(0.25), radius: 4, x: 0, y: 2)
    }
}


/// Plus Badge: the chat list's real rows (`ChatRow`); the star lands beside a name (the same row,
/// its person now with Plus) and a light passes over the row.
private struct BadgeScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    private static let before = PlusPreviewChats.chat(PlusPreviewPeople.ayaanFree,
                                                      last: "Plus looks good on you", minutesAgo: 1)
    private static let after = PlusPreviewChats.chat(PlusPreviewPeople.ayaan,
                                                     last: "Plus looks good on you", minutesAgo: 1)
    private static let others: [Conversation] = [
        PlusPreviewChats.chat(PlusPreviewPeople.hodan, last: "See you tomorrow", minutesAgo: 40, mine: true),
        PlusPreviewChats.chat(PlusPreviewPeople.liban, last: "Sounds good", minutesAgo: 190),
        PlusPreviewChats.chat(PlusPreviewPeople.sagal, last: "Can you send the photos?", minutesAgo: 1600),
    ]

    var body: some View {
        let dark = scheme == .dark
        let me = PlusPreviewPeople.me
        let on = plusRamp(s, 0.7, 0.95) * (1 - plusRamp(s, PlusMotion.reset, PlusMotion.reset + 0.2))
        let sweep = plusRamp(s, 0.95, 1.9)
        PlusScreenSlice {
            PlusPhone {
                PlusChatList {
                    VStack(spacing: 0) {
                        ZStack {
                            ChatRow(conv: Self.before, me: me, dark: dark).opacity(1 - on)
                            ChatRow(conv: Self.after, me: me, dark: dark).opacity(on)
                        }
                        .overlay { shine(sweep) }
                        .clipped()
                        ForEach(Self.others, id: \.id) { c in
                            ChatRow(conv: c, me: me, dark: dark)
                        }
                    }
                }
            }
        }
    }

    /// One soft band of light crossing the row, once, as the star lands.
    private func shine(_ p: Double) -> some View {
        GeometryReader { geo in
            LinearGradient(colors: [.white.opacity(0), .white.opacity(scheme == .dark ? 0.10 : 0.45), .white.opacity(0)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 120)
                .rotationEffect(.degrees(16))
                .offset(x: -120 + CGFloat(p) * (geo.size.width + 240))
                .opacity(p > 0 && p < 1 ? 1 : 0)
        }
        .allowsHitTesting(false)
    }
}

/// App Icons: the App Icon picker's own tiles (`AppIconTile`, in `AppIconPage`'s grid); the ring
/// moves from Fariin's icon to each Plus icon in turn.
private struct AppIconsScene: View {
    let s: Double

    private static let tiles: [(name: String?, label: String, starred: Bool)] =
        AppIconPage.freeIcons.map { (name: $0.name, label: $0.label, starred: false) }
        + PlusAppIcons.offered.map { (name: Optional($0.name), label: $0.label, starred: true) }
    private static let columns = Array(repeating: GridItem(.flexible(), spacing: 18), count: 4)

    var body: some View {
        let plus = PlusAppIcons.offered
        // 0 is Fariin's own icon, then every Plus icon the picker offers, all before the reset.
        let count = plus.count + 1
        let beat = plusStep(s, step: PlusMotion.reset / Double(max(count, 1)), count: count)
        let current: String? = beat == 0 || beat > plus.count ? nil : plus[beat - 1].name
        PlusScreenSlice(top: 10, fill: Color(uiColor: .systemGroupedBackground)) {
            PlusPhone(height: 350, shift: 100) {
                VStack(alignment: .leading, spacing: 12) {
                    LazyVGrid(columns: Self.columns, spacing: 18) {
                        ForEach(Self.tiles.indices, id: \.self) { i in
                            let t = Self.tiles[i]
                            AppIconTile(name: t.name, label: t.label, starred: t.starred,
                                        selected: current == t.name)
                        }
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity)
                    .background(Color(uiColor: .secondarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                    Text("Icons with a star come with Fariin Plus.")
                        .font(.footnote).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .background(Color(uiColor: .systemGroupedBackground))
                .animation(PlusMotion.settle, value: beat)
            }
        }
    }
}

/// More Pinned Chats: the chat list's real rows; a chat lifts out of the list, rises to the pinned
/// ones at the top, and its pin appears (the row's own pin).
private struct PinsScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    private static let family = PlusPreviewChats.group(PlusPreviewPeople.family, sender: PlusPreviewPeople.mum,
                                                       last: "Dinner at 7", minutesAgo: 2, pinned: true)
    private static let hodan = PlusPreviewChats.chat(PlusPreviewPeople.hodan, last: "On my way",
                                                     minutesAgo: 30, pinned: true)
    private static let liban = PlusPreviewChats.chat(PlusPreviewPeople.liban, last: "Sounds good", minutesAgo: 70)
    private static let sagal = PlusPreviewChats.chat(PlusPreviewPeople.sagal, last: "Can you send the photos?",
                                                     minutesAgo: 1500)
    private static let sagalPinned = PlusPreviewChats.chat(PlusPreviewPeople.sagal, last: "Can you send the photos?",
                                                           minutesAgo: 1500, pinned: true)

    var body: some View {
        let dark = scheme == .dark
        let me = PlusPreviewPeople.me
        let lifted = s >= 0.9 && s < PlusMotion.reset
        let moved = s >= 1.5 && s < PlusMotion.reset
        let pinned = s >= 2.1 && s < PlusMotion.reset
        let order = moved ? [3, 0, 1, 2] : [0, 1, 2, 3]
        PlusScreenSlice {
            PlusPhone {
                PlusChatList {
                    VStack(spacing: 0) {
                        ForEach(order, id: \.self) { i in
                            row(i, lifted: lifted, pinned: pinned, me: me, dark: dark)
                        }
                    }
                    .animation(PlusMotion.settle, value: moved)
                    .animation(PlusMotion.settle, value: lifted)
                }
            }
        }
    }

    private func row(_ i: Int, lifted: Bool, pinned: Bool, me: String, dark: Bool) -> some View {
        let isNew = i == 3
        let conv: Conversation = {
            switch i {
            case 0: return Self.family
            case 1: return Self.hodan
            case 2: return Self.liban
            default: return pinned ? Self.sagalPinned : Self.sagal
            }
        }()
        let raised = isNew && lifted && !pinned
        return ChatRow(conv: conv, me: me, dark: dark)
            .background(Theme.bg(dark))
            .scaleEffect(raised ? 1.03 : 1)
            .shadow(color: .black.opacity(raised ? 0.16 : 0), radius: 14, x: 0, y: 6)
            .zIndex(isNew ? 1 : 0)
    }
}

/// Profile Visitors: Settings with its own visitors button (`SettingsVisitorsButtonLabel`) at the
/// top left; a new visitor's face joins it with the count, and the visitors page (`PlusVisitorRow`,
/// under "New") pushes in.
private struct VisitorsScene: View {
    let s: Double
    private static let page = "visitors"

    var body: some View {
        // 0.6 the new visitor reaches the button, 1.7 the page pushes in; both back at the reset.
        let arrived = s >= 0.6 && s < PlusMotion.reset
        let pushed = s >= 1.7 && s < PlusMotion.reset
        PlusScreenSlice(fill: Color(uiColor: .systemGroupedBackground)) {
            PlusPhone {
                NavigationStack(path: .constant(pushed ? [Self.page] : [String]())) {
                    settings(arrived: arrived)
                        .navigationDestination(for: String.self) { _ in visitors }
                }
            }
        }
    }

    private func settings(arrived: Bool) -> some View {
        let p = PlusPreviewPeople.self
        let faces = (arrived ? [p.nimco] : []) + [p.hodan, p.abdi]
        return List {
            Section {
                NavigationLink(value: "row") { SettingsRowLabel("Account", "ic_account") }
                NavigationLink(value: "row") { SettingsRowLabel("Notifications", "ic_notifications") }
                NavigationLink(value: "row") { SettingsRowLabel("Appearance", "ic_appearance") }
                NavigationLink(value: "row") { SettingsRowLabel("Chats", "ic_settings_chats") }
                NavigationLink(value: "row") { SettingsRowLabel("Privacy & Security", "ic_privacy") }
            }
        }
        .listStyle(.insetGrouped)
        .listSectionSpacing(20)
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {} label: {
                    SettingsVisitorsButtonLabel(
                        faces: faces.map { PlusVisitors.Face(id: $0.uid, name: $0.name, photoUrl: $0.photo) },
                        newCount: arrived ? 1 : 0)
                }
                .tint(.primary)
                .animation(PlusMotion.pop, value: arrived)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {} label: { Image(systemName: "magnifyingglass") }
                    .tint(.primary)
            }
        }
    }

    private var visitors: some View {
        let p = PlusPreviewPeople.self
        let now = Date().timeIntervalSince1970 * 1000
        let hour = 3_600_000.0
        return List {
            Section("New") {
                PlusVisitorRow(uid: p.nimco.uid, name: p.nimco.name, photoUrl: p.nimco.photo, at: now - 120_000)
            }
            Section("Earlier") {
                PlusVisitorRow(uid: p.hodan.uid, name: p.hodan.name, photoUrl: p.hodan.photo, at: now - hour)
                PlusVisitorRow(uid: p.abdi.uid, name: p.abdi.name, photoUrl: p.abdi.photo, at: now - 26 * hour)
                PlusVisitorRow(uid: p.maryan.uid, name: p.maryan.name, photoUrl: p.maryan.photo, at: now - 72 * hour)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Profile Visitors")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// The picture behind the Animated Profile Picture preview: a still of the moving art (the poster's
/// picture until the motion draws over it) and the page colour read from it, as a profile reads
/// its colour from the photo.
@MainActor
private enum PlusProfileArt {
    static let url = "https://fariin.local/plusprev-poster.png"
    /// The art's size on the poster: a phone's width, the poster's 4:5.
    static let k: CGFloat = 3.9
    static let still: UIImage? = {
        let r = ImageRenderer(content: MovingAvatarArt(angle: 0, k: k)
            .frame(width: PlusScreen.width, height: PlusScreen.width * PosterGeometry.aspect)
            .clipped())
        r.scale = 1
        return r.uiImage
    }()
    static let palette: ProfilePalette? = still.flatMap { ProfilePalette.now($0, url: url) }
}

/// Animated Profile Picture: the profile page's own header (`ProfilePosterHeader` with the shared
/// `ProfilePosterCaption` and the round `PosterActionIcon`s, on the page colour read from the
/// picture), its picture moving like a short looping video.
private struct AnimatedAvatarScene: View {
    let s: Double
    private static let space = "plusprevProfile"

    var body: some View {
        let a = s / PlusMotion.loop * 2 * Double.pi
        let palette = PlusProfileArt.palette
        let page = palette.map { Color(uiColor: $0.page) } ?? Color(uiColor: .systemGroupedBackground)
        let ayaan = PlusPreviewPeople.ayaan
        PlusScreenSlice(top: 16, fill: page) {
            PlusPhone(height: 344, shift: 200) {
                VStack(spacing: 0) {
                    ProfilePosterHeader(
                        name: ayaan.name, photoUrl: nil, scrollSpace: Self.space,
                        bleedUnderBars: false,
                        fadeInto: page,
                        localImage: PlusProfileArt.still,
                        motionArt: AnyView(MovingAvatarArt(angle: a, k: PlusProfileArt.k)),
                        caption: { _ in
                            ProfilePosterCaption(name: ayaan.name, handle: "ayaan", about: "Coffee, books and long walks",
                                                 links: [ProfileLink(title: "My website", url: "https://fariin.com")],
                                                 linkTint: palette.map { Color(uiColor: $0.card) }) {
                                PlusBadge(uid: ayaan.uid, size: 20)
                            }
                        },
                        actions: { actions })
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .coordinateSpace(name: Self.space)
                .background {
                    ProfileAdaptiveBackdrop(palette: palette, fallback: Color(uiColor: .systemGroupedBackground))
                }
                .environment(\.profilePalette, palette)
            }
        }
        // A coloured profile is always drawn dark (owner 2026-08-08), as the page itself is.
        .environment(\.colorScheme, .dark)
    }

    /// The round actions someone else's profile shows from a chat, in the page's order.
    private var actions: some View {
        HStack(spacing: 0) {
            if AppFeatures.glow {
                PosterActionIcon(icon: GlowStyle.icon, label: "Glow")
                PosterActionIcon(icon: "video.fill", label: "Call")
            } else {
                PosterActionIcon(icon: "phone.fill", label: "Voice")
                PosterActionIcon(icon: "video.fill", label: "Video")
            }
            PosterActionIcon(icon: "ic_bell_off", label: "Mute")
            PosterActionIcon(icon: "magnifyingglass", label: "Search")
            PosterActionIcon(icon: "ellipsis", label: "More")
        }
    }
}

/// Story Rewatches: the story viewers panel itself (`StoryViewersPanelView`); the rewatch chip
/// appears beside a viewer and counts up when they come back again.
private struct RewatchScene: View {
    let s: Double

    private static let viewers: [StoryViewerInfo] = {
        let p = PlusPreviewPeople.self
        let now = Date()
        func viewer(_ x: PlusPreviewPeople.Person, _ minutes: Double, _ reaction: String? = nil) -> StoryViewerInfo {
            StoryViewerInfo(id: x.uid, name: x.name, photoUrl: x.photo,
                            viewedAt: now.addingTimeInterval(-minutes * 60), reaction: reaction)
        }
        return [viewer(p.hodan, 2), viewer(p.abdi, 8, "❤️"), viewer(p.sagal, 15), viewer(p.liban, 60),
                viewer(p.yusuf, 110), viewer(p.nimco, 180)]
    }()

    var body: some View {
        let count = (s < 1.0 || s >= PlusMotion.reset) ? 0 : (s < 2.6 ? 1 : 2)
        PlusScreenSlice(fill: Color(white: 0.10)) {
            PlusPhone {
                PlusViewersPanel(viewers: Self.viewers, rewatch: Self.counts(count))
            }
        }
        .environment(\.colorScheme, .dark)
    }

    /// Sagal came back three times; Hodan comes back `hodan` times during the loop.
    private static func counts(_ hodan: Int) -> [String: Int] {
        var out = [PlusPreviewPeople.sagal.uid: 3]
        if hodan > 0 { out[PlusPreviewPeople.hodan.uid] = hodan }
        return out
    }
}

/// Bubble Styles (Plus feature `pictureBubbles`): a chat's real rows on one of the app's wallpapers;
/// your bubble wears a picture style from one pack after another while the Bubble Style page's own
/// pack chips (`BubbleStyleChip`) follow.
private struct PictureBubblesScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme
    private static let packs: [PictureStyle.Pack] = [.anime, .genZ, .cute, .sport]

    /// The first style of each pack shown, in the picker's order.
    private static let styles: [PictureStyle] = packs.compactMap { pack in
        PictureStyles.all.first { $0.group == pack }
    }

    var body: some View {
        let dark = scheme == .dark
        let styles = Self.styles
        let beat = plusStep(s, step: 1.3, count: styles.count)
        let hodan = PlusPreviewPeople.hodan
        let locked = PlusStore.shared.state("pictureBubbles") == .locked
        PlusScreenSlice {
            PlusPhone {
                ZStack(alignment: .top) {
                    PlusChatWallpaper(dark: dark, index: 1)
                    VStack(spacing: 0) {
                        PlusChatTopBar(person: hodan)
                        PlusMessageRow(message: PlusPreviewChats.message("pb-hello", from: hodan.uid,
                                                                         "Your bubbles look new", minutesAgo: 2),
                                       dark: dark, onWallpaper: true)
                            .padding(.top, 8)
                        // Every style drawn from the clock; only the picked one shows at rest.
                        ZStack(alignment: .top) {
                            ForEach(styles.indices, id: \.self) { i in
                                let o = plusStepOpacity(s, index: i, count: styles.count, step: 1.3)
                                if o > 0.001 {
                                    PlusMessageRow(message: Self.styled(styles[i]), dark: dark, onWallpaper: true)
                                        .opacity(o)
                                }
                            }
                        }
                        .frame(minHeight: 70, alignment: .top)
                        HStack(spacing: 8) {
                            ForEach(Self.packs.indices, id: \.self) { i in
                                BubbleStyleChip(title: Self.packs[i].rawValue, on: i == beat, plusLocked: locked)
                            }
                        }
                        .padding(.top, 14)
                        .animation(PlusMotion.settle, value: beat)
                    }
                }
            }
        }
    }

    /// My message in picture style `p`.
    private static func styled(_ p: PictureStyle) -> Message {
        var m = PlusPreviewChats.message("pb-\(p.id)", from: PlusPreviewPeople.me, "Picture bubbles!", minutesAgo: 1)
        m.bubbleStyle = p.id
        return m
    }
}

/// Send Effects: the chat's real rows; the effect is picked, the message goes up, and the real effect
/// (`SendEffects.play(_:in:)`) plays over the chat. Each loop shows the next of the four effects.
private struct SendEffectsScene: View {
    let s: Double
    let round: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let effects = SendEffect.screenFour
        let fx = effects[round % effects.count]
        let choosing = s >= 0.2 && s < 1.0
        let sent = s >= 1.0 && s < PlusMotion.reset
        let maryan = PlusPreviewPeople.maryan
        PlusScreenSlice {
            PlusPhone {
                ZStack(alignment: .top) {
                    Theme.bg(dark)
                    VStack(spacing: 0) {
                        PlusChatTopBar(person: maryan)
                        PlusMessageRow(message: PlusPreviewChats.message("fx-birthday", from: maryan.uid,
                                                                         "It's my birthday today", minutesAgo: 3),
                                       dark: dark)
                            .padding(.top, 8)
                        if sent {
                            PlusMessageRow(message: PlusPreviewChats.message("fx-wish", from: PlusPreviewPeople.me,
                                                                             "Happy birthday!", minutesAgo: 0),
                                           dark: dark)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        composer(text: sent ? nil : "Happy birthday!", effect: fx, choosing: choosing)
                            .padding(.top, 70)
                    }
                    .animation(PlusMotion.settle, value: sent)
                    .animation(PlusMotion.pop, value: choosing)
                    PlusEffectHost(effect: fx, fire: sent ? round : -1)
                }
            }
        }
    }

    /// The composer at a phone's size: the field, the send button, and while sending is held, the
    /// effect picked above it.
    private func composer(text: String?, effect: SendEffect, choosing: Bool) -> some View {
        HStack(spacing: 10) {
            Text(text ?? "Message")
                .font(.body)
                .foregroundStyle(text == nil ? Color.secondary : Color.primary)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .liquidGlass(Capsule())
            Image(systemName: "arrow.up")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(Color.onFariinAction)
                .frame(width: 44, height: 44)
                .background(Color.fariinAction, in: Circle())
                .scaleEffect(choosing ? 1.12 : 1)
        }
        .padding(.horizontal, 12)
        .overlay(alignment: .topTrailing) {
            if choosing {
                Label(effect.title, systemImage: effect.symbol)
                    .font(.system(size: 16, weight: .semibold))
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .liquidGlass(Capsule())
                    .offset(x: -12, y: -56)
                    .transition(.scale(scale: 0.8, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
    }
}

/// Own Chat Key: the Choose Your Own Key page itself (`ChooseChatKeyPage`, preview), the key typed
/// one digit at a time and its rules turning green as they are met.
private struct ChatKeyScene: View {
    let s: Double
    private static let own = Array("246810")

    var body: some View {
        PlusScreenSlice(fill: Color(uiColor: .systemGroupedBackground)) {
            PlusPhone {
                NavigationStack {
                    ChooseChatKeyPage(previewKey: Self.typed(s))
                }
            }
        }
    }

    /// Nothing until 0.6 s, then one digit every 0.3 s; cleared at the reset.
    private static func typed(_ s: Double) -> String {
        guard s >= 0.6, s < PlusMotion.reset else { return "" }
        let n = min(own.count, Int((s - 0.6) / 0.3) + 1)
        return String(own.prefix(n))
    }
}

/// Gift Plus: the gift page itself (`PlusGiftView`, preview): the longest length is picked, Send Gift
/// is pressed and the Gift Sent page shows.
private struct GiftScene: View {
    let s: Double

    var body: some View {
        let offered = PlusStore.shared.giftMonths
        let months = offered.isEmpty ? [1, 3, 12] : offered
        let first = months.count >= 3 ? months[1] : months[0]
        let longest = months.last ?? first
        let pick = (s >= 1.1 && s < PlusMotion.reset) ? longest : first
        let sent = s >= 2.5 && s < PlusMotion.reset
        let press = plusBump(s, 2.05, 2.4)
        let finger = plusRamp(s, 1.5, 1.75) * (1 - plusRamp(s, 2.4, 2.6))
        let sagal = PlusPreviewPeople.sagal
        PlusScreenSlice(fill: Color(uiColor: .systemGroupedBackground)) {
            PlusPhone {
                VStack(spacing: 0) {
                    PlusGiftView(uid: sagal.uid, name: sagal.name, photoUrl: sagal.photo,
                                 preview: PlusGiftPreview(months: months, pick: pick, sent: sent))
                        .frame(height: 320)
                        // The finger on Send Gift (the page's 50 pt button, 16 pt off its foot).
                        .overlay(alignment: .bottom) {
                            PlusTapMark(pressed: press)
                                .opacity(finger)
                                .padding(.bottom, 21)
                        }
                    Spacer(minLength: 0)
                }
                .background(Color(uiColor: .systemGroupedBackground))
            }
        }
    }
}

/// Chat Folders: the chat list with the real folder bar (`ChatFolderBar`) and rows; the pick moves
/// along and the chats below change to that folder's.
private struct FoldersScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    private static let folders: [ChatFolder] = [
        ChatFolder(id: "all", name: "All Chats", kind: .all),
        ChatFolder(id: "plusprev-family", name: "Family", kind: .custom),
        ChatFolder(id: "plusprev-work", name: "Work", kind: .custom),
        ChatFolder(id: "plusprev-friends", name: "Friends", kind: .custom),
    ]

    private static let rows: [[Conversation]] = {
        let p = PlusPreviewPeople.self
        let hodan = PlusPreviewChats.chat(p.hodan, last: "On my way", minutesAgo: 1)
        let team = PlusPreviewChats.group(p.team, sender: p.liban, last: "Notes are up", minutesAgo: 20)
        let mum = PlusPreviewChats.chat(p.mum, last: "Call me later", minutesAgo: 95, unread: 2)
        return [
            [hodan, team, mum],
            [mum, PlusPreviewChats.group(p.family, sender: p.abdi, last: "Photos from today", minutesAgo: 600, unread: 1),
             PlusPreviewChats.chat(p.sagal, last: "Happy Friday", minutesAgo: 2900)],
            [team, PlusPreviewChats.group(p.design, sender: p.maryan, last: "New screens attached", minutesAgo: 300),
             PlusPreviewChats.chat(p.abdi, last: "Meeting at 2?", minutesAgo: 1700, mine: true)],
            [hodan, PlusPreviewChats.chat(p.yusuf, last: "Game tonight?", minutesAgo: 400),
             PlusPreviewChats.chat(p.nimco, last: "Ha, yes", minutesAgo: 3000, mine: true)],
        ]
    }()

    private static var actions: ChatFolderBarActions {
        ChatFolderBarActions(markRead: { _ in }, mute: { _, _ in }, unmute: { _ in }, edit: { _ in }, manage: {})
    }

    var body: some View {
        let dark = scheme == .dark
        let me = PlusPreviewPeople.me
        let count = Self.folders.count
        let beat = plusStep(s, step: 1.3, count: count)
        PlusScreenSlice {
            PlusPhone {
                PlusChatList {
                    VStack(spacing: 0) {
                        ChatFolderBar(folders: Self.folders, selected: Self.folders[beat].id,
                                      stats: [Self.folders[1].id: ChatFolderStats(unread: 3)],
                                      actions: Self.actions, onSelect: { _ in })
                        // Each folder's rows drawn from the clock: the old ones fade out before the
                        // new ones fade in, so no old row ever shows through a new one.
                        ZStack(alignment: .top) {
                            ForEach(Self.rows.indices, id: \.self) { i in
                                let o = plusStepOpacity(s, index: i, count: count, step: 1.3)
                                if o > 0.001 {
                                    VStack(spacing: 0) {
                                        ForEach(Self.rows[i], id: \.id) { c in
                                            ChatRow(conv: c, me: me, dark: dark)
                                        }
                                    }
                                    .opacity(o)
                                    .offset(y: (1 - o) * 6)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Tag Search: a channel's real post with a #tag; the results sheet slides up with its own header
/// (`TagPostsHeader`), the All Media tab bar (`MediaTabBar`) and real result cards (`TagPostCard`).
private struct TagSearchScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme
    private static let tag = "#fariin"

    private static let post: Message = {
        var m = PlusPreviewChats.message("tag-post", from: PlusPreviewPeople.fariin.uid,
                                         "Fariin 2.0 is out today, tell us what you think \(tag)", minutesAgo: 5)
        m.views = 1200
        return m
    }()

    private static let results: [TagPostResult] = {
        let p = PlusPreviewPeople.self
        func result(_ x: PlusPreviewPeople.Person, handle: String, _ text: String, minutes: Double) -> TagPostResult {
            TagPostResult(id: PlusPreviewPeople.prefix + "tag-" + x.key, cid: PlusPreviewChats.cid + "-" + x.key,
                          name: x.name, photoUrl: x.photo, verified: false, publicName: handle,
                          message: PlusPreviewChats.message("tag-" + x.key, from: x.uid, text, minutesAgo: minutes))
        }
        return [result(p.techSomali, handle: "techsomali", "Our review of the new \(tag) update is up", minutes: 120),
                result(p.dailyNews, handle: "dailynews", "\(tag) now has channels for everyone", minutes: 1500)]
    }()

    var body: some View {
        let dark = scheme == .dark
        let away = 1 - plusRamp(s, PlusMotion.reset, PlusMotion.reset + 0.3)
        let up = plusRamp(s, 1.15, 1.75) * away
        let rows = plusRamp(s, 1.7, 2.15) * away
        let fariin = PlusPreviewPeople.fariin
        PlusScreenSlice {
            PlusPhone {
                ZStack(alignment: .top) {
                    Theme.bg(dark)
                    VStack(spacing: 0) {
                        PlusChatTopBar(person: fariin, subtitle: "12,400 followers", verified: true)
                        PlusMessageRow(message: Self.post, dark: dark, channel: fariin.name)
                            .padding(.top, 10)
                    }
                    if up > 0.001 {
                        sheet(dark: dark, rows: rows)
                            .offset(y: 64 + (1 - up) * 480)
                    }
                }
            }
        }
    }

    /// The results sheet: its header, the two tabs and the first results.
    private func sheet(dark: Bool, rows: Double) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 34, bottomLeadingRadius: 0,
                                           bottomTrailingRadius: 0, topTrailingRadius: 34, style: .continuous)
        let cardWidth = TagCard.width(in: PlusScreen.width)
        return VStack(spacing: 0) {
            TagPostsHeader(tag: Self.tag, count: rows > 0.5 ? 128 : nil, onClose: {})
            MediaTabBar(titles: TagPosts.tabTitles, selection: .constant(TagPosts.tabPublic))
                .padding(.bottom, 8)
            VStack(alignment: .leading, spacing: TagCard.gap) {
                ForEach(Self.results) { r in
                    TagPostCard(result: r, width: cardWidth, onLink: { _, _ in })
                }
            }
            .padding(.leading, TagCard.leftInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(rows)
            .offset(y: (1 - rows) * 14)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 560, alignment: .top)
        .background { ChatWallpaperBackground(cid: PlusPreviewChats.cid) }
        .clipShape(shape)
        .shadow(color: .black.opacity(dark ? 0.5 : 0.14), radius: 20, x: 0, y: -2)
    }
}

// MARK: - The sheet's page

/// One page of the feature sheet: the preview filling the top edge to edge, then the title and what
/// the feature does. The words scroll on their own if a large text size needs the room, so the
/// title is never covered.
struct PlusFeaturePageView: View {
    let id: String
    let title: String
    let detail: String
    let active: Bool
    var pins: Int?

    /// The preview's height. The sheet is sized to its content (owner 2026-11-20: no empty gap under
    /// the words), so the preview has a fixed height and the sheet adds the words' measured height.
    static let stage: CGFloat = 360

    var body: some View {
        VStack(spacing: 0) {
            PlusFeaturePreview(id: id, pins: pins, active: active)
                .frame(height: Self.stage)
            // Scrolls only when the sheet is capped (very long words, very large text).
            ScrollView {
                Self.words(title: title, detail: detail)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    /// The title and the words under the preview. The sheet measures this same view for every
    /// feature, so its height matches what each page draws.
    static func words(title: String, detail: String) -> some View {
        VStack(spacing: 10) {
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(detail)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 22)
        .padding(.bottom, 12)
    }
}

/// The page indicator: a short window of dots around the page in view, the current one a small
/// capsule, so thirteen pages never read as a long row.
struct PlusPageIndicator: View {
    let count: Int
    let index: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                let d = abs(i - index)
                let visible = d <= 3
                let side: CGFloat = d == 3 ? 4 : 6
                Capsule()
                    .fill(i == index ? Color.primary : Color.secondary.opacity(0.4))
                    .frame(width: i == index ? 18 : side, height: side)
                    .padding(.horizontal, visible ? 3 : 0)
                    .frame(width: visible ? nil : 0)
                    .opacity(visible ? 1 : 0)
            }
        }
        .frame(height: 8)
        .animation(PlusMotion.settle, value: index)
        .accessibilityElement()
        .accessibilityLabel("Page \(index + 1) of \(count)")
    }
}

/// A soft four-point sparkle, used by the feature previews.
struct PlusSparkleShape: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY)
        let w = r.width / 2, h = r.height / 2
        let k: CGFloat = 0.22
        p.move(to: CGPoint(x: c.x, y: c.y - h))
        p.addQuadCurve(to: CGPoint(x: c.x + w, y: c.y), control: CGPoint(x: c.x + w * k, y: c.y - h * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y + h), control: CGPoint(x: c.x + w * k, y: c.y + h * k))
        p.addQuadCurve(to: CGPoint(x: c.x - w, y: c.y), control: CGPoint(x: c.x - w * k, y: c.y + h * k))
        p.addQuadCurve(to: CGPoint(x: c.x, y: c.y - h), control: CGPoint(x: c.x - w * k, y: c.y - h * k))
        p.closeSubpath()
        return p
    }
}
