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
// (`PlayerMiniButton`: the cover faintly behind, play/pause); scrolling UP, or reaching the top,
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
    /// The Chats list was scrolled down: the bar is folded into the round button (`PlayerMiniButton`).
    /// Only ever true while `visible`; the list sets it (`ChatListTableController.trackPlayerFold`).
    private(set) var collapsed = false

    @ObservationIgnored private var roots: Set<UUID> = []
    @ObservationIgnored private var watch: AnyCancellable?

    private init() {
        // `objectWillChange` fires BEFORE the value moves, so the read waits one main-queue turn
        // (the same reason `ChatListTable.watchVoiceBar` does).
        watch = VoiceNotePlayer.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.refresh() } }
        trackOpenChat()
    }

    /// A tab's root page came on screen (`on`) or left it.
    func rootShown(_ id: UUID, _ on: Bool) {
        if on { roots.insert(id) } else { roots.remove(id) }
        refresh()
    }

    func refresh() {
        let v = !roots.isEmpty && VoiceNotePlayer.shared.barVisible
        guard v != visible else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            visible = v
            // Gone and back means the full bar again, not the button.
            if !v { collapsed = false }
        }
    }

    /// The Chats list's scroll direction: down folds the bar into the round button, up (or the top)
    /// opens it. Called on every scroll frame; acts only when the answer changes.
    func listScrolled(collapse: Bool) {
        guard VoiceNoteBar.usesTabAccessory else { return }
        let c = collapse && visible
        guard c != collapsed else { return }
        withAnimation(Self.foldAnimation) { collapsed = c }
    }

    /// About 0.3 s of spring; a short fade with Reduce Motion.
    static var foldAnimation: Animation {
        UIAccessibility.isReduceMotionEnabled
            ? .easeOut(duration: 0.2)
            : .spring(response: 0.3, dampingFraction: 0.86)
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
            let folded = on && foldOnScroll && gate.collapsed && sizeClass == .compact
            content
                // ⛔ THE TAB BAR NEVER SHRINKS (owner 2026-11-21). With nothing playing it never did
                // (`.never` was already the answer then); with the player up only the player folds.
                .tabBarMinimizeBehavior(.never)
                // Folded: the bar steps aside and `PlayerMiniButtonSlot` shows the round button.
                .tabViewBottomAccessory(isEnabled: on && !folded) { PlayerAccessory() }
                // Leaving Chats opens the bar again, so every tab (and the way back) starts full.
                .onChange(of: foldOnScroll) { _, chats in
                    if !chats { gate.listScrolled(collapse: false) }
                }
        } else {
            content
        }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

/// The round button the bar folds into on the Chats tab (owner 2026-11-21). Laid over the Chats tab's
/// content, so its bottom safe area ends at the tab bar's top: the button sits just above the bar's
/// trailing end with a small gap, at the bar's own side inset.
@available(iOS 26.0, *)
struct PlayerMiniButtonSlot: ViewModifier {
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if compiler(>=6.2.3)
    func body(content: Content) -> some View {
        content.overlay(alignment: .bottomTrailing) {
            if #available(iOS 26.2, *) {
                miniButton
            }
        }
    }

    @available(iOS 26.2, *)
    private var miniButton: some View {
        let gate = PlayerBarGate.shared
        return ZStack(alignment: .bottomTrailing) {
            if gate.visible && gate.collapsed && sizeClass == .compact {
                PlayerMiniButton()
                    .padding(.trailing, PlayerMiniButton.sideInset)
                    .padding(.bottom, PlayerMiniButton.gap)
                    // Shrinks toward the trailing end; only fades with Reduce Motion.
                    .transition(reduceMotion
                                ? AnyTransition.opacity
                                : AnyTransition.scale(scale: 0.4, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        // Never ride up on the keyboard (search); the tab bar does not either.
        .ignoresSafeArea(.keyboard)
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
}

/// The folded player: a round liquid-glass button, the song's cover faint behind a play/pause glyph.
/// A tap plays or pauses, as the bar's own button does; scrolling up brings the bar back.
@available(iOS 26.0, *)
struct PlayerMiniButton: View {
    @ObservedObject private var engine = VoiceNotePlayer.shared

    static let size: CGFloat = 56
    /// The tab bar's (and the accessory's) side inset on iPhone.
    static let sideInset: CGFloat = 20
    /// The gap between the button and the tab bar's top.
    static let gap: CGFloat = 8

    var body: some View {
        Button {
            engine.playing ? engine.pause() : engine.resume()
        } label: {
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
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel(engine.playing ? "Pause" : "Play")
    }
}

/// What sits inside the accessory's glass. The glass itself is the system's, so nothing here draws one.
@available(iOS 26.0, *)
struct PlayerAccessory: View {
    @ObservedObject private var engine = VoiceNotePlayer.shared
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
