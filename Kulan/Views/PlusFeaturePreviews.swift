import SwiftUI
import UIKit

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
    let id: String
    /// The real pinned-chat limit, when the server sent one.
    var pins: Int?
    /// The page in view.
    var active: Bool = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var startedAt = Date()

    var body: some View {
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
        PlusBadgeImage(size: side * VerifiedMark.scale * PlusBadgeStyle.artScale)
            .frame(width: side, height: side)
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

/// A screen's large title, as the chat list draws "Chats".
private struct MiniLargeTitle: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 24, weight: .bold))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 6)
    }
}

/// An inline title, for a pushed page or a sheet, with the app's own icon before it.
private struct MiniInlineTitle: View {
    let text: String
    var icon: String? = nil

    var body: some View {
        HStack(spacing: 6) {
            if let icon {
                Image(icon).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 16, height: 16)
            }
            Text(text).font(.system(size: 15, weight: .semibold))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }
}

/// One chat-list row: the face, the name with its marks, the time, the last message and whatever
/// sits at the row's end (a pin), with the list's hairline under it.
private struct MiniChatRow<Marks: View, Accessory: View>: View {
    let seed: Int
    let name: String
    let preview: String
    let time: String
    var divider: Bool
    let marks: Marks
    let accessory: Accessory

    init(seed: Int, name: String, preview: String, time: String, divider: Bool = true,
         @ViewBuilder marks: () -> Marks, @ViewBuilder accessory: () -> Accessory) {
        self.seed = seed
        self.name = name
        self.preview = preview
        self.time = time
        self.divider = divider
        self.marks = marks()
        self.accessory = accessory()
    }

    var body: some View {
        HStack(spacing: 11) {
            MiniFace(seed: seed, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 3) {
                    Text(name)
                        .font(.system(size: 15, weight: .semibold))
                        .lineLimit(1)
                    marks
                    Spacer(minLength: 6)
                    Text(time)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                HStack(spacing: 6) {
                    Text(preview)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    accessory
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) {
            if divider {
                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(height: 0.5)
                    .padding(.leading, 69)
            }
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

/// A chat bubble: the chat's own colours (`Theme.defaultBubble`, `Theme.received`), the tail corner
/// tucked in, the time inside. `fill` and `ink` draw a Plus style's gradient and its text colour.
private struct MiniBubble: View {
    let text: String
    let mine: Bool
    var time: String = "9:41"
    var fill: [Color]? = nil
    var ink: Color? = nil
    var compact = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let base = mine ? Theme.defaultBubble(dark) : Theme.received(dark)
        let colors = fill ?? [base, base]
        let textColor = ink ?? (mine ? Color.white : Color.primary)
        let r: CGFloat = compact ? 12 : 17
        let shape = UnevenRoundedRectangle(topLeadingRadius: r, bottomLeadingRadius: mine ? r : 5,
                                           bottomTrailingRadius: mine ? 5 : r, topTrailingRadius: r,
                                           style: .continuous)
        HStack(alignment: .lastTextBaseline, spacing: compact ? 4 : 6) {
            Text(text).font(.system(size: compact ? 10 : 14))
            Text(time).font(.system(size: compact ? 7 : 10)).opacity(0.65).monospacedDigit()
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, compact ? 8 : 12)
        .padding(.vertical, compact ? 5 : 7)
        .background(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing), in: shape)
        .frame(maxWidth: .infinity, alignment: mine ? .trailing : .leading)
    }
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
        case "appIcons": return 1.0          // the first Plus icon on the home screen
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

/// Plus Badge: the chat list, and the star lands beside your name with a light passing over the row.
private struct BadgeScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let on = s >= 0.7 && s < PlusMotion.reset
        let sweep = plusRamp(s, 0.95, 1.9)
        PlusScreenSlice {
            VStack(spacing: 0) {
                MiniLargeTitle(text: "Chats")
                MiniChatRow(seed: 0, name: "Ayaan", preview: "Plus looks good on you", time: "9:41", marks: {
                    PlusPreviewArt.star(15)
                        .scaleEffect(on ? 1 : 0.2)
                        .opacity(on ? 1 : 0)
                        .animation(PlusMotion.pop, value: on)
                }, accessory: { EmptyView() })
                .overlay { shine(sweep) }
                .clipped()
                MiniChatRow(seed: -1, name: "Fariin", preview: "Welcome to Fariin Plus", time: "9:30", marks: {
                    PlusPreviewArt.verified()
                }, accessory: { EmptyView() })
                MiniChatRow(seed: 3, name: "Liban", preview: "See you tomorrow", time: "Yesterday", marks: {
                    EmptyView()
                }, accessory: { EmptyView() })
            }
        }
    }

    /// One soft band of light crossing the row, once, as the star lands.
    private func shine(_ p: Double) -> some View {
        GeometryReader { geo in
            LinearGradient(colors: [.white.opacity(0), .white.opacity(scheme == .dark ? 0.10 : 0.45), .white.opacity(0)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(width: 90)
                .rotationEffect(.degrees(16))
                .offset(x: -90 + CGFloat(p) * (geo.size.width + 180))
                .opacity(p > 0 && p < 1 ? 1 : 0)
        }
        .allowsHitTesting(false)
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

    /// The dashed ring with the hours inside (`storyLifetimeMenu`'s label, small).
    private func ring(hours: Int, pop: Double) -> some View {
        ZStack {
            Circle()
                .strokeBorder(style: StrokeStyle(lineWidth: 1.1, dash: [1.7, 1.4]))
            Text("\(hours)")
                .font(.system(size: 7.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(hours)))
                .animation(PlusMotion.pop, value: hours)
        }
        .foregroundStyle(.white)
        .frame(width: 17, height: 17)
        .shadow(color: .black.opacity(0.35), radius: 1.5)
        .scaleEffect(1 + 0.3 * CGFloat(pop))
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

/// The system's segmented control, small: a grey track and a lifted thumb sliding to the pick.
private struct MiniSegmented: View {
    let labels: [String]
    let index: Int
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width / CGFloat(max(1, labels.count))
            ZStack(alignment: .leading) {
                Capsule().fill(Color(uiColor: .tertiarySystemFill))
                Capsule()
                    .fill(scheme == .dark ? Color(hex: 0x5A5A5E) : Color.white)
                    .shadow(color: .black.opacity(0.12), radius: 3, x: 0, y: 1)
                    .frame(width: w - 4, height: geo.size.height - 4)
                    .offset(x: CGFloat(index) * w + 2)
                HStack(spacing: 0) {
                    ForEach(labels.indices, id: \.self) { i in
                        Text(labels[i])
                            .font(.system(size: 13, weight: i == index ? .semibold : .medium))
                            .frame(width: w)
                    }
                }
            }
        }
        .frame(height: 32)
        .animation(PlusMotion.settle, value: index)
    }
}

/// App Icons: a home screen, and Fariin's icon turns into each Plus icon in turn.
private struct AppIconsScene: View {
    let s: Double

    var body: some View {
        // 0 is Fariin's own icon, then the Plus icons the picker offers.
        let count = PlusAppIcons.offered.count + 1
        PlusScreenSlice(fill: Color(hex: 0x06305E)) {
            ZStack(alignment: .top) {
                LinearGradient(colors: [Color(hex: 0x06305E), Color(hex: 0x0A5FB4), Color(hex: 0x3DA1FD)],
                               startPoint: .top, endPoint: .bottom)
                VStack(spacing: 18) {
                    ForEach(0..<2, id: \.self) { row in
                        HStack(spacing: 18) {
                            ForEach(0..<4, id: \.self) { col in
                                if row == 0 && col == 1 {
                                    fariinTile(count: count)
                                } else {
                                    blankTile
                                }
                            }
                        }
                    }
                }
                .padding(.top, 34)
            }
        }
        .environment(\.colorScheme, .dark)
    }

    private func icon(_ beat: Int) -> UIImage? {
        if beat == 0 { return PlusPreviewArt.appIcon }
        let i = beat - 1
        return i < PlusPreviewArt.plusIcons.count ? PlusPreviewArt.plusIcons[i] : nil
    }

    private func fariinTile(count: Int) -> some View {
        VStack(spacing: 5) {
            ZStack {
                // The step comes from the count, so every icon the picker offers gets its turn
                // before the loop resets (a fixed 0.85 s pushed the last ones past the reset).
                // Shorter fades leave each icon on screen a little longer at this pace.
                let step = PlusMotion.reset / Double(max(count, 1))
                ForEach(0..<count, id: \.self) { i in
                    let o = plusStepOpacity(s, index: i, count: count, step: step,
                                            out: 0.08, fadeIn: 0.16)
                    if o > 0.001 {
                        Group {
                            if let ui = icon(i) {
                                Image(uiImage: ui).resizable().scaledToFill()
                            } else {
                                PlusBadgeStyle.color
                                    .overlay(PlusPreviewArt.whiteStar(24))
                            }
                        }
                        .scaleEffect(i == 0 ? 1 : 0.6 + 0.4 * o)
                        .opacity(o)
                    }
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .shadow(color: .black.opacity(0.3), radius: 8, x: 0, y: 4)
            Text("Fariin")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .frame(height: 13)
        }
    }

    /// Someone else's app: a frosted tile with its label as a soft line.
    private var blankTile: some View {
        VStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .fill(.white.opacity(0.16))
                .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
                .frame(width: 52, height: 52)
            Capsule()
                .fill(.white.opacity(0.28))
                .frame(width: 30, height: 4)
                .frame(height: 13)
        }
    }
}

/// More Pinned Chats: a chat lifts out of the list, rises to the pinned ones at the top, and its
/// pin drops into place.
private struct PinsScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    private struct Chat {
        let name: String
        let preview: String
        let time: String
    }
    private static let chats: [Chat] = [
        Chat(name: "Family", preview: "Mum: Dinner at 7", time: "9:41"),
        Chat(name: "Hodan", preview: "On my way", time: "9:12"),
        Chat(name: "Liban", preview: "Sounds good", time: "8:30"),
        Chat(name: "Sagal", preview: "Can you send the photos?", time: "Mon"),
    ]

    var body: some View {
        let lifted = s >= 0.9 && s < PlusMotion.reset
        let moved = s >= 1.5 && s < PlusMotion.reset
        let pinned = s >= 2.1 && s < PlusMotion.reset
        let order = moved ? [3, 0, 1, 2] : [0, 1, 2, 3]
        PlusScreenSlice {
            VStack(spacing: 0) {
                MiniLargeTitle(text: "Chats")
                ForEach(order, id: \.self) { i in
                    row(i, lifted: lifted, pinned: pinned)
                }
            }
            .animation(PlusMotion.settle, value: moved)
            .animation(PlusMotion.settle, value: lifted)
            .animation(PlusMotion.pop, value: pinned)
        }
    }

    private func row(_ i: Int, lifted: Bool, pinned: Bool) -> some View {
        let c = Self.chats[i]
        let isNew = i == 3
        let showPin = i < 2 || (isNew && pinned)
        let raised = isNew && lifted && !pinned
        return MiniChatRow(seed: i + 2, name: c.name, preview: c.preview, time: c.time, marks: {
            EmptyView()
        }, accessory: {
            Image("ic_pin_menu").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 13, height: 13)
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isNew && !pinned ? -35 : 0))
                .offset(y: isNew && !pinned ? -12 : 0)
                .opacity(showPin ? 1 : 0)
        })
        .background(Theme.bg(scheme == .dark))
        .scaleEffect(raised ? 1.03 : 1)
        .shadow(color: .black.opacity(raised ? 0.16 : 0), radius: 10, x: 0, y: 4)
        .zIndex(isNew ? 1 : 0)
    }
}

/// Profile Visitors: the visitors list, and a new face slides in at the top.
private struct VisitorsScene: View {
    let s: Double

    var body: some View {
        let arrived = s >= 0.9 && s < PlusMotion.reset
        PlusScreenSlice {
            VStack(spacing: 0) {
                MiniInlineTitle(text: "Visitors", icon: "ic_views")
                Text("Last 30 days")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 4)
                if arrived {
                    visitor(seed: 6, name: "Nimco", when: "Just now")
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                visitor(seed: 1, name: "Hodan", when: "1 hour ago")
                visitor(seed: 4, name: "Abdi", when: "Yesterday")
                visitor(seed: 2, name: "Maryan", when: "3 days ago")
            }
            .animation(PlusMotion.settle, value: arrived)
        }
    }

    private func visitor(seed: Int, name: String, when: String) -> some View {
        HStack(spacing: 11) {
            MiniFace(seed: seed, size: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 15, weight: .semibold))
                Text(when).font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// Animated Profile Picture: the profile's top, its picture moving like a short looping video.
private struct AnimatedAvatarScene: View {
    let s: Double

    var body: some View {
        let a = s / PlusMotion.loop * 2 * Double.pi
        PlusScreenSlice {
            VStack(spacing: 0) {
                MovingAvatarArt(angle: a)
                    .frame(width: 100, height: 100)
                    .clipShape(Circle())
                    .padding(.top, 30)
                HStack(spacing: 4) {
                    Text("Ayaan").font(.system(size: 20, weight: .semibold))
                    PlusPreviewArt.star(18)
                }
                .padding(.top, 14)
                Text("online")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
                HStack(spacing: 22) {
                    action("message.fill", "Message")
                    action("phone.fill", "Call")
                    action("video.fill", "Video")
                }
                .padding(.top, 18)
            }
        }
    }

    private func action(_ symbol: String, _ label: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .frame(width: 42, height: 42)
                .background(Color(uiColor: .secondarySystemFill), in: Circle())
            Text(label).font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }
}

/// The animated picture: soft shapes in the app's blues drifting on one closed path, so the loop
/// has no seam.
private struct MovingAvatarArt: View {
    let angle: Double

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x0A3D91), PlusBadgeStyle.color],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle()
                .fill(Color(hex: 0x06B6D4))
                .frame(width: 66, height: 66)
                .offset(x: CGFloat(cos(angle)) * 24, y: CGFloat(sin(angle)) * 18)
                .blur(radius: 14)
            Circle()
                .fill(Color(hex: 0x6366F1))
                .frame(width: 58, height: 58)
                .offset(x: CGFloat(cos(angle * 2 + 2)) * 20, y: CGFloat(sin(angle + 1)) * 22)
                .blur(radius: 12)
            Circle()
                .fill(.white.opacity(0.5))
                .frame(width: 26, height: 26)
                .offset(x: CGFloat(sin(angle)) * 20, y: CGFloat(cos(angle * 2)) * 14)
                .blur(radius: 8)
        }
    }
}

/// Story Rewatches: the story viewers sheet (always dark, like the real one); the rewatch chip
/// appears beside a viewer and counts up when they come back again.
private struct RewatchScene: View {
    let s: Double

    var body: some View {
        let count = (s < 1.0 || s >= PlusMotion.reset) ? 0 : (s < 2.6 ? 1 : 2)
        PlusScreenSlice(fill: Color(hex: 0x1C1C1E)) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Image("ic_views").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 16, height: 16)
                    Text("Viewers").font(.system(size: 15, weight: .semibold))
                    Text("24").font(.system(size: 15)).foregroundStyle(.white.opacity(0.5)).monospacedDigit()
                    Spacer()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .padding(.top, 18)
                .padding(.bottom, 8)
                viewer(seed: 1, name: "Hodan", when: count > 0 ? "Just now" : "2 min ago", again: count, liked: false)
                viewer(seed: 4, name: "Abdi", when: "8 min ago", again: 0, liked: true)
                viewer(seed: 5, name: "Sagal", when: "15 min ago", again: 3, liked: false)
                viewer(seed: 7, name: "Liban", when: "1 hour ago", again: 0, liked: false)
            }
            .animation(PlusMotion.pop, value: count)
        }
        .environment(\.colorScheme, .dark)
    }

    private func viewer(seed: Int, name: String, when: String, again: Int, liked: Bool) -> some View {
        HStack(spacing: 11) {
            MiniFace(seed: seed, size: 38)
                .overlay(alignment: .bottomTrailing) {
                    if liked {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(Color(red: 1.0, green: 0.27, blue: 0.38))
                            .frame(width: 16, height: 16)
                            .liquidGlass(Circle())
                            .offset(x: 4, y: 3)
                    }
                }
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                Text(when)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .contentTransition(.opacity)
            }
            Spacer(minLength: 6)
            if again > 0 {
                RewatchChip(count: again)
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
            Image(systemName: "ellipsis")
                .font(.system(size: 14))
                .foregroundStyle(.white.opacity(0.55))
                .frame(width: 22)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }
}

/// The viewers sheet's own rewatch chip (`StoryViewersSheetUIKit.rewatchChip`): the count in the Plus
/// colour on a soft capsule of the same colour.
private struct RewatchChip: View {
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .bold))
            Text("\(count)")
                .font(.system(size: 12, weight: .semibold))
                .monospacedDigit()
                .contentTransition(.numericText(value: Double(count)))
        }
        .foregroundStyle(PlusBadgeStyle.color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(PlusBadgeStyle.color.opacity(0.18)))
        .fixedSize()
    }
}

/// Bubble Styles (Plus feature `pictureBubbles`, owner 2026-11-20): a chat, and your bubble turns
/// into a real picture bubble (`PictureBubble`, the chat's own drawing) from one pack after another
/// as the pack chips below move.
private struct PictureBubblesScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme
    private static let packs: [PictureStyle.Pack] = [.anime, .genZ, .cute, .sport]

    /// The first style of each pack shown, in the picker's order.
    private static let styles: [PictureStyle] = packs.compactMap { pack in
        PictureStyles.all.first { $0.group == pack }
    }

    var body: some View {
        let styles = Self.styles
        let beat = plusStep(s, step: 1.3, count: styles.count)
        PlusScreenSlice {
            VStack(spacing: 7) {
                MiniChatHeader(seed: 1, name: "Hodan")
                MiniBubble(text: "Your bubbles look new", mine: false, time: "9:40")
                // Every style drawn from the clock; only the picked one is visible at rest.
                ZStack(alignment: .trailing) {
                    ForEach(styles.indices, id: \.self) { i in
                        let o = plusStepOpacity(s, index: i, count: styles.count, step: 1.3)
                        if o > 0.001 {
                            PictureBubble(style: styles[i], text: "Picture bubbles!", dark: scheme == .dark)
                                .scaleEffect(0.8 * (0.85 + 0.15 * o), anchor: .trailing)
                                .opacity(o)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 64, alignment: .trailing)
                HStack(spacing: 5) {
                    ForEach(Self.packs.indices, id: \.self) { i in
                        packChip(Self.packs[i].rawValue, on: i == beat)
                    }
                }
                .padding(.top, 8)
                .animation(PlusMotion.settle, value: beat)
            }
            .padding(.horizontal, 12)
        }
    }

    /// The pack chip, drawn like the folder bar's chips: glass, the picked one filled.
    private func packChip(_ name: String, on: Bool) -> some View {
        Text(name)
            .font(.system(size: 13, weight: on ? .semibold : .medium))
            .lineLimit(1)
            .fixedSize()
            .foregroundStyle(on ? Color(uiColor: .label) : Color(uiColor: .secondaryLabel))
            .padding(.horizontal, 11)
            .frame(height: 30)
            .background {
                if on { Capsule().fill(Color(uiColor: .tertiarySystemFill)) }
            }
            .liquidGlass(Capsule())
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

    /// The other wallpapers in the strip (two corners each), around the picked one.
    private static let otherTiles: [[UInt]] = [
        [0x2E7D6B, 0x1B4F72],
        [0xE6CA0F, 0x971111],
        [0x3A3A40, 0x1C1C20],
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
    private func phone<Overlay: View>(seed: Int, name: String, mine: Bool, wall: Bool, pill: Bool,
                                      @ViewBuilder overlay: () -> Overlay) -> some View {
        let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
        let words: [String] = mine ? ["You set a new wallpaper", "for this chat"]
                                   : ["Ayaan set a new wallpaper", "for this chat"]
        let top = overlay()
        return ZStack(alignment: .topLeading) {
            Theme.bg(true)
            Self.wallpaper(1)
                .opacity(wall ? 1 : 0)
                .animation(wall ? PlusMotion.blend : nil, value: wall)
            VStack(spacing: 6) {
                MiniChatHeader(seed: seed, name: name)
                VStack(spacing: 6) {
                    MiniBubble(text: "How are you?", mine: !mine, time: "9:40")
                    MiniBubble(text: "Good, you?", mine: mine)
                    notice(words)
                        .scaleEffect(pill ? 1 : 0.6)
                        .opacity(pill ? 1 : 0)
                        .animation(pill ? PlusMotion.pop : nil, value: pill)
                        .padding(.top, 6)
                }
                .padding(.horizontal, 10)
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

    /// The colourful wallpaper the finger picks, at `k` of the phone's size (the tile is small).
    private static func wallpaper(_ k: CGFloat) -> some View {
        LinearGradient(colors: [Color(hex: 0xFF8A65), Color(hex: 0xE5578F),
                                Color(hex: 0x7B5CE6), Color(hex: 0x3AA0E8)],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                ZStack {
                    Circle()
                        .fill(Color(hex: 0xFFD36E).opacity(0.55))
                        .frame(width: 140 * k, height: 140 * k)
                        .blur(radius: 30 * k)
                        .offset(x: -60 * k, y: -90 * k)
                    Circle()
                        .fill(Color(hex: 0x37D0C4).opacity(0.45))
                        .frame(width: 160 * k, height: 160 * k)
                        .blur(radius: 34 * k)
                        .offset(x: 70 * k, y: 110 * k)
                }
            }
            .clipped()
    }

    /// The notice pill, one capsule per line, as the chat draws a two-line notice.
    private func notice(_ lines: [String]) -> some View {
        VStack(spacing: 0) {
            ForEach(lines.indices, id: \.self) { i in
                Text(lines[i])
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background {
                        ZStack {
                            Capsule().fill(.ultraThinMaterial)
                            Capsule().fill(Color.black.opacity(0.30))
                        }
                    }
            }
        }
        .frame(maxWidth: .infinity)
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

    /// What a tile shows: None first, then wallpapers, the colourful one at `Geo.picked`.
    @ViewBuilder private static func tileFill(_ i: Int) -> some View {
        if i == 0 {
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
        } else if i == Geo.picked {
            wallpaper(Geo.tileSize.width / Geo.screen.width)
        } else {
            LinearGradient(colors: otherTiles[(i - 1) % otherTiles.count].map { Color(hex: $0) },
                           startPoint: .topLeading, endPoint: .bottomTrailing)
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

/// Send Effects: the effect is picked, the message goes up into the chat, and the effect plays over
/// it. Each loop shows the next of the four effects.
private struct SendEffectsScene: View {
    let s: Double
    let round: Int

    var body: some View {
        let effects = SendEffect.allCases
        let fx = effects[round % effects.count]
        let choosing = s >= 0.2 && s < 1.0
        let sent = s >= 1.0 && s < PlusMotion.reset
        let p = min(1, max(0, (s - 1.3) / 2.2))
        PlusScreenSlice {
            ZStack(alignment: .top) {
                VStack(spacing: 7) {
                    MiniChatHeader(seed: 2, name: "Maryan")
                    MiniBubble(text: "It's my birthday today", mine: false, time: "9:40")
                    if sent {
                        MiniBubble(text: "Happy birthday!", mine: true)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    composer(text: sent ? nil : "Happy birthday!", effect: fx, choosing: choosing)
                        .padding(.top, 6)
                }
                .padding(.horizontal, 12)
                .animation(PlusMotion.settle, value: sent)
                .animation(PlusMotion.pop, value: choosing)
                EffectParticles(effect: fx, p: p)
                    .allowsHitTesting(false)
            }
        }
    }

    /// The composer: the field, the send button, and while sending is held, the effect picked above it.
    private func composer(text: String?, effect: SendEffect, choosing: Bool) -> some View {
        HStack(spacing: 8) {
            Text(text ?? "Message")
                .font(.system(size: 13))
                .foregroundStyle(text == nil ? Color.secondary : Color.primary)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .background(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 1))
            Image(systemName: "arrow.up")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Color.onFariinAction)
                .frame(width: 32, height: 32)
                .background(Color.fariinAction, in: Circle())
                .scaleEffect(choosing ? 1.12 : 1)
        }
        .overlay(alignment: .topTrailing) {
            if choosing {
                Label(effect.title, systemImage: effect.symbol)
                    .font(.system(size: 12, weight: .semibold))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .liquidGlass(Capsule())
                    .offset(y: -40)
                    .transition(.scale(scale: 0.8, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
    }
}

/// The effect over the chat: sixteen pieces on fixed seeds, moved by `p` (0 = not yet, 1 = done).
private struct EffectParticles: View {
    let effect: SendEffect
    let p: Double

    private struct Piece {
        var x: CGFloat
        var y: CGFloat
        var scale: CGFloat
        var angle: Double
        var alpha: Double
    }

    private static let colors: [UInt] = [0x0590F7, 0xFF5E7A, 0xFF9F0A, 0x34C759, 0xFFD60A]

    var body: some View {
        GeometryReader { geo in
            ZStack {
                ForEach(0..<16, id: \.self) { k in
                    let piece = Self.place(effect, k: k, p: p, w: geo.size.width, h: geo.size.height)
                    glyph(k)
                        .scaleEffect(piece.scale)
                        .rotationEffect(.degrees(piece.angle))
                        .opacity(piece.alpha)
                        .position(x: piece.x, y: piece.y)
                }
            }
        }
        .opacity(p > 0 && p < 1 ? 1 : 0)
    }

    @ViewBuilder private func glyph(_ k: Int) -> some View {
        let tint = Color(hex: Self.colors[k % Self.colors.count])
        switch effect {
        case .hearts:
            Image(systemName: "heart.fill")
                .font(.system(size: 16))
                .foregroundStyle(Color(hex: k % 3 == 0 ? 0xFF2D55 : 0xFF5E7A))
        case .confetti:
            RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                .fill(tint)
                .frame(width: 5, height: 10)
        case .balloons:
            Image(systemName: "balloon.fill")
                .font(.system(size: 24))
                .foregroundStyle(tint)
        case .fireworks:
            Circle()
                .fill(k % 3 == 0 ? Color.white : Color(hex: k % 3 == 1 ? 0x0590F7 : 0xFFD60A))
                .frame(width: 5, height: 5)
                .shadow(color: Color(hex: 0x0590F7).opacity(0.8), radius: 3)
        }
    }

    /// Where piece `k` is at `p`. Starts are staggered a little so the pieces do not move as one.
    private static func place(_ effect: SendEffect, k: Int, p: Double, w: CGFloat, h: CGFloat) -> Piece {
        let r1 = plusSeeded(k, 1), r2 = plusSeeded(k, 2), r3 = plusSeeded(k, 3)
        let life = min(1, max(0, (p - r3 * 0.25) / 0.75))
        let fade = life <= 0 ? 0 : (1 - life) * min(1, life * 6)
        // The sent bubble's middle.
        let ox = w * 0.72, oy: CGFloat = 112
        let l = CGFloat(life)
        switch effect {
        case .hearts:
            let x = ox + CGFloat(r2 - 0.5) * 140 * l + CGFloat(sin(life * 6 + r1 * 6)) * 8
            let y = oy - l * CGFloat(70 + 70 * r1)
            return Piece(x: x, y: y, scale: 0.5 + 0.6 * l, angle: (r2 - 0.5) * 30, alpha: fade)
        case .confetti:
            let a = r2 * 2 * Double.pi
            let speed = CGFloat(80 + 90 * r1)
            let x = ox + CGFloat(cos(a)) * speed * l
            let y = oy + CGFloat(sin(a)) * speed * l * 0.7 + 150 * l * l
            return Piece(x: x, y: y, scale: 1, angle: r1 * 720 * life, alpha: fade)
        case .balloons:
            let x = w * CGFloat(0.08 + 0.84 * r2) + CGFloat(sin(life * 5 + r1 * 6)) * 6
            let y = h + 30 - l * (h + 80)
            return Piece(x: x, y: y, scale: 0.7 + 0.5 * CGFloat(r1), angle: sin(life * 4 + r2 * 6) * 8, alpha: min(1, fade * 2))
        case .fireworks:
            // A burst above the bubble: an even ring opening fast, then sinking as it fades.
            let a = Double(k) / 16 * 2 * Double.pi + r2 * 0.3
            let open = 1 - pow(1 - life, 3)
            let dist = CGFloat((55 + 25 * r1) * open)
            return Piece(x: ox - 30 + CGFloat(cos(a)) * dist, y: oy - 20 + CGFloat(sin(a)) * dist + 40 * l * l,
                         scale: 1 - 0.4 * l, angle: 0, alpha: fade)
        }
    }
}

/// Own Chat Key: the Chat Key card; the random key is cleared and your own one is typed in.
private struct ChatKeyScene: View {
    let s: Double
    private static let random = Array("482917")
    private static let own = Array("246810")

    var body: some View {
        let digits = Self.digits(s)
        let editing = s >= 1.0 && s < 2.9
        let blink = Int(s * 2.5) % 2 == 0
        let custom = s >= 1.6 && s < PlusMotion.reset
        PlusScreenSlice(fill: Color(uiColor: .systemGroupedBackground)) {
            VStack(spacing: 0) {
                MiniInlineTitle(text: "Chat Key", icon: "ic_chat_key")
                VStack(spacing: 12) {
                    HStack(spacing: 2) {
                        Text(Self.spaced(digits))
                            .font(.system(size: 30, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .contentTransition(.numericText())
                        Capsule()
                            .fill(PlusBadgeStyle.color)
                            .frame(width: 2.5, height: 30)
                            .opacity(editing && blink ? 1 : 0)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 44)
                    .animation(PlusMotion.pop, value: digits)
                    HStack(spacing: 8) {
                        pill("Copy") { Image(systemName: "doc.on.doc") }
                        pill("Share") { Image("ic_link_share").renderingMode(.template) }
                    }
                }
                .padding(14)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                .padding(.horizontal, 14)
                Text(custom ? "Your own Chat Key" : "A random Chat Key")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
                    .padding(.top, 8)
                    .animation(PlusMotion.blend, value: custom)
            }
        }
    }

    private func pill<Icon: View>(_ title: String, @ViewBuilder icon: () -> Icon) -> some View {
        Label { Text(title) } icon: { icon() }
            .font(.system(size: 13, weight: .semibold))
            .frame(maxWidth: .infinity)
            .frame(height: 34)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
    }

    /// The random key until 1.0 s, cleared one digit at a time, then the own key typed one at a time.
    private static func digits(_ s: Double) -> String {
        if s < 1.0 || s >= PlusMotion.reset { return String(random) }
        if s < 1.6 {
            let keep = max(0, random.count - Int((s - 1.0) / 0.1))
            return String(random.prefix(keep))
        }
        let typed = min(own.count, Int((s - 1.6) / 0.2) + 1)
        return String(own.prefix(typed))
    }

    /// "482917" as "482 917", the way the Chat Key page shows it.
    private static func spaced(_ d: String) -> String {
        guard d.count > 3 else { return d }
        return String(d.prefix(3)) + " " + String(d.dropFirst(3))
    }
}

/// Gift Plus: a chat, the gift card goes up, its star turns as it opens, and the friend says thanks.
private struct GiftScene: View {
    let s: Double

    var body: some View {
        let sent = s >= 0.6 && s < PlusMotion.reset
        let opened = s >= 1.5 && s < PlusMotion.reset
        let thanks = s >= 2.6 && s < PlusMotion.reset
        PlusScreenSlice {
            VStack(spacing: 7) {
                MiniChatHeader(seed: 5, name: "Sagal")
                MiniBubble(text: "I got the job!", mine: false, time: "9:40")
                if sent {
                    GiftCard(opened: opened, s: s)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if thanks {
                    MiniBubble(text: "Thank you, I love it!", mine: false, time: "9:42")
                        .transition(.opacity.combined(with: .offset(y: 8)))
                }
            }
            .padding(.horizontal, 12)
            .animation(PlusMotion.settle, value: sent)
            .animation(PlusMotion.settle, value: thanks)
        }
    }
}

/// The gift as it shows in the chat: the Plus blue with the white star, and what it is under it.
private struct GiftCard: View {
    let opened: Bool
    let s: Double
    @Environment(\.colorScheme) private var scheme
    /// Where the three sparkles sit around the star.
    private static let sparkX: [CGFloat] = [-48, 46, 30]
    private static let sparkY: [CGFloat] = [-22, -26, 24]

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                LinearGradient(colors: [Color(hex: 0x3DA1FD), PlusBadgeStyle.color, Color(hex: 0x0368C2)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                ForEach(0..<3, id: \.self) { k in
                    let twinkle = (sin(s * 3 + Double(k) * 2.1) + 1) / 2
                    PlusSparkleShape()
                        .fill(.white)
                        .frame(width: 9, height: 9)
                        .scaleEffect(CGFloat(0.5 + 0.5 * twinkle))
                        .opacity(opened ? 0.4 + 0.6 * twinkle : 0)
                        .offset(x: Self.sparkX[k], y: Self.sparkY[k])
                }
                PlusPreviewArt.whiteStar(42)
                    .scaleEffect(opened ? 1 : 0.7)
                    .rotation3DEffect(.degrees(opened ? 360 : 0), axis: (x: 0, y: 1, z: 0))
                    .animation(PlusMotion.settle, value: opened)
            }
            .frame(height: 92)
            VStack(alignment: .leading, spacing: 2) {
                Text("Fariin Plus").font(.system(size: 14, weight: .semibold))
                Text("A gift for 12 months").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
        }
        .frame(width: 186)
        .background(Theme.received(scheme == .dark))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// Chat Folders: the chat list with the real folder chips; the pick moves along and the chats
/// below change to that folder's.
private struct FoldersScene: View {
    let s: Double

    private struct Folder {
        let name: String
        let unread: Int
        let rows: [(seed: Int, name: String, preview: String, time: String)]
    }
    private static let folders: [Folder] = [
        Folder(name: "All", unread: 0, rows: [(0, "Hodan", "On my way", "9:41"),
                                              (3, "Team", "Liban: Notes are up", "9:20"),
                                              (6, "Mum", "Call me later", "8:02")]),
        Folder(name: "Family", unread: 3, rows: [(6, "Mum", "Call me later", "8:02"),
                                                 (2, "Family", "Dad: Photos from today", "Mon"),
                                                 (5, "Sagal", "Happy Friday", "Fri")]),
        Folder(name: "Work", unread: 0, rows: [(3, "Team", "Liban: Notes are up", "9:20"),
                                               (7, "Design", "New screens attached", "Tue"),
                                               (1, "Abdi", "Meeting at 2?", "Mon")]),
        Folder(name: "Friends", unread: 0, rows: [(0, "Hodan", "On my way", "9:41"),
                                                  (4, "Yusuf", "Game tonight?", "Sun"),
                                                  (2, "Nimco", "Ha, yes", "Sat")]),
    ]

    var body: some View {
        let count = Self.folders.count
        let beat = plusStep(s, step: 1.3, count: count)
        PlusScreenSlice {
            VStack(spacing: 0) {
                MiniLargeTitle(text: "Chats")
                HStack(spacing: 5) {
                    ForEach(Self.folders.indices, id: \.self) { i in
                        chip(Self.folders[i], on: i == beat)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
                .animation(PlusMotion.settle, value: beat)
                // Each folder's rows drawn from the clock: the old ones fade out before the new
                // ones fade in, so no old row ever shows through a new one.
                ZStack(alignment: .top) {
                    ForEach(Self.folders.indices, id: \.self) { i in
                        let o = plusStepOpacity(s, index: i, count: count, step: 1.3)
                        if o > 0.001 {
                            VStack(spacing: 0) {
                                ForEach(Self.folders[i].rows.indices, id: \.self) { j in
                                    let r = Self.folders[i].rows[j]
                                    MiniChatRow(seed: r.seed, name: r.name, preview: r.preview, time: r.time, marks: {
                                        EmptyView()
                                    }, accessory: { EmptyView() })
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

    /// The folder bar's chip (`ChatFolderBar`): glass, the picked one filled, its unread count.
    private func chip(_ f: Folder, on: Bool) -> some View {
        HStack(spacing: 4) {
            Text(f.name)
                .font(.system(size: 13, weight: on ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
            if f.unread > 0 {
                Text("\(f.unread)")
                    .font(.system(size: 10, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(on ? Color.onFariinAction : Color(uiColor: .systemBackground))
                    .padding(.horizontal, 4)
                    .frame(minWidth: 16, minHeight: 16)
                    .background(Capsule().fill(on ? Color.fariinAction : Color.secondary))
            }
        }
        .foregroundStyle(on ? Color(uiColor: .label) : Color(uiColor: .secondaryLabel))
        .padding(.horizontal, 9)
        .frame(height: 30)
        .background {
            if on { Capsule().fill(Color(uiColor: .tertiarySystemFill)) }
        }
        .liquidGlass(Capsule())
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

/// Tag Search: a channel post with a #tag, the tag pressed, and the results sheet sliding up with
/// posts from other channels that use it.
private struct TagSearchScene: View {
    let s: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let dark = scheme == .dark
        let pressed = s >= 0.8 && s < 1.3
        let away = 1 - plusRamp(s, PlusMotion.reset, PlusMotion.reset + 0.3)
        let up = plusRamp(s, 1.15, 1.75) * away
        let rows = plusRamp(s, 1.7, 2.15) * away
        PlusScreenSlice {
            ZStack(alignment: .top) {
                VStack(spacing: 12) {
                    channelHeader
                    post(tagged("Fariin 2.0 is out today, tell us what you think ", "#fariin", pressed: pressed),
                         views: "1.2K", dark: dark)
                        .padding(.horizontal, 10)
                    Spacer(minLength: 0)
                }
                if up > 0.001 {
                    sheet(dark: dark, rows: rows)
                        .offset(y: 46 + (1 - up) * 380)
                }
            }
        }
    }

    private var channelHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: "chevron.left")
                .font(.system(size: 15, weight: .semibold))
            Spacer()
            VStack(spacing: 0) {
                HStack(spacing: 3) {
                    Text("Fariin").font(.system(size: 14, weight: .semibold))
                    PlusPreviewArt.verified()
                }
                Text("12,400 followers").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            MiniFace(seed: -1, size: 30)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
    }

    /// The results sheet: grabber, "#fariin", the count, the two tabs and two posts.
    private func sheet(dark: Bool, rows: Double) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 22, bottomLeadingRadius: 0,
                                           bottomTrailingRadius: 0, topTrailingRadius: 22, style: .continuous)
        return VStack(spacing: 8) {
            Capsule().fill(Color.primary.opacity(0.25)).frame(width: 34, height: 4).padding(.top, 6)
            VStack(spacing: 0) {
                Text("#fariin").font(.system(size: 15, weight: .semibold))
                Text("128 posts").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            }
            MiniSegmented(labels: ["All Channels", "Following"], index: 0)
                .padding(.horizontal, 14)
            VStack(alignment: .leading, spacing: 6) {
                from(seed: 3, name: "Tech Somali", time: "2h")
                post(tagged("Our review of the new ", "#fariin", after: " update is up"), views: "860", dark: dark)
                from(seed: 6, name: "Hiiraan Daily", time: "Yesterday")
                post(tagged("", "#fariin", after: " now has channels for everyone"), views: "3.4K", dark: dark)
            }
            .padding(.horizontal, 10)
            .opacity(rows)
            .offset(y: (1 - rows) * 10)
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 400, alignment: .top)
        .background(Theme.bg(dark), in: shape)
        .overlay(shape.stroke(Color.primary.opacity(dark ? 0.14 : 0.06), lineWidth: 1))
        .shadow(color: .black.opacity(dark ? 0.5 : 0.14), radius: 16, x: 0, y: -2)
    }

    private func from(seed: Int, name: String, time: String) -> some View {
        HStack(spacing: 5) {
            MiniFace(seed: seed, size: 16)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(name).font(.system(size: 11, weight: .semibold)).lineLimit(1)
            Text("· \(time)").font(.system(size: 11)).foregroundStyle(.secondary)
        }
    }

    private func tagged(_ before: String, _ tag: String, after: String = "", pressed: Bool = false) -> AttributedString {
        var out = AttributedString(before)
        var t = AttributedString(tag)
        t.foregroundColor = Color(uiColor: .systemBlue)
        if pressed { t.backgroundColor = Color(uiColor: .systemBlue).opacity(0.18) }
        out += t
        out += AttributedString(after)
        return out
    }

    /// A channel post as the channel draws it: the words, the eye and count, the time, and the round
    /// share button beside the bubble.
    private func post(_ text: AttributedString, views: String, dark: Bool) -> some View {
        let shape = UnevenRoundedRectangle(topLeadingRadius: 16, bottomLeadingRadius: 5,
                                           bottomTrailingRadius: 16, topTrailingRadius: 16, style: .continuous)
        return HStack(alignment: .bottom, spacing: 6) {
            VStack(alignment: .trailing, spacing: 3) {
                Text(text)
                    .font(.system(size: 13))
                    .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 3) {
                    Image("ic_views").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 11, height: 11)
                    Text(views)
                    Text("9:41")
                }
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(Theme.received(dark), in: shape)
            Image(systemName: "arrowshape.turn.up.right.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Theme.received(dark)))
        }
    }
}
