import SwiftUI
import Observation

// ⛔ THE JOIN PAGE OF A PUBLIC GROUP — 2026-10-19 groups v2. Opened from a global search row or a
// fariin.com/<name> link (GroupDirectory.open), presented by the Chats tab. Photo, name, @name,
// member count, description, and Join (or Request to Join when the group approves each person).
// A member never sees it: the chat opens instead. Laid out like the invite link's join sheet.
//
// ⛔ MESSAGES BEFORE JOINING — owner 2026-10-21, with a screenshot: a public group I am not in opens
// as the REAL chat (ThreadView, `guest`): its messages, photo, name and "N members", with a blue Join
// Group bar where the composer goes (`PublicJoinBar`). Joining turns this same screen into the
// normal chat, no navigation away. The rules decide who gets that: a public group sent in the
// clear (`e2ee == false`), history not hidden from newcomers, not ended, me not banned. So the page
// first asks for one message (`GroupDirectory.canPeek`); refused (an old encrypted group, hidden
// history, rules not yet deployed), it stays this page with photo, name, description and Join.

/// A public group opened by someone not in it, handed to ThreadView by reference (ThreadView sits at
/// the stack limit, so it holds one pointer, never the preview struct). `joined` flips once the join
/// is through and the group is in my chat list; the page then shows the member's chat.
@Observable final class PublicGroupGuest {
    /// Replaced by the server's answer when the chat opened on a copy kept on this phone (`load`),
    /// so the open chat's Disable Sharing, Quotes and reactions follow it.
    var preview: PublicGroupPreview
    var joined = false
    /// Whether the rules let me read its messages from outside. When they do not (an older, still
    /// encrypted group, or history hidden from new members) the chat still opens, as the reference
    /// app's does, with "join to see the messages" in place of them (owner 2026-10-23).
    /// A var since 2026-11-30: a public channel's chat is drawn readable before the peek answers
    /// (`PublicGroupSheet.init`), and a no turns THIS chat locked in place (ThreadView stops its
    /// listener), so the screen is never rebuilt for it.
    var readable: Bool
    /// The peek has not answered yet: a locked chat keeps its "join to see" words back until it
    /// does, so a chat that turns out readable never flashes them.
    var awaitingPeek = false
    /// The preview was made on this phone from the tapped card, which did not know the count: the
    /// header shows no count line until the server's preview lands, never a wrong "0 followers".
    var countUnknown = false
    /// The server's no, in its own words ("You're banned from this group."), once the preview or a
    /// join was refused (audit 2026-10-26 item 19). The Join bar then goes grey and says it.
    var refusal: String?
    init(_ preview: PublicGroupPreview, readable: Bool = true) { self.preview = preview; self.readable = readable }
}

struct PublicGroupSheet: View {
    let target: PublicGroupTarget
    /// Pushed onto the Chats stack: the system back button, no X of its own.
    var pushed = false
    /// Over a story (`StoryChatStack`): the chat replaces this page in THAT stack, not on the Chats
    /// tab under the story (owner 2026-11-16).
    var openInStack: ((ChatTarget) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    @State private var preview: PublicGroupPreview?
    @State private var refusedText: String?
    @State private var failedText: String?
    @State private var joining = false
    @State private var requestSent = false
    @State private var joinError: String?
    @State private var contentHeight: CGFloat = 380
    /// Set when the rules let me read the group's messages: the real chat is shown instead.
    @State private var guest: PublicGroupGuest?

    fileprivate static let blue = Color.fariinAction

    /// When the page appeared: a guest chat that arrives later waits for the push to finish.
    @State private var appearedAt = Date()

    /// ⛔ THE GUEST CHAT IS ON THE FIRST FRAME WHEN WE CAN (owner 2026-10-23, 5th report: a Recent
    /// public group "sometimes" landed on the chat list, blank top buttons, no tab bar). A chat row
    /// pushes its ThreadView at once; this page pushed a blank ground and swapped the ThreadView in
    /// from `.task` IN THE MIDDLE OF THE PUSH, so the chat's own navigation item went in during the
    /// transition, and when that lost the race the stack showed the list. Search rows and Recent rows
    /// are warmed (preview + peek), so the chat is built here, before the push begins.
    init(target: PublicGroupTarget, pushed: Bool = false, openInStack: ((ChatTarget) -> Void)? = nil) {
        self.target = target
        self.pushed = pushed
        self.openInStack = openInStack
        _focusMid = State(initialValue: AppRouter.shared.pendingMessageId)
        // Only for a group I am NOT in: a member's page swaps itself for the chat (`openChat`).
        if let p = GroupDirectory.cachedPreview(name: target.name, cid: target.cid), !p.isMember {
            _preview = State(initialValue: p)
            if let readable = GroupDirectory.cachedPeek(p.cid) {
                _guest = State(initialValue: PublicGroupGuest(p, readable: readable))
                if readable { Self.prefetchMedia(p.cid) }
                // A kept no is not final either: `load` asks again and a yes opens the posts in place.
                if !readable { _provisionalGuest = State(initialValue: true) }
            } else {
                // Loading audit 2026-11-17: the preview is known but not yet whether its messages can
                // be read. Its chat with Join at the foot is drawn now, from the cached preview, in
                // place of the skeleton. A public channel is drawn READABLE (2026-11-30): its posts
                // start loading at once and a no from the peek locks this same chat (`lockInPlace`).
                // A group is drawn locked, its words held back, and `load` swaps in the readable chat
                // if the peek says yes.
                let g = PublicGroupGuest(p, readable: p.isChannel)
                g.awaitingPeek = true
                _guest = State(initialValue: g)
                _provisionalGuest = State(initialValue: true)
                if p.isChannel { Self.prefetchMedia(p.cid) }
            }
        } else if let made = Self.provisional(target) {
            // ⛔ THE HEADER AND FOLLOW ON THE FIRST FRAME (owner 2026-11-30, his video: a quote card
            // opened ~3 s of grey skeleton with no name, photo or count and a blank grey pill, then
            // everything landed in one frame). Nothing was kept for this channel, but the card that
            // was tapped knows its name, photo and often its count (`PublicGroupTarget`). The real
            // chat is drawn from that now, as the reference app does: header, count and a live
            // Follow bar at once, the posts loading behind; nothing in the chrome waits for them.
            // The server's preview replaces the card's data in place (`load`).
            let p = made.preview
            _preview = State(initialValue: p)
            let g = PublicGroupGuest(p, readable: p.isChannel)
            g.awaitingPeek = true
            g.countUnknown = !made.countKnown
            _guest = State(initialValue: g)
            _provisionalGuest = State(initialValue: true)
            if p.isChannel { Self.prefetchMedia(p.cid) }
        }
    }

    /// The tapped card's own data as a preview (see `PublicGroupTarget`), for the first frame when
    /// no copy is kept. Nil when the card did not say what it is or what it is called: the page then
    /// waits for the server as before. Sharing is held off (no Forward, no Save) until the server's
    /// switches land, so a channel with Disable Sharing never offers them for that second.
    @MainActor private static func provisional(_ t: PublicGroupTarget) -> (preview: PublicGroupPreview, countKnown: Bool)? {
        guard let cid = t.cid, let isChannel = t.isChannel,
              let title = t.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        var d: [String: Any] = ["cid": cid, "title": title, "username": t.name ?? "", "channel": isChannel,
                                "noForwarding": true, "noSaving": true]
        if let photo = t.photo, !photo.isEmpty { d["photoUrl"] = photo }
        if t.verified == true { d["verified"] = true }
        var countKnown = false
        if let n = t.followers, n > 0 {
            d["memberCount"] = n; d["followerCount"] = n; countKnown = true
        } else if let kept = GroupDirectory.cachedPreview(name: nil, cid: cid) {
            // The server's last preview of it, kept on this phone (here when it was a member's copy,
            // which `init` does not draw from): its counts are the server's own.
            d["memberCount"] = kept.memberCount; d["followerCount"] = kept.followerCount
            countKnown = true
        } else if isChannel, let e = ExploreCache.cachedChannels()?.first(where: { $0.cid == cid }) {
            // Explore's last answer (its `followerCount` holds the admins too).
            d["memberCount"] = e.followerCount; d["followerCount"] = max(0, e.followerCount - e.admins)
            countKnown = true
        }
        guard let p = PublicGroupPreview(d) else { return nil }
        return (p, countKnown)
    }

    /// The guest chat in `init` was drawn before the peek answered (see there).
    @State private var provisionalGuest = false

    /// ⛔ THE POST THIS PAGE WAS OPENED AT, KEPT FOR THE CHAT THAT REPLACES THE FIRST ONE (owner
    /// 2026-11-21: an Activity quote from a public channel). A post link or a quote row hands the
    /// post over in `AppRouter.pendingMessageId`, and the FIRST ThreadView here spends it, even the
    /// provisional one that cannot read the posts. The readable chat that replaces it then opened at
    /// the newest, not at the post. Read once here, handed again to each chat swapped in.
    @State private var focusMid: String?

    private func armFocus() {
        guard let mid = focusMid else { return }
        AppRouter.shared.pendingMessageId = mid
        // Spent by the chat as it is built; one that is never built must not wait for the next chat.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if AppRouter.shared.pendingMessageId == mid { AppRouter.shared.pendingMessageId = nil }
        }
    }

    /// The info page's media, fetched as the guest chat opens so the page has it on its first frame.
    static func prefetchMedia(_ cid: String) {
        guard ChatService.cachedSharedMedia(cid) == nil else { return }
        Task { _ = await ChatService.sharedMedia(cid) }
    }

    // owner 2026-10-21: the chat itself when the group can be read from outside (see the top note),
    // and once joined the member's chat in the same place. One ZStack so `load` runs once.
    var body: some View {
        ZStack {
            // ⛔ ONE SCREEN THROUGH THE FOLLOW (owner 2026-11-07, VE3): a readable group keeps the same
            // ThreadView, which carries its rows on as the member's (`becameMember`). Swapping in a new
            // one made every post animate in again and hid the channel card. A locked one had no
            // rows to keep, so it still opens the member's chat fresh.
            if let g = guest, g.joined, !g.readable {
                ThreadView(cid: g.preview.cid, title: g.preview.title, photoUrl: g.preview.photoUrl)
                    .id("member")
            } else if let g = guest {
                ThreadView(cid: g.preview.cid, title: g.preview.title, photoUrl: g.preview.photoUrl,
                           guest: g.joined ? nil : g)
                    // One ThreadView per guest object (2026-11-30): a guest locked in place
                    // (`lockInPlace`) keeps its screen; only a new guest (a locked chat told yes)
                    // builds a new one, as the old "guest" -> "chat" id swap did.
                    .id(ObjectIdentifier(g))
                    .overlay {
                        // Held back while the peek has not answered (`awaitingPeek`).
                        if !g.readable && !g.awaitingPeek {
                            // The reference app's words for a group it cannot show from outside.
                            Text(g.preview.isChannel ? "Follow this channel to see its posts."
                                 : "You need to join this group to view its messages.")
                                .font(.subheadline).foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 16).padding(.vertical, 10)
                                .liquidGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                .padding(.horizontal, 40)
                                .allowsHitTesting(false)
                        }
                    }
            } else if refusedText != nil || failedText != nil {
                joinPage
            } else {
                // owner 2026-10-23 ("two different pages"): while the group loads, the chat's own
                // ground, not the info page, so the chat is the only page anybody sees.
                // ⛔ NOT AN EMPTY WHITE PAGE (owner 2026-11-10): skeleton posts where the posts will be,
                // and the Follow bar's shape at the foot, until the chat itself lands.
                ChatLoadingSkeleton()
            }
        }
        .task { appearedAt = Date(); await load() }
    }

    // ⛔ A FULL PAGE, NOT A SHEET (owner 2026-10-20: "open the group page directly, Join at the
    // bottom; once joined, the composer"). The group up top, Join pinned where the composer will
    // be; joining opens the chat itself. Kept for a group the rules do not open to outsiders.
    private var joinPage: some View {
        VStack(spacing: 0) {
            if !pushed { closeBar }
            ScrollView { content.padding(.top, pushed ? 8 : 24) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .safeAreaInset(edge: .bottom) { joinBar }
    }

    /// The Join button where the composer sits once you are in.
    @ViewBuilder private var joinBar: some View {
        if let p = preview {
            VStack(spacing: 8) {
                statusLine(p)
                capsuleButton(buttonTitle(p), enabled: refusedText == nil && !joining && !(requestSent || p.requested),
                              loading: joining) { join(p) }
            }
            .padding(.bottom, 8)
        }
    }

    private var closeBar: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle(), interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
    }

    @ViewBuilder private var content: some View {
        if let p = preview {
            groupBody(p)
        } else if let why = refusedText {
            // Never a dead end (owner 2026-12-03): the words, then a way back to where the tap came from.
            VStack(spacing: 16) {
                message(symbol: "person.3", why)
                capsuleButton("Go Back", enabled: true) { dismiss() }
            }
        } else if let why = failedText {
            VStack(spacing: 16) {
                message(symbol: "wifi.exclamationmark", why)
                capsuleButton("Try Again", enabled: true) {
                    failedText = nil
                    Task { await load() }
                }
            }
        } else {
            // The card's own shape while it loads (owner 2026-10-31), so nothing jumps when it lands.
            GroupCardSkeleton()
        }
    }

    @ViewBuilder private func groupBody(_ p: PublicGroupPreview) -> some View {
        VStack(spacing: 0) {
            AvatarView(name: p.title, photoUrl: p.photoUrl, size: 100).avatarSquircle(p.isChannel)
                .padding(.top, 2)
            HStack(spacing: 6) {
                Text(p.title)
                    .font(.system(size: 22, weight: .semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                GroupVerifiedMark(on: p.verified, size: 18, label: p.label)
            }
            .padding(.horizontal, 24)
            .padding(.top, 14)
            Text(headline(p))
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .padding(.top, 4)
            if !p.description.isEmpty {
                Text(p.description)
                    .font(.system(size: 15))
                    .multilineTextAlignment(.center)
                    .lineLimit(6)
                    .padding(.horizontal, 28)
                    .padding(.top, 14)
            }
        }
    }

    private func headline(_ p: PublicGroupPreview) -> String {
        // ⛔ ONE NUMBER ON EVERY PAGE (owner 2026-10-30: the same channel said 1, 2 and 3 followers
        // depending on which page he opened). The preview is the server's answer, up to a minute
        // behind and blind to my own follow a second ago; the live channel (one I follow or run) is
        // what the channel's own page shows, so when the app has it, this page shows the same.
        let live = p.isChannel ? ConversationsRepository.shared.conversations.first(where: { $0.id == p.cid })?.subscriberCount : nil
        let count = p.isChannel
            ? GroupDirectory.followersLine(live ?? ChannelCountBias.visitorCount(p.cid, memberCount: p.memberCount, followerCount: p.followerCount))
            : GroupDirectory.membersLine(p.memberCount)
        return p.username.isEmpty ? count : "@\(p.username) · \(count)"
    }

    @ViewBuilder private func statusLine(_ p: PublicGroupPreview) -> some View {
        // A refusal (banned, closed) first: it is why Join is grey (audit 2026-10-26 item 19).
        if let why = refusedText ?? joinError {
            Text(why)
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
                .padding(.top, 16)
        } else if requestSent || p.requested {
            Text("Your request is waiting for an admin.")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .padding(.top, 16)
        }
    }

    private func buttonTitle(_ p: PublicGroupPreview) -> String {
        if p.isChannel { return joining ? "Following…" : "Follow" }   // 2026-10-28
        if requestSent || p.requested { return "Request Sent" }
        if joining { return p.needsApproval ? "Sending…" : "Joining…" }
        return p.needsApproval ? "Request to Join" : "Join Group"
    }

    /// `loading`: blue stays, a white spinner replaces the words. Same as the invite sheet's button.
    private func capsuleButton(_ title: String, enabled: Bool, loading: Bool = false,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(loading ? 0 : 1)
                if loading { BusyArc.small(.onFariinAction) }
            }
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(enabled || loading ? Color.onFariinAction : Color.secondary)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .background(Capsule().fill(enabled || loading ? Self.blue : Color(.tertiarySystemFill)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Busy is not disabled: a disabled button is drawn faded (owner 2026-10-26). Taps stop instead.
        .disabled(!enabled && !loading)
        .allowsHitTesting(!loading)
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
    }

    private func message(symbol: String, _ text: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.secondary)
            Text(text)
                .font(.system(size: 16))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .padding(.top, 12)
        .padding(.bottom, 36)
    }

    // MARK: - Work

    private func load() async {
        // owner 2026-10-21 (a spinner page after tapping a searched group): what is already known
        // opens at once, the server corrects it behind (see `GroupDirectory.cachedPreview`).
        if preview == nil, let p = GroupDirectory.cachedPreview(name: target.name, cid: target.cid) {
            // A cached "member" is only believed when the chat list agrees: the cache is not
            // cleared on leave, and a redirect here lands while the push is still running.
            let me = AuthService.shared.uid ?? ""
            if p.isMember, ConversationsRepository.shared.conversations
                .contains(where: { $0.id == p.cid && $0.users.contains(me) }) { openChat(p); return }
            if let known = GroupDirectory.cachedPeek(p.cid) {
                guest = PublicGroupGuest(p, readable: known)
                if !known { provisionalGuest = true }
            }
            preview = p
        }
        // Both questions at once when the group is known by id (a search row); by @name the
        // second needs the first's answer.
        async let answerTask = GroupDirectory.preview(name: target.name, cid: target.cid)
        // By @name the cached preview already knows the id: the peek starts now, not after the answer.
        let peekCid = target.cid ?? preview?.cid
        // A task, not `async let`: its answer is read in more than one place below.
        let earlyPeek = Task { await Self.peek(peekCid) }
        // The peek is one read and lands long before the preview's call (up to 8 s): a chat drawn
        // readable before it answered (`init`) is locked by its no now, in place, without waiting
        // for that call (2026-11-30). Anything else waits for the call first, as before.
        if provisionalGuest, guest?.readable == true {
            let early = await earlyPeek.value
            guard !Task.isCancelled else { return }
            if early == false { lockInPlace() }
        }
        let answer = await answerTask
        // Closed while it loaded: nothing opens behind the user's back (audit 2026-10-20).
        guard !Task.isCancelled else { return }
        switch answer {
        case .found(let p):
            if p.isMember { openChat(p); return }
            // owner 2026-10-21: the real chat when the rules let me read it from outside.
            var peekAnswer = await earlyPeek.value
            if peekAnswer == nil { peekAnswer = await GroupDirectory.peekAnswer(cid: p.cid) }
            let readable = peekAnswer ?? false
            guard !Task.isCancelled else { return }
            if peekAnswer == false { lockInPlace() }
            // Drawn readable before the answers (`init`): the same screen carries on and only takes
            // the server's preview. No view swap, so nothing waits for the push to end.
            if let g = guest, !g.joined, g.readable, provisionalGuest {
                g.awaitingPeek = false
                g.countUnknown = false
                if g.preview != p { g.preview = p }
                provisionalGuest = false
                preview = p
                if peekAnswer == nil { await confirmWhileOpen(p.cid) }
                return
            }
            // ⛔ THE CHAT, ALWAYS (owner 2026-10-23, the reference app read by five agents): a public
            // group's link pushes its chat with Join at the foot, readable or not. The info page is
            // left for a group that could not be found or loaded. An open guest chat stays as it is.
            // One that arrives now waits for the push to end, so the chat's navigation item is never
            // installed mid-transition (see `init`).
            if guest == nil || (provisionalGuest && readable) {
                await afterPush()
                guard !Task.isCancelled else { return }
                if guest == nil || (provisionalGuest && readable && guest?.joined != true) {
                    let refusal = guest?.refusal
                    armFocus()
                    guest = PublicGroupGuest(p, readable: readable)
                    guest?.refusal = refusal
                    if readable { Self.prefetchMedia(p.cid) }
                }
            }
            // A guest chat kept open (built from the kept copy) takes the fresh answer: a copy saved
            // before Disable Sharing went on, or by an older build, says sharing is allowed.
            if let g = guest, !g.joined, g.preview != p { g.preview = p }
            guest?.countUnknown = false
            guest?.awaitingPeek = false
            provisionalGuest = false
            preview = p
            if peekAnswer == nil { await askAgainWhileLocked(p.cid) }
        case .refused(let why):
            // Known from the cache, the server now says no (banned, closed): the page or the guest
            // chat's Join bar goes grey with its words, as the invite link's page does (audit
            // 2026-10-26 item 19: Join stayed live and only failed).
            // Not when the channel's own peek said yes: a refusal that is really the callable
            // running before sign-in finished would otherwise lock a readable channel for good
            // (`askAgainWhileLocked` stops while `refusal` is set).
            let peekSaidYes = await earlyPeek.value == true
            guard !Task.isCancelled else { return }
            // ⛔ GONE: MADE PRIVATE OR DELETED (owner 2026-12-03, a Recent channel the panel had
            // deleted). Nothing of it is left to show from outside: no card from a kept copy, no
            // locked chat with a grey Follow, only the plain page with its words and Go Back.
            // By @name alone (a link) the dead name decides: its group is asked by id in the
            // background (`GroupDirectory.preview`), so its own gone mark may not be set yet.
            if !peekSaidYes, GroupDirectory.isGone(cid: target.cid, name: target.name) {
                // A chat drawn from the kept copy is taken down only after the push ended, as one
                // is put up (`afterPush`): no navigation item swapped mid-transition.
                if guest != nil {
                    await afterPush()
                    guard !Task.isCancelled else { return }
                }
                refusedText = why
                provisionalGuest = false
                guest = nil
                preview = nil
                return
            }
            refusedText = why
            guest?.refusal = why
            // Any readable visitor page, not only one drawn before the peek: a refusal locks it,
            // and the locked page drops its rows (ThreadView `guest?.readable`).
            if !peekSaidYes {
                lockInPlace()
                if let g = guest, !g.joined, g.readable { g.readable = false }
            }
            guest?.awaitingPeek = false
            provisionalGuest = false
        case .failed(let why):
            if preview == nil { failedText = why }
            // Known from the cache but the server could not be reached (offline): the guest chat with
            // Join at the foot rather than an empty page (review 2026-10-23).
            // The posts may still be readable with the header's call down (a cold callable at launch
            // runs past its 8 s), so the peek's own answer counts here too (owner 2026-11-21, VE3).
            else if let p = preview {
                let peekAnswer = await earlyPeek.value
                guard !Task.isCancelled else { return }
                // Drawn readable before the answers (`init`) and not locked by the peek above: it
                // carries on as it is, the card's data standing in for the server's preview.
                if let g = guest, !g.joined, g.readable, provisionalGuest {
                    g.awaitingPeek = false
                    provisionalGuest = false
                    if peekAnswer == nil { await confirmWhileOpen(p.cid) }
                    return
                }
                guest?.awaitingPeek = false
                let readable = peekAnswer ?? GroupDirectory.cachedPeek(p.cid) ?? false
                if guest == nil || (provisionalGuest && readable && guest?.joined != true) {
                    await afterPush()
                    guard !Task.isCancelled else { return }
                    if guest == nil || (provisionalGuest && readable && guest?.joined != true) {
                        armFocus()
                        guest = PublicGroupGuest(p, readable: readable)
                        if readable { Self.prefetchMedia(p.cid) }
                    }
                }
                provisionalGuest = false
                if peekAnswer == nil { await askAgainWhileLocked(p.cid) }
            }
        }
    }

    /// ⛔ A LOCKED PAGE IS NOT FINAL UNTIL THE SERVER SAID NO (owner 2026-11-21: VE3 from Explore
    /// showed its posts, then after the app was closed and opened again it said "Follow this channel
    /// to see its posts." for good). A peek that got no answer (offline, a cold launch) used to lock
    /// the page until it was opened again. While it is on screen it asks again, a few times, and a
    /// yes opens the posts in place.
    private func askAgainWhileLocked(_ cid: String) async {
        for wait in [2.0, 4.0, 8.0, 16.0] {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let g = guest, !g.readable, !g.joined, g.refusal == nil else { return }
            guard let yes = await GroupDirectory.peekAnswer(cid: cid) else { continue }
            guard !Task.isCancelled, yes, let now = guest, !now.readable, !now.joined, now.refusal == nil else { return }
            armFocus()
            guest = PublicGroupGuest(preview ?? now.preview, readable: true)
            Self.prefetchMedia(cid)
            return
        }
    }

    /// A chat drawn readable before the peek answered (`init`), told no: the SAME chat goes locked
    /// (ThreadView stops its listener and shows the "follow to see" words). Only such a chat; one
    /// opened readable on a kept yes is left as it was.
    private func lockInPlace() {
        guard provisionalGuest, let g = guest, !g.joined, g.readable else { return }
        g.awaitingPeek = false
        g.readable = false
    }

    /// The readable-before-answer chat whose peek got no answer (offline, a cold launch): asked again
    /// a few times while on screen, and a no locks it in place. A yes needs nothing.
    private func confirmWhileOpen(_ cid: String) async {
        for wait in [2.0, 4.0, 8.0, 16.0] {
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard !Task.isCancelled, let g = guest, g.readable, !g.joined else { return }
            guard let yes = await GroupDirectory.peekAnswer(cid: cid) else { continue }
            guard !Task.isCancelled, let now = guest, now === g, now.readable, !now.joined else { return }
            if !yes { now.readable = false }
            return
        }
    }

    /// nil: no id known yet, or no answer from the server (see `GroupDirectory.peekAnswer`).
    private static func peek(_ cid: String?) async -> Bool? {
        guard let cid else { return nil }
        return await GroupDirectory.peekAnswer(cid: cid)
    }

    /// Until the push that brought this page in has finished, nothing here changes `path`.
    private func afterPush() async {
        let left = 0.6 - Date().timeIntervalSince(appearedAt)
        if left > 0 { try? await Task.sleep(nanoseconds: UInt64(left * 1_000_000_000)) }
    }

    private func openChat(_ p: PublicGroupPreview) {
        // Pushed: wait for the push to end before the router swaps this page (review 2026-10-23: a
        // swap that landed mid-push left the list on screen with blank buttons and no tab bar).
        guard pushed else { openChatNow(p); return }
        Task { @MainActor in
            await afterPush()
            openChatNow(p)
        }
    }

    private func openChatNow(_ p: PublicGroupPreview) {
        // A channel being left (its Undo bar running) is never handed over to its chat: this page
        // reloads when its info page closes for the leave, and the member's answer that comes back
        // would swap the chat in over Explore after the page had closed (owner 2026-11-21).
        guard !LeaveGroupUndo.shared.hiddenIds.contains(p.cid) else { return }
        AppRouter.shared.pendingPublicGroup = nil
        // The member's chat that replaces this page lands on the post this page was opened at
        // (owner 2026-12-03, build 1304: a News post opened here on the post, then the swapped-in
        // chat jumped to the newest). The first ThreadView already spent the id; hand it again.
        // `openInStack` always builds the new chat. The router does not when that chat is already
        // claimed as the open one (`GroupDirectory.openChat`), and an unspent id would steer the
        // next chat opened, so it is armed there only when a chat will be built.
        if openInStack != nil || AppRouter.shared.activeChatId != p.cid { armFocus() }
        if let openInStack { openInStack(ChatTarget(id: p.cid, name: p.title, photo: p.photoUrl)); return }
        // Pushed on the Chats path, the router swaps THIS page for the chat and keeps the pages under
        // it (audit N3; it used to replace the whole stack, so Back lost the chat you came from).
        // A pop here as well was a second path change in the same moment (owner 2026-10-23).
        if pushed { AppRouter.shared.pendingChatReplaceTop = true }
        GroupDirectory.openChat(p.cid, title: p.title, photo: p.photoUrl)
        if !pushed { dismiss() }
    }

    private func join(_ p: PublicGroupPreview) {
        guard !joining else { return }
        guard NetworkState.shared.isOnline else { joinError = "No internet connection. Try again."; return }
        joining = true
        joinError = nil
        Task {
            do {
                // ⛔ A CHANNEL FOLLOWS THE CHANNEL WAY (owner 2026-10-30, reproduced on the rented
                // Mac: following from search kept "2 followers" for a minute). This used the public
                // GROUP join, which never passed through `ChannelService.follow`, so my +1 and the
                // server's exact count never reached the header. One follow path for a channel.
                let outcome: GroupDirectory.JoinResult
                if p.isChannel {
                    outcome = try await ChannelService.follow(cid: p.cid) == "requested" ? .requested : .joined
                } else {
                    outcome = try await GroupDirectory.join(cid: p.cid)
                }
                switch outcome {
                case .joined, .already: openChat(p)
                case .requested: requestSent = true
                }
            } catch {
                // Banned sticks: Join goes grey with the server's words (audit 2026-10-26 item 19).
                let words = error.localizedDescription
                if words.localizedCaseInsensitiveContains("banned") { refusedText = words } else { joinError = words }
            }
            joining = false
        }
    }
}

/// A group or channel opened from outside, before the server answers (owner 2026-11-10: "don't show
/// me this white empty page, use skeleton posts"). Post-shaped grey bubbles down the left, newest at
/// the foot like the chat, and a capsule where Follow / Join will sit.
struct ChatLoadingSkeleton: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Spacer(minLength: 0)
            post(width: 0.55, lines: [0.7, 0.45], picture: false)
            post(width: 0.78, lines: [0.9, 0.8, 0.5], picture: true)
            post(width: 0.62, lines: [0.85, 0.4], picture: false)
            post(width: 0.7, lines: [0.9, 0.75, 0.3], picture: false)
            SkeletonBlock(width: nil, height: 50, radius: 25)
                .padding(.horizontal, 24)
                .padding(.top, 14)
                .padding(.bottom, 8)
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .background(Color(uiColor: .systemBackground).ignoresSafeArea())
        .accessibilityHidden(true)
    }

    private func post(width: CGFloat, lines: [CGFloat], picture: Bool) -> some View {
        GeometryReader { geo in
            let w = geo.size.width * width
            VStack(alignment: .leading, spacing: 8) {
                if picture {
                    SkeletonBlock(width: w - 24, height: 150, radius: 12)
                }
                ForEach(Array(lines.enumerated()), id: \.offset) { _, f in
                    SkeletonBlock(width: (w - 24) * f, height: 11)
                }
            }
            .padding(12)
            .frame(width: w, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color(.secondarySystemFill).opacity(0.5)))
        }
        .frame(height: Self.height(lines: lines.count, picture: picture, width: width))
    }

    /// The post's height: its lines, and a 150pt picture when it has one.
    private static func height(lines: Int, picture: Bool, width: CGFloat) -> CGFloat {
        let text = CGFloat(lines) * 11 + CGFloat(max(0, lines - 1)) * 8 + 24
        return picture ? text + 158 : text
    }
}

/// ⛔ THE JOIN BAR OF A PUBLIC GROUP SEEN FROM OUTSIDE — owner 2026-10-21. ThreadView puts it where
/// the composer goes (`bottomBarContent`, `guest`). Full-width blue Join Group (Request to Join when
/// admins approve each person), the same join call as the page above. Joined: wait for the group to
/// reach my chat list (a few seconds at most), then `joined` turns the screen into the member's chat.
/// Its own state lives here, not on ThreadView (stack budget).
struct PublicJoinBar: View {
    let guest: PublicGroupGuest
    /// A channel's right round button (owner 2026-12-03, `ChannelViewerBar`): the chat's search.
    /// Nil = the posts are not readable from outside (drawn faded).
    var onSearch: (() -> Void)? = nil
    @State private var joining = false
    @State private var requestSent = false
    @State private var joinError: String?

    private var p: PublicGroupPreview { guest.preview }
    private var waiting: Bool { requestSent || p.requested }

    // ⛔ NEWS (owner-only, newsfeed SPEC 8.8, B3): a channel's guest page is where For you and search
    // open, so it gets the same "+ Add to News" bar as a followed page while News is on for me. Not
    // for a channel that needs approval or has a request waiting, nor a refused one: today's bar.
    // With News off this is today's bar, untouched (`todayBody`).
    private var newsCanAdd: Bool { !p.needsApproval && !waiting }
    private var newsBar: Bool {
        p.isChannel && NewsChannelBar.takesOver(cid: p.cid, canAddToNews: newsCanAdd, banned: guest.refusal != nil,
                                                member: p.isMember)
    }

    var body: some View {
        if newsBar {
            NewsChannelBar(cid: p.cid, title: p.title, canAddToNews: newsCanAdd, banned: guest.refusal != nil,
                           member: p.isMember, onJoinedChats: { [guest] in
                // The Follow button's hand-over: the follower's chat in one frame (`join`).
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { guest.joined = true }
            }, onSearch: onSearch)
        } else {
            todayBody
        }
    }

    private var todayBody: some View {
        VStack(spacing: 8) {
            if let why = guest.refusal ?? joinError {
                Text(why)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if waiting {
                Text("Your request is waiting for an admin.")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            // Owner 2026-12-03 (build 1304): a channel before the person follows shows ONLY the wide
            // Follow capsule, like a group's Join; "add chat" and Search come once they follow (that
            // is the follower's bar, `ChannelViewerBar`).
            joinButton.padding(.horizontal, 16)
        }
        .frame(maxWidth: .infinity)
        .systemBarChrome()
    }

    /// The reference app's join panel: ONE centred accent glass pill (min 166 wide, 19pt side
    /// inset, medium 17), "Join Group" / "Apply to Join Group" (owner 2026-10-23).
    private var joinButton: some View {
            Button(action: join) {
                // Joining keeps the blue and spins, like the sheets' button (owner 2026-10-24).
                ZStack {
                    Text(title).opacity(joining ? 0 : 1)
                    if joining { BusyArc.small(p.isChannel ? Color(.systemBackground) : .onFariinAction) }
                }
                    .font(.system(size: 17, weight: .semibold))
                    // A channel's Follow is plain liquid glass, like the follower's bar (owner
                    // 2026-11-08); a group's Join keeps the blue.
                    .foregroundStyle(p.isChannel ? (enabled || joining ? Color(.systemBackground) : Color.secondary)
                                     : (enabled || joining ? Color.onFariinAction : Color.secondary))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.barHeight)
                    .liquidGlass(Capsule(), interactive: true,
                                 tint: enabled || joining ? (p.isChannel ? Color.primary : PublicGroupSheet.blue) : nil)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!enabled && !joining)
            .allowsHitTesting(!joining)
    }

    private var enabled: Bool { !joining && !waiting && guest.refusal == nil }

    /// ⛔ ONE JOIN BUTTON (owner 2026-10-29: "sometimes small, sometimes big"). A channel opened by
    /// link got this bar's small pill (it hugged its words); one already known got
    /// `ChannelFollowerBar`'s full-width bar. All three bars (this, `RejoinGroupBar`, the channel's)
    /// are now his full-width blue bar: 50pt tall, 16pt in from the sides.
    static let barHeight: CGFloat = 50

    private var title: String {
        if waiting { return "Request Sent" }
        if p.isChannel { return joining ? "Following…" : "Follow" }   // 2026-10-28
        if joining { return p.needsApproval ? "Sending…" : "Joining…" }
        return p.needsApproval ? "Apply to Join Group" : "Join Group"
    }

    private func join() {
        guard !joining, !waiting, guest.refusal == nil else { return }
        guard NetworkState.shared.isOnline else { joinError = "No internet connection. Try again."; return }
        joining = true
        joinError = nil
        Task {
            do {
                // ⛔ A CHANNEL FOLLOWS THE CHANNEL WAY (owner 2026-10-30, reproduced on the rented
                // Mac: following from search kept "2 followers" for a minute). This used the public
                // GROUP join, which never passed through `ChannelService.follow`, so my +1 and the
                // server's exact count never reached the header. One follow path for a channel.
                let outcome: GroupDirectory.JoinResult
                if p.isChannel {
                    outcome = try await ChannelService.follow(cid: p.cid) == "requested" ? .requested : .joined
                } else {
                    outcome = try await GroupDirectory.join(cid: p.cid)
                }
                switch outcome {
                case .joined, .already:
                    // ⛔ THE MEMBER'S CHAT AT ONCE (owner 2026-10-23: the bar stayed on "Joining…"
                    // after the server had added him in under 2s). It used to wait for the chat list
                    // to bring the group in; the member's chat reads its own group document, so it
                    // does not need the list. `joining` goes back too, in case this bar outlives it.
                    joining = false
                    // In one frame, not a cross-fade (owner 2026-10-31, frame by frame: the visitor's
                    // and the follower's chats showed through each other for a quarter second).
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { guest.joined = true }
                    return
                case .requested:
                    requestSent = true
                    Haptics.notify(.success)
                }
            } catch {
                // Banned sticks: Join goes grey with the server's words (audit 2026-10-26 item 19).
                let words = error.localizedDescription
                if words.localizedCaseInsensitiveContains("banned") { guest.refusal = words } else { joinError = words }
            }
            joining = false
        }
    }
}

/// A public group I LEFT, open in its chat (owner 2026-10-25, "make leave work like the reference
/// app"): leaving is never a ban there, so where the composer was, the same Join pill as above.
/// The chat list brings the group back once the server adds me, and the chat follows it.
struct RejoinGroupBar: View {
    let cid: String
    @State private var joining = false
    @State private var requestSent = false
    @State private var joinError: String?
    @State private var removed = false

    var body: some View {
        VStack(spacing: 8) {
            if removed {
                Text("You were removed from this group")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 8).frame(minHeight: 44)   // grows with Dynamic Type (audit 2026-11-26)
            } else if let joinError {
                Text(joinError)
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else if requestSent {
                Text("Your request is waiting for an admin.")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
            }
            if !removed {
            Button(action: join) {
                ZStack {
                    Text(requestSent ? "Request Sent" : "Join Group").opacity(joining ? 0 : 1)
                    if joining { BusyArc.small(.onFariinAction) }
                }
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(requestSent ? Color.secondary : Color.onFariinAction)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)   // the one join bar (`PublicJoinBar.barHeight`)
                    .frame(height: PublicJoinBar.barHeight)
                    .liquidGlass(Capsule(), interactive: true, tint: requestSent ? nil : PublicGroupSheet.blue)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(requestSent)
            .allowsHitTesting(!joining)
            .padding(.horizontal, 16)
            }
        }
        .frame(maxWidth: .infinity)
        .systemBarChrome()
    }

    private func join() {
        guard !joining, !requestSent else { return }
        guard NetworkState.shared.isOnline else { joinError = "No internet connection. Try again."; return }
        joining = true
        joinError = nil
        Task {
            do {
                switch try await GroupDirectory.join(cid: cid) {
                case .joined, .already:
                    FormerGroups.removed[cid] = nil
                    Haptics.notify(.success)
                    // Spins until the chat list brings the group back, and no longer than 15 s
                    // (audit 2026-10-26 item 18: a list that never picked it up spun for ever).
                    // Then the bar's own line and Join again, as for any failed join.
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    if joining {
                        joining = false
                        joinError = "The group didn't open. Try again."
                    }
                    return
                case .requested:
                    requestSent = true
                    Haptics.notify(.success)
                }
            } catch {
                // Removed by an admin: that sticks, so no button to tap again (audit 2026-10-25).
                let words = error.localizedDescription
                if words.localizedCaseInsensitiveContains("banned") { removed = true }
                joinError = words
            }
            joining = false
        }
    }
}

/// A public group in global search: photo, name, "@name · N members". Laid out like the stranger
/// row above it (56pt photo, headline and subheadline), so the Global Search section reads as one.
/// A table cell: the table's own selection handles the tap (no Button inside).
struct PublicGroupHitRow: View {
    let hit: PublicGroupHit
    /// A group I am in knows its badge from the chat list (a Recent row rebuilt from what was saved
    /// has no server answer).
    private var badgeFromChats: Bool {
        ConversationsRepository.shared.conversations.first { $0.id == hit.cid }?.showsGroupBadge == true
            || GroupDirectory.cachedPreview(name: nil, cid: hit.cid)?.verified == true
    }

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: hit.title, photoUrl: hit.photoUrl, size: 56).avatarSquircle(hit.isChannel)
                .padding(.vertical, 12)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(hit.title).font(.headline).foregroundStyle(.primary).lineLimit(1)
                    GroupVerifiedMark(on: hit.verified || badgeFromChats, size: 14)
                }
                // The @name in our blue, it is the link; the count stays grey (owner 2026-10-29).
                (Text("@" + hit.handle).foregroundStyle(Color.fariinAction)
                 + Text(String(hit.subtitle.dropFirst(hit.handle.count + 1))).foregroundStyle(.secondary))
                    .font(.subheadline).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }
}

/// THE GROUP'S PAGE FOR SOMEBODY NOT IN IT (owner 2026-10-23: "I can't click the profile before
/// joining"). The reference app opens the group's info page for a non-member too. This one reads
/// only the public preview (the members' group document is theirs alone): photo, name, members,
/// description and the public link. No listeners, no writes.
struct PublicGroupInfoView: View {
    let guest: PublicGroupGuest
    private var p: PublicGroupPreview { guest.preview }
    // ⛔ THE WHOLE PAGE FROM OUTSIDE (owner 2026-10-23, asked many times): a visitor sees what a
    // member sees, the members and the shared media, as the reference app shows a public group.
    // Only sending needs Join, at the chat's foot.
    @State private var media: [Message]
    /// The media read has answered (an empty answer then hides the card).
    @State private var mediaLoaded: Bool
    @State private var allMembers = false
    /// "Join the group to …" for a circle a visitor cannot use yet.
    @State private var joinNotice: String?
    /// A channel seen from outside (owner 2026-10-29): Follow from this page, and Report.
    @State private var following = false
    @State private var followError: String?
    @State private var confirmReport = false
    @State private var reported = false
    @State private var reportSheet: ReportTarget?
    /// "Following <name>  Undo" for 5 s after Follow, as the reference app does.
    @State private var undoShown = false
    @State private var shareText: String?
    @State private var undoTimer: Task<Void, Never>?
    /// The Leave circle's "Leave Channel?" alert (`leaveNow`).
    @State private var confirmLeave = false

    init(guest: PublicGroupGuest) {
        self.guest = guest
        // ⛔ ON THE FIRST FRAME (owner 2026-10-23: "the media bar comes late"). The guest chat
        // fetches it when it opens (`PublicGroupSheet.prefetchMedia`), so it is usually here already;
        // otherwise placeholder tiles hold its place so nothing moves when it lands.
        let cached = ChatService.cachedSharedMedia(guest.preview.cid)
        _media = State(initialValue: cached ?? [])
        _mediaLoaded = State(initialValue: cached != nil)
    }
    @State private var viewerImage: Message?
    @State private var viewerVideo: Message?
    /// See All on the media card: the member page's All Media (owner 2026-10-29 audit U3; it was dead).
    @State private var showAllMedia = false
    @State private var profile: PublicGroupMember?
    @State private var stories: StoryGroup?
    private var me: String { AuthService.shared.uid ?? "" }

    var body: some View {
        // ⛔ A CHANNEL I FOLLOW SHOWS THE CHANNEL'S OWN PAGE (owner 2026-10-30: followed from this
        // page, it kept "✓ Following" and the preview's old count instead of Leave / Mute and the
        // live number). The moment the follow is made (or the follow list says so), this is the same
        // page the channel's chat opens: one design, one count, from every way in.
        // ⛔ ONLY ONCE THE CHANNEL ITSELF IS HERE (owner 2026-10-30, his recording: Follow flashed a
        // blank "Group · 0 Members" page). At the tap the follow list does not hold the channel yet,
        // and the member page with nothing to read draws as an empty group. The visitor page stays
        // until the channel has arrived, then hands over.
        // ⛔ ONE onDisappear, ON THE PAGE AS A WHOLE (owner 2026-11-01: Follow still flashed a blank
        // page). Each branch had its own, so the hand-over itself (visitor page out, channel page in)
        // fired the visitor page's and turned the chat behind into the follower's while this page
        // was still open. A ZStack is one view: it only disappears when the page really closes.
        ZStack {
            if p.isChannel && (following || ChannelFollows.shared.follows(p.cid))
                && (ChannelFollows.shared.conversations.contains { $0.id == p.cid }
                    || ConversationsRepository.shared.conversations.contains { $0.id == p.cid }) {
                GroupInfoView(cid: p.cid)
            } else {
                visitorPage
            }
        }
        .onDisappear {
            // Not while it is being left (`leaveNow`, or the channel page's Leave in the ZStack): the
            // chat behind is closing, and turning it into the follower's now would swap in a new
            // chat (a locked channel's) under the close.
            guard !LeaveGroupUndo.shared.hiddenIds.contains(p.cid) else { return }
            if following || ChannelFollows.shared.follows(p.cid) { guest.joined = true }
        }
    }

    private var visitorPage: some View {
        // ⛔ ONE PAGE BEFORE AND AFTER JOINING (owner 2026-10-29: "looks different before joining
        // and after"). The member page's layout, number for number (`GroupInfoView.page`/`header`):
        // a 16pt header rhythm, 20pt between cards, 16pt side margins, its count words, its rows.
        ScrollView {
            VStack(spacing: 20) {
                visitorHeader
                visitorCards
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .overlay(alignment: .bottom) {
            if undoShown {
                Button { undoFollow() } label: {
                    HStack(spacing: 14) {
                        Text("Following “" + p.title + "”").foregroundStyle(.primary).lineLimit(1)
                        Text("Undo").fontWeight(.semibold).foregroundStyle(Color.fariinAction)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .liquidGlass(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 16).padding(.bottom, 24)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .sheet(item: Binding(get: { shareText.map { ShareText(id: $0) } }, set: { shareText = $0?.id })) { t in
            SendContactSheet(contactText: t.id)
        }
        // Followed from here: the chat behind becomes the follower's once this page closes (`body`).
        // No Join here: the reference app's info page has none (its only Join is the chat's foot).
        .task {
            guard guest.readable else { return }
            let m = await ChatService.sharedMedia(p.cid)
            media = m ?? media
            mediaLoaded = true
        }
        .task {
            stories = await StoriesRepository.shared.publicGroupStories(cid: p.cid, name: p.title,
                                                                        photoUrl: p.photoUrl)
        }
        .alert(joinNotice ?? "", isPresented: Binding(get: { joinNotice != nil },
                                                      set: { if !$0 { joinNotice = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .fullScreenCover(item: $viewerImage) { msg in
            ImageViewerView(message: msg, cid: p.cid, rectScope: .profile)
        }
        .navigationDestination(isPresented: $showAllMedia) {
            MediaGalleryView(cid: p.cid, title: p.title, photoUrl: p.photoUrl, isGroup: !p.isChannel)
        }
        .fullScreenCover(item: $viewerVideo) { msg in
            VideoPlayerScreen(message: msg, cid: p.cid, clipProvider: { nil }, rectScope: .profile,
                              onForcedClose: { viewerVideo = nil })
        }
        .sheet(item: $profile) { m in
            NavigationStack {
                ContactInfoView(cid: [me, m.uid].sorted().joined(separator: "_"), name: m.name,
                                photoUrl: m.photoUrl, source: .story)
            }
        }
    }

    /// Photo, name, count, actions: `GroupInfoView.header` and `headerCaption`, same sizes and gaps.
    private var visitorHeader: some View {
        VStack(spacing: 16) {
            // A public group's stories ring its photo here, and only here, for a visitor (owner
            // 2026-10-27); a tap opens them. Their Stories row never shows them.
            AvatarView(name: p.title, photoUrl: p.photoUrl, size: 132).avatarSquircle(p.isChannel)
                .frame(width: 132, height: 132)
                .contentShape(Circle())
                .onTapGesture { if let g = stories { StoryDoor.open(g, from: "groupcircle-\(p.cid)") } }
                .modifier(MediaRectReporter(id: "groupcircle-\(p.cid)", scope: .storyRow, cornerRadius: 66))
                .overlay {
                    if let g = stories {
                        StoryRingView(seen: StoryPrefs.seenFlags(g.stories), lineWidth: 3, squircle: p.isChannel)
                            .frame(width: 146, height: 146)
                            .allowsHitTesting(false)
                    }
                }
            VStack(spacing: 4) {
                HStack(spacing: 6) {
                    Text(p.title).font(.title.weight(.bold))
                        .lineLimit(2).multilineTextAlignment(.center)
                    GroupVerifiedMark(on: p.verified, size: 20, label: p.label)
                }
                // The member page's line: the first faces in front of the count (owner 2026-10-26),
                // never on a channel (a channel does not show who runs it).
                HStack(spacing: 6) {
                    if !p.isChannel, !countFaces.isEmpty {
                        HStack(spacing: -7) {
                            ForEach(Array(countFaces.enumerated()), id: \.element.uid) { i, m in
                                AvatarView(name: m.name, photoUrl: m.photoUrl, size: 22)
                                    .overlay(Circle().stroke(Color(uiColor: .systemGroupedBackground), lineWidth: 1.5))
                                    .zIndex(Double(3 - i))
                            }
                        }
                        .accessibilityHidden(true)
                    }
                    Text(countLine).font(.system(size: 16)).foregroundStyle(Color(hex: 0x8E8E93))
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
            (p.isChannel ? AnyView(channelActionsRow) : AnyView(actionsRow)).padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    /// "1 Follower", "1.2k Members": the member page's words (`GroupInfoView.memberCountText`).
    /// A channel's follower count as this page shows it; my follow / unfollow tapped a moment ago
    /// counts before the server ties it (`pendingDelta`).
    private var followerCount: Int {
        ChannelCountBias.visitorCount(p.cid, memberCount: p.memberCount, followerCount: p.followerCount)
    }

    private var countLine: String {
        let n = p.isChannel ? followerCount : p.memberCount
        let word = p.isChannel ? "Follower" : "Member"
        return "\(GroupInfoView.compactCount(n)) \(word)\(n == 1 ? "" : "s")"
    }

    /// About, media, members, and a channel's foot, 20pt apart as on the member page.
    @ViewBuilder private var visitorCards: some View {
        // About and the link in one card, as a member sees it (owner 2026-10-26).
        GroupAboutCard(desc: p.description, linkName: p.username, title: p.title,
                       cardColor: Color(.secondarySystemGroupedBackground),
                       photo: p.photoUrl, memberCount: p.memberCount)
            // The link row's QR card: "Channel · N followers" on a channel (owner 2026-10-30).
            .environment(\.groupQRChannelFollowers, p.isChannel ? followerCount : nil)
        // The follower page's Sounds & Notifications card (`GroupInfoView.followerStorageCard`),
        // so the page looks the same before following (owner 2026-10-30). ⛔ WITH ITS STORAGE ROW
        // TOO (owner 2026-10-31, frame by frame: on Follow the follower page took over with one row
        // more, and everything under it jumped). A visitor's row reads None and says to follow.
        if p.isChannel {
            VStack(spacing: 0) {
                ProfileInfoRow(title: "Sounds & Notifications", icon: "ic_notifications", value: "On") {
                    ToastNotice.show("Follow this channel to change its notifications.")
                }
                Divider().padding(.leading, 56)
                VisitorStorageRow(cid: p.cid)
            }
            .profileSurface(plain: Color(.secondarySystemGroupedBackground))
        }
        if guest.readable, !(mediaLoaded && media.isEmpty) {
            ProfileMediaCard(cid: p.cid, media: media, hint: mediaLoaded ? 0 : 4,
                             cardColor: Color(.secondarySystemGroupedBackground),
                             onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                             onSeeAll: { showAllMedia = true })
        }
        if !p.members.isEmpty { membersCard }
        if p.isChannel { channelFoot }
    }

    /// Up to three members for the faces beside the count, the ones with a photo first.
    private var countFaces: [PublicGroupMember] {
        let withPhoto = p.members.filter { !($0.photoUrl ?? "").isEmpty }
        return Array((withPhoto + p.members.filter { ($0.photoUrl ?? "").isEmpty }).prefix(3))
    }

    /// The member page's circles, the same five in the same place (owner 2026-10-23: "the full group
    /// profile"). What needs membership says so instead of being missing; Share works for anyone.
    // MARK: A channel from outside (owner 2026-10-29, the reference app's channel info page)

    private var link: URL? { p.username.isEmpty ? nil : URL(string: "https://fariin.com/\(p.username)") }

    /// Follow, Share, Search, More, in the same round circles a follower and the owner see (owner
    /// 2026-10-29: one design for everyone, never square cards on one page and circles on the next).
    @ViewBuilder private var channelActionsRow: some View {
        if following { followerActionsRow } else { visitorActionsRow }
    }

    /// ⛔ AT THE TAP, THE FOLLOWER'S ROW (owner 2026-10-31: "no mark; follow, then Leave"). Follow
    /// used to turn into "✓ Following", then the page swapped to the channel's own page with Leave:
    /// two changes. Now the tap draws the row the channel's page has for a follower (Leave, Mute,
    /// Search, Share, `GroupInfoView`), so the hand-over a moment later changes nothing on screen.
    /// Leave takes the follow back; the others wait the second until that page is here.
    private var followerActionsRow: some View {
        // ⛔ ONE ORDER, BEFORE AND AFTER (owner 2026-11-01: "only Follow should change"): Follow or
        // Leave, Share, Search, Mute. Mute wakes up once following.
        HStack(spacing: 0) {
            // ⛔ LEAVE IS THE CHANNEL PAGE'S LEAVE (owner 2026-11-21: "one behaviour everywhere").
            // It took the follow back on the spot with no Undo bar and left him on this page, now
            // showing Follow. Now the channel page's own: its alert, then `leaveNow`.
            Button { confirmLeave = true } label: { circle("ic_channel_leave", "Leave") }
            circle("ic_share_up", "Share")
            circle("magnifyingglass", "Search").opacity(0.45)   // as the channel page draws it before posts load
            circle("ic_bell_off", "Mute")
        }
        .tint(.primary)
        // `GroupInfoView`'s alert, word for word.
        .alert("Leave Channel?", isPresented: $confirmLeave) {
            Button("Leave Channel", role: .destructive) { leaveNow() }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Are you sure you want to leave “\(p.title)”? You'll stop getting its posts.") }
    }

    private var visitorActionsRow: some View {
        HStack(spacing: 0) {
            Button { follow() } label: { circle("plus", "Follow") }
            // Our own "Share with" sheet first (chats); its corner button opens other apps.
            if let link {
                Button { shareText = "Follow " + p.title + " on Fariin: " + link.absoluteString } label: {
                    circle("ic_share_up", "Share")
                }
            } else {
                circle("ic_share_up", "Share").opacity(0.45)
            }
            // Dimmed like the group visitor's Search (owner 2026-10-29 audit U17): it only explains.
            Button { joinNotice = "Follow the channel to search its posts." } label: {
                circle("magnifyingglass", "Search").opacity(0.45)
            }
            // Mute in More's place (owner 2026-11-01): More only held Copy Link and Report, both
            // already on this page (the link row, the Report row at the foot).
            Button { joinNotice = "Follow the channel to change its notifications." } label: {
                circle("ic_bell_off", "Mute").opacity(0.45)
            }
        }
        .tint(.primary)
        .sheet(item: $reportSheet) { ReportSheet(target: $0) }
    }

    private func channelCard(_ icon: String, _ label: String, tint: Color = .primary) -> some View {
        VStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 20, weight: .medium)).foregroundStyle(tint)
            Text(label).font(.system(size: 13)).foregroundStyle(.primary).lineLimit(1)
        }
        .frame(maxWidth: .infinity).frame(height: 68)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Report, and when it was made. (The "Public channel / Followers are private" card is gone,
    /// owner 2026-10-29.)
    /// The member page's foot (`GroupInfoView.exitCard`): its red row with its icon, on its card,
    /// and its "Created …" line under it.
    @ViewBuilder private var channelFoot: some View {
        VStack(alignment: .leading, spacing: 10) {
            ProfileInfoRow(title: reported ? "Reported" : "Report Channel", icon: ReportIcon.symbol,
                           tint: reported ? .secondary : GroupInfoView.exitRed, chevron: false) {
                if !reported { report() }
            }
            .profileSurface(plain: Color(.secondarySystemGroupedBackground))
            if p.createdAt > 0 {
                let at = Date(timeIntervalSince1970: p.createdAt / 1000)
                let when = GroupInfoView.createdFormat.string(from: at)
                // "today at…" mid-sentence, as the member page writes it.
                let shown = (when.hasPrefix("Today") || when.hasPrefix("Yesterday"))
                    ? when.prefix(1).lowercased() + when.dropFirst() : when
                Text("Created \(shown).").font(.footnote).foregroundStyle(.secondary)
                    .padding(.horizontal, 20)
            }
            if let followError {
                Text(followError).font(.footnote).foregroundStyle(.red).padding(.horizontal, 20)
            }
        }
    }

    private func follow() {
        guard !following else { return }
        guard NetworkState.shared.isOnline else { followError = "No internet connection. Try again."; return }
        followError = nil
        following = true
        Task {
            do {
                // A channel that approves each follower only files a request (owner 2026-10-30):
                // not a follow, so no follower page and no Undo; say it went to the admins.
                if try await ChannelService.follow(cid: p.cid) == "requested" {
                    following = false
                    ToastNotice.show("Request sent. An admin will review it.")
                    return
                }
                Haptics.notify(.success)
                // Stay on this page (the reference app does); the chat behind turns into the
                // follower's when the page closes (onDisappear), so nothing moves under me now.
                withAnimation(.smooth(duration: 0.3)) { undoShown = true }
                undoTimer?.cancel()
                undoTimer = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    guard !Task.isCancelled else { return }
                    withAnimation(.smooth(duration: 0.3)) { undoShown = false }
                }
            } catch {
                following = false
                followError = error.localizedDescription
            }
        }
    }

    /// The Leave circle (`followerActionsRow`): the channel page's leave (`GroupInfoView.unfollowNow`).
    /// Gone at the tap: `start` hides the channel, the chat under this page closes this page and then
    /// itself (ThreadView watches the hidden set), the 5 s Undo bar shows where it was opened from
    /// (Explore, the chat list), and the server unfollows once the bar's time is up.
    private func leaveNow() {
        undoTimer?.cancel()
        withAnimation(.smooth(duration: 0.3)) { undoShown = false }
        LeaveGroupUndo.shared.start(cid: p.cid, title: p.title, kind: .unfollow)
    }

    private func undoFollow() {
        undoTimer?.cancel()
        withAnimation(.smooth(duration: 0.3)) { undoShown = false }
        let cid = p.cid
        Task {
            do { try await ChannelService.unfollow(cid: cid); following = false }
            catch { followError = "Couldn't undo. Use Leave Channel on the channel page." }
        }
    }

    /// The report sheet (owner 2026-11-08). "Reported" once it has been filed.
    private func report() {
        reportSheet = ReportTarget(kind: .channel, cid: p.cid, name: p.title,
                                   onReported: { reported = true })
    }

    private var actionsRow: some View {
        HStack(spacing: 0) {
            Button { joinNotice = "Join the group to start a call." } label: { circle("phone.fill", "Voice") }
                .opacity(0.45).accessibilityLabel("Voice Call")
            Button { joinNotice = "Join the group to start a call." } label: { circle("video.fill", "Video") }
                .opacity(0.45).accessibilityLabel("Video Call")
            Button { joinNotice = "Join the group to get its notifications." } label: { circle("ic_bell_off", "Mute") }
                .opacity(0.45).accessibilityLabel("Mute")
            Button { joinNotice = "Join the group to search its messages." } label: { circle("magnifyingglass", "Search") }
                .opacity(0.45).accessibilityLabel("Search")
            Menu {
                if !p.username.isEmpty, let url = URL(string: "https://fariin.com/\(p.username)") {
                    ShareLink(item: url) { Label("Share Group", systemImage: "square.and.arrow.up") }
                    Button { UIPasteboard.general.string = url.absoluteString } label: {
                        Label("Copy Link", systemImage: "doc.on.doc")
                    }
                }
            } label: { circle("ellipsis", "More") }
                .accessibilityLabel("More")
        }
        .tint(.primary)
    }

    private func circle(_ icon: String, _ label: String) -> some View {
        PosterActionIcon(icon: icon, onPhoto: false, label: label)
    }

    /// The members, owner and admins first, six shown and the rest behind Show All.
    private var membersCard: some View {
        let shown = allMembers ? p.members : Array(p.members.prefix(6))
        return VStack(alignment: .leading, spacing: 6) {
            Text(countLine)
                .font(.headline).foregroundStyle(.secondary)
                .padding(.leading, 16)
            VStack(spacing: 0) {
                ForEach(Array(shown.enumerated()), id: \.element.id) { i, m in
                    Button { if m.uid != me { profile = m } } label: {
                        HStack(spacing: 12) {
                            AvatarView(name: m.name, photoUrl: m.photoUrl, size: 40)
                            Text(m.uid == me ? "You" : m.name)
                                .foregroundStyle(.primary).lineLimit(1)
                            Spacer(minLength: 8)
                            if m.role != "member" {
                                Text(m.role == "owner" ? "owner" : "admin")
                                    .font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if i < shown.count - 1 { Divider().padding(.leading, 68) }
                }
                if !allMembers, p.members.count > 6 {
                    Divider().padding(.leading, 16)
                    Button { allMembers = true } label: {
                        Text("Show All").foregroundStyle(Color.fariinAction)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 16).frame(minHeight: 48)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .background(Color(.secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 24, style: .continuous))   // profileSurface's 24
        }
    }
}


/// A visitor's Storage Used (owner 2026-10-31): the real figure for what this phone already keeps of
/// the channel (posts read while visiting), measured the same way as the follower page, and handed to
/// it through `ChatMediaStorage.known` so Follow changes nothing in this row.
private struct VisitorStorageRow: View {
    let cid: String
    @State private var usage: ChatMediaStorage.Usage?

    init(cid: String) {
        self.cid = cid
        _usage = State(initialValue: ChatMediaStorage.known[cid])
    }

    var body: some View {
        ProfileInfoRow(title: "Storage Used", icon: "internaldrive",
                       value: usage.map { GroupInfoView.bytes($0.total) } ?? "") {
            ToastNotice.show("Follow this channel to manage what it keeps on this phone.")
        }
        .task(id: cid) {
            let msgs = ChatMediaStorage.messagesOnPhone(cid)
            let measured = await Task.detached(priority: .utility) { ChatMediaStorage.measure(msgs) }.value
            usage = measured
            ChatMediaStorage.known[cid] = measured
        }
    }
}
