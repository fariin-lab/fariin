import SwiftUI
import UIKit

/// THE CHANNEL PAGE'S NEWS BAR (newsfeed SPEC 8.8, owner-only). Drawn in place of today's bar by
/// `ChannelFollowerBar` (a followed page) and by `PublicJoinBar` (a channel's guest page, the main road
/// in from For you and search) when `takesOver` says so; with News off both draw today's bar.
/// ⛔ THREE BUTTONS (owner 2026-12-03, `ChannelViewerBar`): left round "add chat", centre capsule,
/// right round Search.
///   • Not following: ONLY the wide centre "Follow" (owner 2026-12-03: "I'm not following the
///     channel yet, so why are you showing me Add to News?"; build 1304: no side buttons yet), a
///     normal follow into Chats.
///   • News-only: centre Mute / Unmute; left Add to Chats (`ChannelService.follow`, lands muted with
///     no unread backlog), held: Add to Chats / Remove from News.
///   • Following (or a member): centre Mute / Unmute (tap; hold for the timed choices); left the
///     chat's menu: Archive / Unarchive, and for followers Move to News (demote) / Remove from Chats
///     (`LeaveGroupUndo`, 5 s Undo, page stays). While that removal waits the bar is the wide
///     "Follow" alone again: a tap takes the removal back.
/// State: `NewsBarState` (pure; its `.addToNews` label is drawn as "Follow"). No haptic on a change
/// (owner 2026-10-31).
struct NewsChannelBar: View {
    let cid: String
    let title: String
    /// A public channel opened without an invite and needing no approval.
    let canAddToNews: Bool
    let banned: Bool
    let member: Bool
    /// The guest page: Add to Chats turns it into the follower's chat (the Follow button's hand-over).
    var onJoinedChats: (() -> Void)? = nil
    /// The right round button: the chat's search. Nil = drawn faded (posts not readable here).
    var onSearch: (() -> Void)? = nil

    @State private var follows = ChannelFollows.shared
    @State private var undo = LeaveGroupUndo.shared
    @State private var state = NewsBarState()
    @State private var pressed = false
    /// Bumped when a menu opens out of the island (it settles its motion first, ANIMATIONS 17.11).
    @State private var settle = 0

    /// What the listeners say about `cid` now.
    @MainActor static func facts(cid: String, canAddToNews: Bool, banned: Bool, member: Bool) -> NewsBarFacts {
        let follows = ChannelFollows.shared
        let entry = follows.allIncludingNews[cid]
        let follow: NewsBarFacts.Follow
        if member { follow = .member }
        else if let entry { follow = entry.news ? .newsOnly : .chats }
        else if follows.justFollowed.contains(cid) { follow = .chats }
        else { follow = .none }
        return NewsBarFacts(follow: follow, canAddToNews: canAddToNews, banned: banned,
                            muted: follows.entry(cid)?.isMuted ?? false, archived: entry?.archived ?? false,
                            removingFromChats: LeaveGroupUndo.shared.newsUnfollowing.contains(cid))
    }

    /// News is on for me and this channel is a News case (not today's private / banned / approval bar).
    @MainActor static func takesOver(cid: String, canAddToNews: Bool, banned: Bool, member: Bool) -> Bool {
        guard NewsFeature.isOn else { return false }
        return NewsBarState.truth(facts(cid: cid, canAddToNews: canAddToNews, banned: banned, member: member)) != .legacy
    }

    private var facts: NewsBarFacts {
        _ = follows.muteTick
        _ = undo.newsUnfollowing
        return Self.facts(cid: cid, canAddToNews: canAddToNews, banned: banned, member: member)
    }

    var body: some View {
        let f = facts
        let label = state.label(f)
        // Owner 2026-12-03 (build 1304): not following yet = only the wide Follow capsule. The
        // "add chat" and Search round buttons arrive once they follow.
        let sides = label != .addToNews
        HStack(spacing: ChannelViewerBar.spacing) {
            if sides { leftButton(label, f).transition(.scale(scale: 0.6).combined(with: .opacity)) }
            NewsChannelIsland(text: centreText(label, f), filled: label.filled, pressed: pressed, settle: settle)
                .overlay { control(label, f) }
                .frame(maxWidth: .infinity)
            if sides { ChannelBarSearchButton(action: onSearch).transition(.scale(scale: 0.6).combined(with: .opacity)) }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: sides)
        // Owner 2026-12-03 late: the side gaps equal the gap under the bar. `systemBarChrome` sets
        // both from the device's bottom inset; an extra 16 here made the sides about 45 pt.
        .frame(maxWidth: .infinity)
        .systemBarChrome()
        .onChange(of: f) { _, next in state.observe(next, now: Date()) }
        // The press style's Button leaves with the label it drew (a tap on "+ Add to News" swaps it
        // for a Menu at once), so its release never arrives: let go of the scale here.
        .onChange(of: label) { _, _ in pressed = false }
        .task(id: state.nextDeadline) {
            // The listener never agreed: show its truth once the 5 s wait is over.
            guard let at = state.nextDeadline else { return }
            let wait = max(0, at.timeIntervalSinceNow) + 0.05
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled else { return }
            state.observe(facts, now: Date())
        }
    }

    // MARK: The control over the island

    /// A clear, tappable capsule the size of the island.
    private var hitArea: some View {
        Capsule().fill(Color.white.opacity(0.001)).contentShape(Capsule())
    }

    /// The centre's words: "Follow" while not following (never "+ Add to News", owner 2026-12-03),
    /// then the mute state, as the official channel's capsule.
    private func centreText(_ label: NewsBarLabel, _ f: NewsBarFacts) -> String {
        switch label {
        case .addToNews: return "Follow"
        case .addedToNews, .addedToChats: return f.muted ? "Unmute" : "Mute"
        case .legacy: return ""
        }
    }

    @ViewBuilder private func control(_ label: NewsBarLabel, _ f: NewsBarFacts) -> some View {
        switch label {
        case .addToNews:
            Button { follow(f) } label: { hitArea }
                .buttonStyle(NewsIslandPressStyle { pressed = $0 })
                .disabled(state.isBusy)
                .accessibilityLabel("Follow")
        case .addedToNews, .addedToChats:
            // A tap mutes or unmutes; press and hold for the timed choices (`ChannelFollowerBar`'s).
            Menu { muteMenu(f) } label: { hitArea } primaryAction: {
                mute(f.muted ? 0 : ChatService.muteUntil(nil))
            }
            // The menu opens out of the island: it presses like the button (17.5 / 17.6) and the
            // island settles first (17.11).
            .menuStyle(.button)
            .buttonStyle(NewsIslandPressStyle { menuPress($0) })
            // While a request runs taps do nothing: say so (VoiceOver reads them dimmed).
            .disabled(state.isBusy)
            .accessibilityLabel(f.muted ? "Unmute channel" : "Mute channel")
        case .legacy:
            EmptyView()
        }
    }

    /// The left round button: "add chat" until the channel is in Chats, then the chat's choices.
    @ViewBuilder private func leftButton(_ label: NewsBarLabel, _ f: NewsBarFacts) -> some View {
        switch label {
        case .addToNews, .legacy:
            Button { addToChats() } label: { ChannelViewerBar.round(asset: ChannelViewerBar.addIcon) }
                .buttonStyle(.plain)
                .disabled(state.isBusy)
                .accessibilityLabel("Add to Chats")
        case .addedToNews:
            Menu {
                Button("Add to Chats") { addToChats() }
                Button("Remove from News", role: .destructive) { removeFromNews() }
            } label: {
                ChannelViewerBar.round(asset: ChannelViewerBar.addIcon)
            } primaryAction: {
                addToChats()
            }
            .disabled(state.isBusy)
            .accessibilityLabel("Add to Chats")
            .accessibilityHint("Press and hold for more choices")
        case .addedToChats:
            Menu { chatsMenu(f) } label: { ChannelViewerBar.round(asset: ChannelViewerBar.chatIcon) }
                .disabled(state.isBusy)
                .accessibilityLabel("Chat options")
        }
    }

    /// A menu's press: the island scales, and on the way down (a menu opens on touch-down) it
    /// finishes any running roll or paint so the menu grows out of the settled capsule.
    private func menuPress(_ down: Bool) {
        pressed = down
        if down { settle &+= 1 }
    }

    @ViewBuilder private func muteMenu(_ f: NewsBarFacts) -> some View {
        if f.muted {
            Button("Unmute") { mute(0) }
        } else {
            // Today's timed durations (the follower bar's and the channel page's).
            Section("Mute for…") {
                Button("1 hour") { mute(ChatService.muteUntil(1)) }
                Button("8 hours") { mute(ChatService.muteUntil(8)) }
                Button("1 day") { mute(ChatService.muteUntil(24)) }
                Button("1 week") { mute(ChatService.muteUntil(168)) }
            }
            Button("Mute Forever") { mute(ChatService.muteUntil(nil)) }
        }
    }

    @ViewBuilder private func chatsMenu(_ f: NewsBarFacts) -> some View {
        Button(f.archived ? "Unarchive" : "Archive") { archive(!f.archived) }
        if f.follow == .chats {
            Button("Move to News") { moveToNews() }
            Button("Remove from Chats", role: .destructive) { removeFromChats() }
        }
    }

    // MARK: Actions

    /// Follow (centre) while not following: a follow into News only (owner 2026-12-03).
    private func follow(_ f: NewsBarFacts) {
        pressed = false
        // "Remove from Chats" still inside its 5 s: take it back, the channel stays in Chats.
        if undo.newsUnfollowWaiting(cid) { undo.undo(); return }
        // Its unfollow is already on the way: wait for it (the bar stays "Follow").
        guard !f.removingFromChats else { return }
        // ⛔ OWNER 2026-12-03 (build 1304, "when I follow, add to chat happens automatically"):
        // Follow puts the channel in News only. Chats is the separate "add chat" button that shows
        // after the follow.
        followInNews()
    }

    private func followInNews() {
        guard NetworkState.shared.isOnline else { Self.say(NewsError(reason: .network).barWords); return }
        run(.addNews, done: "Following") { _ = try await NewsChannelNews.shared.addToNews(cid: cid) }
    }

    private func moveToNews() {
        run(.demote, done: "Moved to News") { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: true) }
    }

    private func removeFromNews() {
        run(.removeNews, done: "Removed from News") { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: false) }
    }

    private func addToChats() {
        guard NetworkState.shared.isOnline else { Self.say(NewsError(reason: .network).barWords); return }
        let handOver = onJoinedChats
        run(.addChats, done: "Added to Chats", failWords: { $0.localizedDescription }) {
            let status = try await ChannelService.follow(cid: cid)
            guard status != "requested" else { throw NewsBarRequested() }
            handOver?()
        }
    }

    private func removeFromChats() {
        undo.start(cid: cid, title: title, kind: .newsUnfollow)
    }

    private func mute(_ until: Double) {
        let on = until > Date().timeIntervalSince1970 * 1000
        let id = cid
        // A follow, in Chats or in News only: my own users/{me}/channels entry, as `ChatService.setMute`
        // writes for a followed channel. That one cannot see a News-only follow (not a chat row) and
        // would write the channel's own document instead. "Forever" is kept as 0 = no end.
        if follows.allIncludingNews[id] != nil {
            let always = until > Date().timeIntervalSince1970 * 1000 + 3600 * 24 * 365 * 5 * 1000
            ChannelService.setMuted(cid: id, on, until: always ? 0 : until)
            Self.say(on ? "Notifications off" : "Notifications on")
            return
        }
        // Follow answered but my entry has not arrived yet (the bar already reads Mute): nothing to
        // write. The chat path would put my mute on the channel's own document, which is not mine.
        guard member else { Self.say("One moment, try again."); return }
        // The toast after the write says yes, not before.
        Task { @MainActor in
            if await ChatService.setMute(id, until: until) { Self.say(on ? "Notifications off" : "Notifications on") }
            else { Self.say("Couldn't change that. Try again.") }
        }
    }

    private func archive(_ on: Bool) {
        let id = cid
        Task { @MainActor in
            if await ChatService.setArchived(id, on) { Self.say(on ? "Archived" : "Unarchived") }
            else { Self.say("Couldn't change that. Try again.") }
        }
    }

    /// The outcome's toast, also spoken: the island is hidden from VoiceOver, so nothing else says it.
    /// Drawn with News's one toast (NewsUndoToast, ANIMATIONS 18.1), lifted over the bar; it
    /// announces itself to VoiceOver.
    @MainActor static func say(_ words: String) {
        guard let window = AppWindow.keyWindow else {
            UIAccessibility.post(notification: .announcement, argument: words)
            return
        }
        NewsUndoToast.show(in: window, text: words, duration: 2.5, lift: 62)
    }

    /// One request through the state machine: ignored while another runs; the toast says the outcome.
    private func run(_ intent: NewsBarIntent, done: String,
                     failWords: @escaping (Error) -> String = { NewsError(channelError: $0).barWords },
                     _ work: @escaping @MainActor () async throws -> Void) {
        guard state.begin(intent, now: Date()) else { return }
        Task { @MainActor in
            do {
                try await work()
                state.answered(ok: true, facts: facts, now: Date())
                Self.say(done)
            } catch is NewsBarRequested {
                state.answered(ok: false, facts: facts, now: Date())
                Self.say(ChannelFollowerBar.requestSent)
            } catch {
                state.answered(ok: false, facts: facts, now: Date())
                Self.say(failWords(error))
            }
        }
    }
}

/// Add to Chats only filed a join request (a channel that turned approval-only meanwhile).
private struct NewsBarRequested: Error {}

/// Reports the press so the island under the Button scales (ANIMATIONS 17.5/17.6).
private struct NewsIslandPressStyle: ButtonStyle {
    let onPress: (Bool) -> Void

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, down in onPress(down) }
    }
}
