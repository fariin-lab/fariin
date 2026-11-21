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
// M2, scrolling DOWN the chat list: the tab bar shrinks to one round button (the tab you are on) and
// the player moves into the same row beside it, cover, title and pause. No search button there (his
// word: "don't show search"). Scrolling up a little restores M1.
//
// Both are the system's own: `tabViewBottomAccessory(isEnabled:)` draws the glass and moves it between
// the two places, `tabBarMinimizeBehavior(.onScrollDown)` shrinks the bar, and this view only reads
// which of the two places it is in (`tabViewBottomAccessoryPlacement`).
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
    /// ⛔ THE TAB BAR NEVER HIDES — owner 2026-11-21, replacing M2. Scrolling the chat list DOWN no
    /// longer shrinks the tab bar; only the player shrinks, to one round glass play/pause button at
    /// the right just above the tab bar (`PlayerMiniButton`). Scrolling up brings the full bar back.
    /// Set by the chat list's scroll (`ChatListTableController.notePlayerScroll`).
    private(set) var compact = false

    func setCompact(_ c: Bool) {
        guard c != compact else { return }
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { compact = c }
    }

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
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { visible = v }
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
/// `minimizeOnScroll` is true on the Chats tab: only the chat list shrinks the bar (M2).
@available(iOS 26.0, *)
struct PlayerTabAccessory: ViewModifier {
    var minimizeOnScroll: Bool

    #if compiler(>=6.2.3)
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.2, *) {
            let on = PlayerBarGate.shared.visible
            // The tab bar always stays (owner 2026-11-21). On the chat list scrolled down, the
            // accessory steps aside for the round button (`PlayerMiniButton`).
            let compact = minimizeOnScroll && PlayerBarGate.shared.compact
            content
                .tabBarMinimizeBehavior(.never)
                .tabViewBottomAccessory(isEnabled: on && !compact) { PlayerAccessory() }
        } else {
            content
        }
    }
    #else
    func body(content: Content) -> some View { content }
    #endif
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

/// The player shrunk on the scrolled chat list (owner 2026-11-21): one round glass play/pause
/// button at the right, just above the tab bar's right end. Put on the Chats tab's page, whose
/// bottom safe area ends at the tab bar. Shown only where the accessory is in use (iOS 26.2+).
struct PlayerMiniButtonSlot: View {
    var body: some View {
        let gate = PlayerBarGate.shared
        if VoiceNoteBar.usesTabAccessory, gate.visible, gate.compact {
            PlayerMiniButton()
                .padding(.trailing, 16)
                .padding(.bottom, 8)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
        }
    }
}

struct PlayerMiniButton: View {
    @ObservedObject private var engine = VoiceNotePlayer.shared

    var body: some View {
        Button {
            engine.playing ? engine.pause() : engine.resume()
        } label: {
            Image(systemName: engine.playing ? "pause.fill" : "play.fill")
                .font(.system(size: 19, weight: .regular))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 50, height: 50)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: Circle())
        .accessibilityLabel(engine.playing ? "Pause" : "Play")
    }
}
