import SwiftUI

/// THE CHANNEL PAGE'S NEWS BAR (newsfeed SPEC 8.8, owner-only). Drawn in place of today's bar by
/// `ChannelFollowerBar` (a followed page) and by `PublicJoinBar` (a channel's guest page, the main road
/// in from For you and search) when `takesOver` says so; with News off both draw exactly today's bar.
///   • Not following a public channel: "+ Add to News" (`setChannelNews` on). The guest page stays the
///     guest page: a News-only follow is not a chat.
///   • News-only: "Added to News ›" -> Add to Chats (`ChannelService.follow`, lands muted with no unread
///     backlog) / Remove from News.
///   • Following (or a member): "Added to Chats ›" -> Mute for… / Unmute, Archive / Unarchive, and for
///     followers Move to News (demote) / Remove from Chats (`LeaveGroupUndo`, 5 s Undo, page stays).
///     While that removal waits, the bar says "+ Add to News": a tap takes the removal back and demotes.
/// State: `NewsBarState` (pure). No haptic on a change (owner 2026-10-31).
struct NewsChannelBar: View {
    let cid: String
    let title: String
    /// A public channel opened without an invite and needing no approval.
    let canAddToNews: Bool
    let banned: Bool
    let member: Bool
    /// The guest page: Add to Chats turns it into the follower's chat (the Follow button's hand-over).
    var onJoinedChats: (() -> Void)? = nil

    @State private var follows = ChannelFollows.shared
    @State private var undo = LeaveGroupUndo.shared
    @State private var state = NewsBarState()
    @State private var pressed = false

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
        VStack(spacing: 8) {
            NewsChannelIsland(text: label.text, filled: label.filled, pressed: pressed)
                .overlay { control(label, f) }
                .padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity)
        .systemBarChrome()
        .onChange(of: f) { _, next in state.observe(next, now: Date()) }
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

    @ViewBuilder private func control(_ label: NewsBarLabel, _ f: NewsBarFacts) -> some View {
        switch label {
        case .addToNews:
            Button { addToNews(f) } label: { hitArea }
                .buttonStyle(NewsIslandPressStyle { pressed = $0 })
                .accessibilityLabel("Add to News")
        case .addedToNews:
            Menu {
                Button("Add to Chats") { addToChats() }
                Button("Remove from News", role: .destructive) { removeFromNews() }
            } label: { hitArea }
            .accessibilityLabel("Added to News")
        case .addedToChats:
            Menu { chatsMenu(f) } label: { hitArea }
                .accessibilityLabel("Added to Chats")
        case .legacy:
            EmptyView()
        }
    }

    @ViewBuilder private func chatsMenu(_ f: NewsBarFacts) -> some View {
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
        Button(f.archived ? "Unarchive" : "Archive") { archive(!f.archived) }
        if f.follow == .chats {
            Button("Move to News") { moveToNews() }
            Button("Remove from Chats", role: .destructive) { removeFromChats() }
        }
    }

    // MARK: Actions

    private func addToNews(_ f: NewsBarFacts) {
        // "Remove from Chats" still inside its 5 s: take it back and move the channel to News instead.
        if undo.newsUnfollowWaiting(cid) {
            undo.undo()
            run(.demote, done: "Moved to News") { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: true) }
            return
        }
        // Its unfollow is already on the way: wait for it (the bar stays "+ Add to News").
        guard !f.removingFromChats else { return }
        let words = f.follow == .chats ? "Moved to News" : "Added to News"
        run(.addNews, done: words) { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: true) }
    }

    private func moveToNews() {
        run(.demote, done: "Moved to News") { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: true) }
    }

    private func removeFromNews() {
        run(.removeNews, done: "Removed from News") { _ = try await NewsChannelNews.shared.setNews(cid: cid, on: false) }
    }

    private func addToChats() {
        guard NetworkState.shared.isOnline else { ToastNotice.show(NewsError(reason: .network).barWords); return }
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
        Task { _ = await ChatService.setMute(id, until: until) }
        ToastNotice.show(on ? "Notifications off" : "Notifications on")
    }

    private func archive(_ on: Bool) {
        let id = cid
        Task { _ = await ChatService.setArchived(id, on) }
        ToastNotice.show(on ? "Archived" : "Unarchived")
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
                ToastNotice.show(done)
            } catch is NewsBarRequested {
                state.answered(ok: false, facts: facts, now: Date())
                ToastNotice.show(ChannelFollowerBar.requestSent)
            } catch {
                state.answered(ok: false, facts: facts, now: Date())
                ToastNotice.show(failWords(error))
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
