import SwiftUI
import Combine
import Observation

// ⛔ THE PLAYER LIVES IN THE TAB BAR NOW — owner's approved design, 2026-11-21 (mocks M1 and M2).
//
// M1, the list at rest: a full glass bar just above the tab bar. Cover (the song's art, else the
// sender's face for a voice note), title, a second line (the artist, or "Voice message · <sender>"),
// the speed for a voice note, pause/play, and Next only when something is queued. No ✕ any more:
// swiping the bar down stops it. A tap does what the old bar's tap did: back to the message.
//
// ⛔ M2 REPLACED — owner 2026-11-21, with a screenshot: "keep the bottom bar visible, make only the
// music bar shrink to a button when I scroll Chats". The tab bar never shrinks now. Scrolling the
// chat list DOWN folds the player into one round glass button above the tab bar's trailing end
// (`PlayerFoldView`: the cover faintly behind, play/pause); scrolling UP, or reaching the top,
// brings the full bar back. The system accessory cannot become a circle, so while folded it is
// switched off and our own button stands in (`PlayerBarGate.collapsed`, fed by `ChatListTable`).
//
// `tabViewBottomAccessory(isEnabled:)` is the system's and draws the bar's glass.
//
// ⚠️ iOS 26.2 AND NEWER ONLY, built with Xcode 26.2 or newer. The form that can be switched off
// (`isEnabled:`) came after 26.0, and on 26.1 it is reported to lag and to leave an empty glass gap
// when turned off. Anything older keeps the floating `VoiceNoteBar` exactly as before; see
// `VoiceNoteBar.usesTabAccessory`, the one switch both paths read.

/// Whether the player bar should be up as the tab bar's accessory right now.
///
/// ⚠️ ONLY ONE BOOL IS OBSERVED HERE, ON PURPOSE. The engine publishes its progress twenty times a
/// second while playing; if `MainShell` watched the engine itself, the whole tab view would be
/// re-evaluated at that rate. This keeps the answer and changes only when the answer does.
///
/// ⚠️ AND IT NEEDS A TAB ROOT ON SCREEN. The system keeps an accessory up on pushed pages too, even
/// ones that hide the tab bar (a chat, the full-screen profile photo). The old bar sat on each tab's
/// root page and nowhere else, so each root reports itself (`voiceNoteBarSlot`) and the accessory
/// follows that: a chat pushed over the list takes it away, coming back brings it back.
@MainActor @Observable
final class PlayerBarGate {
    static let shared = PlayerBarGate()

    private(set) var visible = false
    /// The Chats list was scrolled down: the bar is folded into the round button. Only ever true
    /// while `visible`; the list sets it (`ChatListTableController.trackPlayerFold`). It is the
    /// shape's target: `PlayerFoldView` springs between the bar's frame and the circle on it.
    private(set) var collapsed = false
    /// The system accessory is switched off: folded, or our drawn copy is still between the two.
    private(set) var accessoryOff = false
    /// Our drawn copy of the bar (`PlayerFoldView`) is on screen. It is the round button while
    /// folded and the one shape that shrinks and grows between bar and button, so the eye follows
    /// one thing instead of a bar vanishing and a circle popping in (owner 2026-11-22: "smooth").
    private(set) var ghost = false
    /// Where the system bar last stood, in window points (`PlayerAccessory` reports it). Not
    /// observed: it is read when the fold starts, never redrawn on its own.
    @ObservationIgnored var barFrame: CGRect = .zero

    @ObservationIgnored private var roots: Set<UUID> = []
    /// Roots that came on screen under a finger-driven Back swipe: they count once the pop lands.
    @ObservationIgnored private var held: Set<UUID> = []
    @ObservationIgnored private var watch: AnyCancellable?
    /// What the list last asked for, and a counter that lets a newer ask cancel an older one's
    /// delayed steps.
    @ObservationIgnored private var foldTarget = false
    @ObservationIgnored private var foldStep = 0

    private init() {
        // `objectWillChange` fires BEFORE the value moves, so the read waits one main-queue turn
        // (the same reason `ChatListTable.watchVoiceBar` does).
        watch = VoiceNotePlayer.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        trackOpenChat()
    }

    /// A tab's root page came on screen (`on`) or left it.
    ///
    /// ⛔ NOT UNDER A BACK SWIPE (owner 2026-11-22, two screenshots): the root appears as the swipe
    /// starts, but the tab bar comes back only when the pop lands (the Chats stack hides it while
    /// its path is not empty), so the bar floated alone at the bottom with no tab bar under it. A
    /// root revealed by a finger-driven pop is held until the pop finishes and both arrive together;
    /// a cancelled swipe takes the root away again, so the chat keeps both hidden.
    func rootShown(_ id: UUID, _ on: Bool) {
        if on {
            roots.insert(id)
            if let pop = Self.interactiveTransition() {
                held.insert(id)
                _ = pop.animate(alongsideTransition: nil) { ctx in
                    let cancelled = ctx.isCancelled
                    MainActor.assumeIsolated {
                        let gate = PlayerBarGate.shared
                        gate.held.remove(id)
                        // Swiped back into the chat: this root is off screen again.
                        if cancelled { gate.roots.remove(id) }
                        gate.refresh()
                    }
                }
            }
        } else {
            roots.remove(id)
            held.remove(id)
        }
        refresh()
    }

    func refresh() {
        let v = !roots.subtracting(held).isEmpty && VoiceNotePlayer.shared.barVisible
        guard v != visible else { return }
        // Gone and back means the full bar again, not the button.
        if !v { resetFold() }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            visible = v
        }
    }

    /// The Chats list's scroll direction: down folds the bar into the round button, up (or the top)
    /// opens it. Acts only when the answer changes.
    ///
    /// Fold: our copy takes the bar's exact frame in the same frame the system bar goes, then
    /// springs into the circle at the bar's trailing end. Unfold: the circle springs back to the
    /// bar's frame, the system bar comes back under it, and the copy fades off it. Reduce Motion:
    /// a cross-fade only.
    func listScrolled(collapse: Bool) {
        guard VoiceNoteBar.usesTabAccessory else { return }
        let c = collapse && visible
        guard c != foldTarget else { return }
        foldTarget = c
        foldStep &+= 1
        let step = foldStep
        if UIAccessibility.isReduceMotionEnabled {
            withAnimation(.easeOut(duration: 0.2)) {
                collapsed = c
                accessoryOff = c
                ghost = c
            }
            return
        }
        if c {
            Self.instantly {
                ghost = true
                accessoryOff = true
            }
            // One frame at the bar's size first, so the spring starts from the bar, not the circle.
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(20))
                let gate = PlayerBarGate.shared
                guard gate.foldStep == step else { return }
                withAnimation(Self.foldSpring) { gate.collapsed = true }
            }
        } else {
            withAnimation(Self.foldSpring) { collapsed = false }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(Self.foldMillis))
                let gate = PlayerBarGate.shared
                guard gate.foldStep == step else { return }
                Self.instantly { gate.accessoryOff = false }
                // The system bar lands under the copy; the copy leaves once it is drawn.
                try? await Task.sleep(for: .milliseconds(220))
                guard gate.foldStep == step else { return }
                withAnimation(.easeOut(duration: 0.15)) { gate.ghost = false }
            }
        }
    }

    /// Back to the plain bar at once, with no motion: the player went away, or the user left Chats
    /// (every other tab, and the way back, starts with the full bar).
    func resetFold() {
        foldStep &+= 1
        foldTarget = false
        guard collapsed || accessoryOff || ghost else { return }
        Self.instantly {
            collapsed = false
            accessoryOff = false
            ghost = false
        }
    }

    /// About 0.4 s, critically damped: no bounce past the target.
    static let foldSpring = Animation.spring(response: 0.4, dampingFraction: 1)
    /// How long `foldSpring` takes to settle, near enough.
    static let foldMillis = 400

    private static func instantly(_ change: () -> Void) {
        var t = Transaction(animation: nil)
        t.disablesAnimations = true
        withTransaction(t, change)
    }

    /// The finger-driven Back swipe in progress, if any, on any navigation stack in the key window.
    private static func interactiveTransition() -> UIViewControllerTransitionCoordinator? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let root = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController else {
            return nil
        }
        func find(_ vc: UIViewController) -> UIViewControllerTransitionCoordinator? {
            if let nav = vc as? UINavigationController, let c = nav.transitionCoordinator, c.isInteractive {
                return c
            }
            for child in vc.children {
                if let c = find(child) { return c }
            }
            return nil
        }
        return find(root)
    }

    /// `barVisible` also reads which chat is open, and a paused note publishes nothing when you walk
    /// out of its chat. So the open chat is watched as well.
    private func trackOpenChat() {
        withObservationTracking {
            _ = AppRouter.shared.activeChatId
        } onChange: {
            // One-shot tracking: re-arm first. The gate is app-long (`shared`), so no weak hop.
            Task { @MainActor in
                PlayerBarGate.shared.trackOpenChat()
                PlayerBarGate.shared.refresh()
            }
        }
    }
}

/// Marks a tab's root page for `PlayerBarGate` while it is on screen and `showing`.
struct PlayerBarRootMarker: ViewModifier {
    let showing: Bool
    @State private var id = UUID()
    @State private var onScreen = false

    func body(content: Content) -> some View {
        content
            .onAppear {
                onScreen = true
                PlayerBarGate.shared.rootShown(id, showing)
            }
            .onDisappear {
                onScreen = false
                PlayerBarGate.shared.rootShown(id, false)
            }
            .onChange(of: showing) { _, s in
                PlayerBarGate.shared.rootShown(id, onScreen && s)
            }
    }
}

/// Puts the player into the tab bar, on the tab view itself (`MainShell.modernTabView`).
/// `foldOnScroll` is true on the Chats tab: only the chat list folds the bar into the round button.
@available(iOS 26.0, *)
struct PlayerTabAccessory: ViewModifier {
    var foldOnScroll: Bool
    @Environment(\.horizontalSizeClass) private var sizeClass

    #if compiler(>=6.2.3)
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.2, *) {
            let gate = PlayerBarGate.shared
            let on = gate.visible
            let folded = on && foldOnScroll && gate.accessoryOff && sizeClass == .compact
            content
                // ⛔ THE TAB BAR NEVER SHRINKS (owner 2026-11-21). With nothing playing it never did
                // (`.never` was already the answer then); with the player up only the player folds.
                .tabBarMinimizeBehavior(.never)
                // Folded (or between bar and button): the system bar steps aside and our copy in
                // `PlayerMiniButtonSlot` stands exactly where it was.
                .tabViewBottomAccessory(isEnabled: on && !folded) { PlayerAccessory() }
                // Leaving Chats opens the bar again at once, so every tab (and the way back) starts full.
                .onChange(of: foldOnScroll) { _, chats in
                    if !chats { gate.resetFold() }
                }
        } else {
            content
        }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

/// The folded player on the Chats tab (owner 2026-11-21), and the motion between bar and button
/// (owner 2026-11-22: "add good animation making smooth"). Laid over the Chats tab's whole page.
///
/// The system bar cannot become a circle, so while it is off our own copy (`PlayerFoldView`) stands
/// on its exact frame (measured in window points, `PlayerBarGate.barFrame`) and springs into a 56 pt
/// circle at the bar's trailing end, bottom edges level; the reverse on the way back. If the bar was
/// never measured (or the screen turned since), the circle sits at the old place and only grows in.
@available(iOS 26.0, *)
struct PlayerMiniButtonSlot: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The tab page's frame in window points, to place the copy on the bar's window frame.
    @State private var page: CGRect = .zero

    #if compiler(>=6.2.3)
    func body(content: Content) -> some View {
        content.overlay {
            if #available(iOS 26.2, *) {
                fold
            }
        }
    }

    @available(iOS 26.2, *)
    private var fold: some View {
        let gate = PlayerBarGate.shared
        let on = gate.visible && gate.ghost && sizeClass == .compact
        let bar = Self.localBar(gate.barFrame, in: page)
        return ZStack {
            if on, let bar {
                PlayerFoldView(bar: bar, folded: gate.collapsed)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            WindowFrameProbe { f in if f != page { page = f } }
        }
        // The whole page, so its corner is the page's window corner (and never moved by the keyboard).
        .ignoresSafeArea()
        .overlay(alignment: .bottomTrailing) {
            // No measured bar: the old placement, just above the tab bar's trailing end.
            ZStack {
                if on, bar == nil, gate.collapsed {
                    PlayerFoldView(bar: nil, folded: true)
                        .padding(.trailing, PlayerFoldView.sideInset)
                        .padding(.bottom, PlayerFoldView.gap)
                        .transition(reduceMotion
                                    ? AnyTransition.opacity
                                    : AnyTransition.scale(scale: 0.4, anchor: .bottomTrailing).combined(with: .opacity))
                }
            }
            .ignoresSafeArea(.keyboard)
        }
    }

    /// The bar's window frame in the page's own points, or nil when it does not fit this page now.
    static func localBar(_ f: CGRect, in page: CGRect) -> CGRect? {
        guard page.width > 0, f.width > 100, f.height > 20, f.height < 90 else { return nil }
        let r = f.offsetBy(dx: -page.minX, dy: -page.minY)
        guard r.minX >= -1, r.maxX <= page.width + 1, r.maxY <= page.height + 1,
              r.minY > page.height / 2 else { return nil }
        return r
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

/// One glass shape that is the bar at `bar`'s frame and the round button when `folded`: the frame
/// springs from one to the other anchored on the bar's trailing bottom corner, the bar's own face
/// fading out as the button's (cover faint behind play/pause) fades in. A tap plays or pauses,
/// only while it is the button; scrolling up brings the bar back. `bar` nil: just the button.
@available(iOS 26.0, *)
struct PlayerFoldView: View {
    let bar: CGRect?
    let folded: Bool
    @ObservedObject private var engine = VoiceNotePlayer.shared

    init(bar: CGRect?, folded: Bool) {
        self.bar = bar
        self.folded = folded
    }

    static let size: CGFloat = 56
    /// The tab bar's (and the accessory's) side inset on iPhone.
    static let sideInset: CGFloat = 20
    /// The gap between the button and the tab bar's top.
    static let gap: CGFloat = 8

    var body: some View {
        if let bar {
            let w = folded ? Self.size : bar.width
            let h = folded ? Self.size : bar.height
            button {
                ZStack(alignment: .trailing) {
                    // The bar's own face, at the bar's size, cropped from the left as the glass shrinks.
                    PlayerAccessory(reportsFrame: false)
                        .frame(width: bar.width, height: bar.height)
                        .opacity(folded ? 0 : 1)
                        .allowsHitTesting(false)
                    face.opacity(folded ? 1 : 0)
                }
                .frame(width: w, height: h, alignment: .trailing)
                .clipShape(Capsule())
                .contentShape(Capsule())
            }
            .allowsHitTesting(folded)
            .position(x: bar.maxX - w / 2, y: bar.maxY - h / 2)
        } else {
            button {
                face.contentShape(Circle())
            }
        }
    }

    private func button<Label: View>(@ViewBuilder _ label: () -> Label) -> some View {
        Button {
            engine.playing ? engine.pause() : engine.resume()
        } label: {
            label()
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Capsule())
        .accessibilityLabel(engine.playing ? "Pause" : "Play")
    }

    /// The button's face: the song's cover faint behind a play/pause glyph.
    private var face: some View {
        ZStack {
            if engine.isMusic, let art = engine.musicCover {
                Image(uiImage: art)
                    .resizable()
                    .scaledToFill()
                    .frame(width: Self.size, height: Self.size)
                    .clipShape(Circle())
                    .opacity(0.3)
                    .id(ObjectIdentifier(art))
                    .transition(.opacity)
            }
            Image(systemName: engine.playing ? "pause.fill" : "play.fill")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: Self.size, height: Self.size)
        .animation(.easeOut(duration: 0.2), value: engine.musicCover)
    }
}

/// Reports a view's frame in its window's points. SwiftUI's `.global` is per hosting view, and the
/// tab bar's accessory and the tab page are hosted apart, so the two are compared in UIKit's terms.
/// Takes no touches. Reports after layout, on the next main-queue turn, only when it changed.
struct WindowFrameProbe: UIViewRepresentable {
    let onChange: (CGRect) -> Void

    func makeUIView(context: Context) -> ProbeView {
        let v = ProbeView()
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class ProbeView: UIView {
        var onChange: ((CGRect) -> Void)?
        private var last = CGRect.null

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            guard let window else { return }
            let f = convert(bounds, to: window)
            guard f != last else { return }
            last = f
            let send = onChange
            DispatchQueue.main.async { send?(f) }
        }
    }
}

/// What sits inside the accessory's glass. The glass itself is the system's, so nothing here draws one.
@available(iOS 26.0, *)
struct PlayerAccessory: View {
    /// False for the drawn copy in `PlayerFoldView`: only the real bar says where the bar stands.
    private let reportsFrame: Bool
    @ObservedObject private var engine = VoiceNotePlayer.shared

    init(reportsFrame: Bool = true) {
        self.reportsFrame = reportsFrame
    }
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var width: CGFloat = 0
    /// Which way the current drag goes, decided on its first move: across scrubs, down stops.
    @State private var dragAcross: Bool?
    @State private var pullDown: CGFloat = 0

    /// M2: beside the shrunken tab bar, in the same row.
    private var inline: Bool { placement == .inline }

    var body: some View {
        HStack(spacing: inline ? 8 : 10) {
            cover(inline ? 28 : 36)
            labels
            if !inline, !engine.isMusic { speedButton.transition(pieceTransition) }
            playButton
            if !inline, engine.hasNext { nextButton.transition(pieceTransition) }
        }
        // Next, the speed mark and the artist line come and go with a short spring instead of in one
        // frame (the last song of a playlist starting, a song after a voice note, the tags arriving),
        // and the title column eases to its new place. Keyed to those three facts only, so the 20 Hz
        // progress publishes animate nothing.
        .animation(reduceMotion ? Animation.easeOut(duration: 0.2) : Animation.spring(response: 0.3, dampingFraction: 0.9),
                   value: [engine.hasNext, engine.isMusic, subtitle != nil])
        .padding(.leading, inline ? 8 : 10)
        .padding(.trailing, inline ? 2 : 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Where the bar stands on screen, for the fold's copy to start from (`PlayerBarGate.barFrame`).
        .background {
            if reportsFrame {
                WindowFrameProbe { f in PlayerBarGate.shared.barFrame = f }
            }
        }
        // A thin line along the bottom edge, as the old bar had, so the place in the note shows.
        .overlay(alignment: .bottom) { if !inline { progressLine } }
        .clipShape(Capsule())
        .offset(y: pullDown)
        .opacity(1 - Double(min(pullDown, 60) / 120))
        .contentShape(Rectangle())
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .gesture(drag)
        // TAP THE BODY TO GO BACK TO IT, the old bar's route: the message id first, then the chat,
        // because `pendingChatId` is what MainShell watches (see `VoiceNoteBar`).
        .onTapGesture {
            AppRouter.shared.pendingMessageId = engine.messageId
            AppRouter.shared.pendingChatId = engine.cid
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Pieces

    /// A button appearing in the bar: grows in from 0.8 with a fade, or only fades with Reduce Motion.
    private var pieceTransition: AnyTransition {
        reduceMotion ? AnyTransition.opacity : AnyTransition.opacity.combined(with: .scale(scale: 0.8))
    }

    @ViewBuilder private func cover(_ s: CGFloat) -> some View {
        if engine.isMusic {
            // Round, like the capsule it sits in (owner 2026-11-21: a square cover's corner poked
            // into the bar's curved left end).
            let shape = Circle()
            // The art cross-fades when it loads and when the playlist moves to the next song, rather
            // than replacing the note box in one frame. Each picture is its own identity, so two
            // different covers fade into each other; the bar's first frame animates nothing.
            ZStack {
                if let art = engine.musicCover {
                    Image(uiImage: art)
                        .resizable()
                        .scaledToFill()
                        .frame(width: s, height: s)
                        .clipShape(shape)
                        .id(ObjectIdentifier(art))
                        .transition(.opacity)
                } else {
                    shape
                        .fill(Color.secondary.opacity(0.22))
                        .frame(width: s, height: s)
                        .overlay(
                            Image(systemName: "music.note")
                                .font(.system(size: s * 0.45, weight: .semibold))
                                .foregroundStyle(.secondary)
                        )
                        .transition(.opacity)
                }
            }
            .frame(width: s, height: s)
            .animation(.easeOut(duration: 0.2), value: engine.musicCover)
        } else {
            let who = sender
            // My own note: my initial under my photo, not a "Y" for "You".
            let face = engine.isMine ? (ProfileStore.shared.me?.name ?? who.name) : who.name
            AvatarView(name: face, photoUrl: who.photo, size: s)
                .frame(width: s, height: s)
        }
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: inline ? 14.5 : 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            if !inline, let sub = subtitle {
                Text(sub)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var playButton: some View {
        Button {
            engine.playing ? engine.pause() : engine.resume()
        } label: {
            Image(systemName: engine.playing ? "pause.fill" : "play.fill")
                .font(.system(size: inline ? 16 : 18, weight: .regular))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: inline ? 32 : 36, height: inline ? 32 : 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(engine.playing ? "Pause" : "Play")
    }

    private var nextButton: some View {
        Button {
            engine.skipToNext()
        } label: {
            Image(systemName: "forward.fill")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Next")
    }

    /// The same per-chat speed the bubble's pill cycles (1 → 1.5 → 2 → 0.5). A song always plays at
    /// 1×, so it shows only for a voice note.
    private var speedButton: some View {
        Button {
            engine.cycleRate(cid: engine.cid)
        } label: {
            SpeedMark(text: VoiceNoteBar.rateText(engine.rate(for: engine.cid)))
                .frame(width: 34, height: 36)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Playback speed")
    }

    private var progressLine: some View {
        GeometryReader { geo in
            Rectangle()
                .fill(Color.primary.opacity(0.55))
                .frame(width: max(0, geo.size.width * engine.progress), height: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Gestures

    /// Across: scrub (M1 only), on the engine's own seek, as the old bar did. Down: stop, the ✕'s
    /// job now. Eight points before it counts, so a tap still opens the chat and the buttons tap.
    private var drag: some Gesture {
        DragGesture(minimumDistance: 8)
            .onChanged { v in
                if dragAcross == nil {
                    dragAcross = abs(v.translation.width) > abs(v.translation.height)
                }
                if dragAcross == true {
                    guard !inline, width > 0 else { return }
                    engine.setScrubbing(true)
                    engine.seek(fraction(v.location.x), id: engine.messageId)
                } else {
                    pullDown = max(0, v.translation.height) * 0.5
                }
            }
            .onEnded { v in
                defer { dragAcross = nil }
                if dragAcross == true {
                    guard !inline, width > 0 else { return }
                    engine.seek(fraction(v.location.x), id: engine.messageId)
                    engine.setScrubbing(false)
                    return
                }
                let stop = v.translation.height > 28 || v.predictedEndTranslation.height > 70
                withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { pullDown = 0 }
                if stop { engine.dismiss() }
            }
    }

    private func fraction(_ x: CGFloat) -> Double {
        guard width > 0 else { return 0 }
        return Double(max(0, min(1, x / width)))
    }

    // MARK: - Words

    private var me: String { AuthService.shared.uid ?? "" }

    private var conversation: Conversation? {
        let cid = engine.cid
        return ConversationsRepository.shared.conversations.first { $0.id == cid }
    }

    /// Who sent the open voice note, with their photo.
    private var sender: (name: String, photo: String?) {
        if engine.isMine {
            return ("You", ProfileStore.shared.me?.photoUrl)
        }
        guard let c = conversation else { return (engine.noteTitle, nil) }
        if c.isChannel { return (c.displayName(me), c.displayPhoto(me)) }
        if c.isGroup {
            let a = engine.authorId
            let photo = c.photos[a].flatMap { $0.isEmpty ? nil : $0 }
            return (c.names[a] ?? c.displayName(me), photo)
        }
        return (c.name(for: me), c.photoUrl(for: me))
    }

    private var title: String {
        if engine.isMusic { return engine.noteTitle }
        return conversation?.displayName(me) ?? engine.noteTitle
    }

    /// The artist, or "Voice message · <sender>" ("Voice message" alone in a one-to-one chat with
    /// the other person, where the sender already is the title).
    private var subtitle: String? {
        if engine.isMusic { return engine.musicArtist.isEmpty ? nil : engine.musicArtist }
        let who = sender.name
        return who.isEmpty || who == title ? "Voice message" : "Voice message · \(who)"
    }
}
