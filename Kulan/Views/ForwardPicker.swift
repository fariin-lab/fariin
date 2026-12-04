import SwiftUI
import FirebaseFirestore

// Forward a message to one or more chats. Pick chats (multi-select), optionally add your own
// text, tap Send — the sheet closes INSTANTLY (owner's pick, the reference app model) and the re-sends
// run behind: each message re-encrypts for its target via ChatService.forwardMessage, then the
// added text follows as its own message. onQueued fires a "Sent to …" toast at close;
// onFailed reports a partial failure honestly instead of holding the sheet hostage.
struct ForwardPicker: View {
    let messages: [Message]           // one or many (bulk forward)
    let sourceCid: String
    var onSent: () -> Void = {}       // fired at close (e.g. exit selection mode)
    var onQueued: (String) -> Void = { _ in }   // toast label ("Sent to Adnan")
    var onFailed: () -> Void = {}     // something didn't arrive after the background run
    /// SHARING, not forwarding (owner 2026-10-18: Share Group opens this sheet, not the system one).
    /// The text goes out as the person's own new message: no "Forwarded" line, no forwarding switch.
    var isShare = false
    /// PICK ONE CHAT (owner 2026-11-06, Quote): a tap hands the chat back and closes the sheet; no
    /// composer, nothing is sent from here. The same list and the same "can't post there" refusals.
    var onPick: ((Conversation) -> Void)? = nil
    /// Quote's empty list: Create Channel pushed here (owner 2026-11-10).
    @State private var showNewChannel = false
    /// A one-tap pick has been made (Quote or a staged forward): further taps do nothing.
    @State private var picked = false

    /// Quote: choose where a channel post goes.
    init(pickOne onPick: @escaping (Conversation) -> Void) {
        self.messages = []
        self.sourceCid = ""
        self.onPick = onPick
    }

    // Single-message convenience (unchanged call sites).
    init(message: Message, sourceCid: String, onSent: @escaping () -> Void = {},
         onQueued: @escaping (String) -> Void = { _ in }, onFailed: @escaping () -> Void = {}) {
        self.messages = [message]; self.sourceCid = sourceCid
        self.onSent = onSent; self.onQueued = onQueued; self.onFailed = onFailed
    }
    /// Share a line of text (a group's invite link) to chats, through this same sheet.
    init(shareText: String, onQueued: @escaping (String) -> Void = { _ in }) {
        let me = AuthService.shared.uid ?? ""
        self.messages = [Message(id: "share-\(UUID().uuidString)",
                                 data: ["authorId": me, "text": shareText, "type": "text", "createdAt": Timestamp()],
                                 cid: "", crypto: Crypto.shared)]
        self.sourceCid = ""
        self.onQueued = onQueued
        self.isShare = true
    }
    init(messages: [Message], sourceCid: String, onSent: @escaping () -> Void = {},
         onQueued: @escaping (String) -> Void = { _ in }, onFailed: @escaping () -> Void = {}) {
        self.messages = messages; self.sourceCid = sourceCid
        self.onSent = onSent; self.onQueued = onQueued; self.onFailed = onFailed
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme   // send button tint matches the bubble colour
    @State private var repo = ConversationsRepository.shared
    @State private var query = ""
    @State private var selected = Set<String>()
    /// ONE TAP OPENS, SELECT FOR MANY: the list opens without circles. ⛔ A tap on a chat does NOT
    /// send (owner 2026-11-15, reversing his 2026-11-14 "one tap sends"): it opens that chat with
    /// the messages staged above the composer, and they go when Send is pressed there (`stage`).
    /// "Select" (top right) brings the circles back for sending to several chats with the comment
    /// box, which still sends from here.
    @State private var selectMode = false
    @State private var comment = ""
    @State private var refusedNote: String?
    /// The alert's title for refusedNote: "Can't send here" unless the chat-count limit set it.
    @State private var refusedTitle = "Can't send here"

    private var me: String { AuthService.shared.uid ?? "" }

    private var people: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // The SOURCE chat is offered too (owner's 416 report: "app won't show him to send since am
        // sending from he's chat") — forwarding back into the same chat re-surfaces an old photo,
        // and the references both allow it.
        let list = repo.conversations.filter { ((Flags.groupsEnabled && $0.isGroup) || !$0.otherUid(me).isEmpty) && (Flags.groupsEnabled || !$0.isGroup) }
            // Not a person I have blocked, and not a demo chat (audit, 2026-09-24). The thread takes
            // the composer away from a blocked chat, but this list still offered it, so a forward
            // walked round the block; a demo id is not a real conversation and every send to it fails.
            .filter { !$0.isBlockedByMe(me) && !DemoMode.isDemoConversation($0.id) }
            // Only where I can post (owner 2026-10-31): not a channel I only follow, not a group
            // that keeps me from sending.
            .filter { $0.canPostHere(me) }
            // 2026-09-24 decision D10: not an incoming request I have not answered. Sending into it
            // would accept it silently, and those chats are kept out of the main list anyway.
            .filter { MessageRequests.stance($0, myUid: me) != .incoming }
            // ⛔ QUOTE GOES TO CHANNELS AND GROUPS ONLY (owner 2026-11-10: "not from channel to
            // 1:1"). A quote is a post with my words over someone's post; sending it to one person
            // is what Share / Forward is for.
            .filter { onPick == nil || $0.isGroup }
        return (q.isEmpty ? list : list.filter { $0.displayName(me).lowercased().contains(q) })
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
    }

    // ⛔ NO "FORWARDING" PREVIEW — owner, 2026-09-29, with the reference's "Send to" sheet: "remove
    // the forwarding preview". The thumbnails-and-snippet header (his 416 ask) is gone; the sheet
    // is the people list alone.

    /// Second lines: the person's @handle from the on-disk cache (same source and rule as
    /// `NewChatView.loadHandles`: no network read, no handle = one-line row).
    @State private var handles: [String: String] = [:]

    /// ⛔ TWO SECTIONS — owner, 2026-09-29, the reference's "Frequently contacted" over "Recent
    /// chats". Same rule `NewChatView.frequent` uses for its own "Frequently contacted" (the most
    /// recent people; the app keeps no per-chat message count), five of them, and never the same
    /// chat twice: Recent chats starts where they stop. Only with enough chats for it to be a
    /// shortcut, and not while searching (one list of matches then).
    private var frequent: [Conversation] {
        guard query.trimmingCharacters(in: .whitespaces).isEmpty, people.count >= 8 else { return [] }
        return Array(people.filter { !$0.isGroup }.prefix(5))
    }
    private var recent: [Conversation] {
        let top = Set(frequent.map(\.id))
        return people.filter { !top.contains($0.id) }
    }

    /// The bottom bar IS the chat composer, on purpose.
    ///
    /// Send used to live in the top-right toolbar while the text field sat at the bottom, so you
    /// typed down here and then reached the whole height of the screen to send. the reference app and the
    /// apps copying it put send beside the text, and on that one detail they are simply right: your
    /// thumb is already there.
    ///
    /// But rather than reproduce their bar, this reuses OURS. Same capsule, same round glass send
    /// button, same tint as the message bubbles. A forward is you writing a message, so it should
    /// look like writing a message, and anyone who has used the app already knows this control.
    @ViewBuilder private var forwardComposer: some View {
        VStack(spacing: 8) {
            // WHO it is going to, as faces rather than a list of names. Every person already has a
            // colour of their own, so a row of circles is read at a glance where names have to be
            // read one at a time. It also survives picking eight people, which names do not.
            if selected.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: -8) {
                        ForEach(people.filter { selected.contains($0.id) }) { c in
                            AvatarView(name: c.displayName(me), photoUrl: c.displayPhoto(me), size: 28)
                                .avatarSquircle(c.isChannel)
                                .overlay(Circle().stroke(Color(uiColor: .systemBackground), lineWidth: 2))
                        }
                    }
                    .padding(.horizontal, 16)
                }
                .frame(height: 30)
            }
            HStack(spacing: 10) {
                TextField("Add a message…", text: $comment, axis: .vertical)
                    .lineLimit(1...4)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    // A filled capsule on the bar's own material, with a hairline, so it reads as a
                    // composer rather than a search field. A plain material capsule is exactly what
                    // iOS search looks like, and with search sitting under it the two were
                    // indistinguishable (owner screenshot).
                    .background(Color(uiColor: .secondarySystemBackground), in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
                Button { sendAll() } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 40, height: 40)
                        .liquidGlass(Circle(), interactive: true, tint: Theme.defaultBubble(scheme == .dark))
                }
                .accessibilityLabel("Send")   // audit 2026-11-26 (A10): was read as "Up Arrow"
            }
            .padding(.horizontal, 12)
        }
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.bar)
    }

    // Split out of `body`. With the composer and its avatar strip added, the whole thing in one
    // expression pushed the SwiftUI type-checker past giving up: it stopped inferring `Group`'s
    // content and reported that it could not convert a ContentUnavailableView to a TableColumn,
    // which says nothing about the real problem. Same reason ContactInfoView is split into layers.
    @ViewBuilder private var peopleList: some View {
        // Rounded cards with inset separators, grey section titles above them: the reference's
        // sheet is the system's own inset-grouped list, so this is that list, not a drawing of it.
        List {
            if !frequent.isEmpty {
                Section { ForEach(frequent) { row($0) } } header: { sectionTitle("Frequently contacted") }
            }
            Section {
                ForEach(recent) { row($0) }
            } header: {
                if !frequent.isEmpty { sectionTitle("Recent chats") }
            }
        }
        .listStyle(.insetGrouped)
        .task { await loadHandles() }
        // SWIPE THE LIST TO PUT THE KEYBOARD AWAY. There was no way out of it: this screen has no
        // Done button, and tapping a row picks that person rather than dismissing, so once the
        // message box had focus the keyboard stayed up over half the list (owner screenshot).
        // Interactive, so it follows the finger, the same gesture the chat itself uses.
        .scrollDismissesKeyboard(.interactively)
    }

    var body: some View {
        NavigationStack {
            Group {
                if people.isEmpty && onPick != nil {
                    // A way out, not a dead end (owner 2026-11-10): Create Channel opens the new
                    // channel screen here; once made, Back lands on this list with it to pick.
                    ContentUnavailableView {
                        Label("No channels or groups", systemImage: "quote.opening")
                    } description: {
                        Text("Quotes go to a channel you post in or a group. Create one to quote into it.")
                    } actions: {
                        Button("Create Channel") { showNewChannel = true }
                            .buttonStyle(.glassProminent).tint(Color.fariinAction)
                            .foregroundStyle(Color.onFariinAction)
                    }
                } else if people.isEmpty {
                    ContentUnavailableView("No other chats", systemImage: "paperplane",
                                           description: Text("Start another chat to forward into it."))
                } else {
                    peopleList
                }
            }
            // Shared link: its card starts loading while chats are being picked (owner
            // 2026-10-20: the shared message arrived late, waiting on the card at Send).
            .task { warmShareCard() }
            // PINNED UNDER THE TITLE. iOS 26 puts search at the BOTTOM by default, which landed it
            // directly beneath the message box and gave the screen two stacked input fields, so the
            // one you type into read as a second search bar (owner screenshot). Search belongs at the
            // top with the list it filters; the bottom belongs to the message you are sending.
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Search")
            // Add-your-own-text (owner's pick): appears once a chat is chosen; lands as its OWN
            // message right after the forwards, in every picked chat — never glued to a caption.
            .safeAreaInset(edge: .bottom) {
                if selectMode && !selected.isEmpty && onPick == nil { forwardComposer }
            }
            // "Send to", ✕ on the left — the reference's sheet (owner, 2026-09-29). Its right-hand
            // "New group" is not here: groups are switched off in this app (`Flags.groupsEnabled`),
            // and a button that leads nowhere is worse than none. The greyed "Send" that used to
            // sit there went with the preview; Send is the composer's, beside the text.
            .navigationTitle(onPick == nil ? "Send to" : "Quote in")
            .navigationDestination(isPresented: $showNewChannel) {
                NewChannelView(onOpen: { _ in showNewChannel = false }, embedded: true)
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") }.tint(.primary) }
                if onPick == nil {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(selectMode ? "Cancel" : "Select") {
                            withAnimation(.smooth(duration: 0.25)) {
                                selectMode.toggle()
                                if !selectMode { selected = [] }
                            }
                        }
                        .tint(.primary)
                    }
                }
            }
            .alert(refusedTitle, isPresented: Binding(get: { refusedNote != nil },
                                                          set: { if !$0 { refusedNote = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(refusedNote ?? "") }
        }
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary).textCase(nil)
    }

    private func row(_ c: Conversation) -> some View {
        let on = selected.contains(c.id)
        let handle = c.isGroup ? nil : handles[c.otherUid(me)]
        return Button { toggle(c.id) } label: {
            HStack(spacing: 12) {
                AvatarView(name: c.displayName(me), photoUrl: c.displayPhoto(me), size: 40)
                    .avatarSquircle(c.isChannel)   // a channel in its own shape (owner 2026-10-30)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(c.displayName(me)).font(.system(size: 17)).foregroundStyle(.primary)
                        if !c.isGroup { VerifiedMark(uid: c.otherUid(me), size: 13) }
                    }
                    .lineLimit(1)
                    if let handle {
                        Text("@\(handle)").font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                // `Color.primary`, NOT `Color.accentColor`: the accent reads the environment's
                // TINT, which anything up the tree can pull grey (owner's rule, 2026-08-16).
                // Pick-one (Quote) has no circles (owner 2026-11-06): a tap picks the chat at once,
                // so a tick to fill would be a step that is not there.
                if onPick == nil && selectMode {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // ⛔ TIGHTER ROWS — owner, 2026-09-29, the lines drawn beside each row: "chats have more
        // space". The list's own top/bottom inset on a two-line row made it ~74pt; the reference's
        // is ~51. Five above and below, 16 at the sides as before.
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        // The separator starts at the name, not under the photo (the reference's rows).
        .alignmentGuide(.listRowSeparatorLeading) { _ in 52 }
    }

    private func loadHandles() async {
        var found: [String: String] = [:]
        for c in people where !c.isGroup {
            let uid = c.otherUid(me)
            guard !uid.isEmpty, found[uid] == nil else { continue }
            if let p = await ProfileStore.shared.cachedPeer(uid), !p.handle.isEmpty { found[uid] = p.handle }
        }
        if !found.isEmpty { handles = found }
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id); return }
        // A group that would refuse what is being sent says so here, instead of a bubble that
        // fails after the sheet is gone (audit 2026-10-20).
        if let c = repo.conversations.first(where: { $0.id == id }), let why = refusal(in: c) {
            refusedTitle = "Can't send here"
            refusedNote = why
            return
        }
        if let onPick, let c = repo.conversations.first(where: { $0.id == id }) {
            guard takePick() else { return }
            // Quote into the chat on screen: nothing to open, the sheet just slides away.
            if AppRouter.shared.activeChatId == c.id {
                dismiss()
                onPick(c)
            } else {
                // Another chat: startQuote sets pendingChatId; it is opened under this sheet first.
                openUnderSheet(cid: c.id) { onPick(c) }
            }
            return
        }
        // Not selecting: this one chat opens with the messages staged over its composer; nothing
        // goes out until Send there (owner 2026-11-15).
        if !selectMode {
            stage(in: id)
            return
        }
        // Remote limit (flags 2026-11-13, forwardChatsAtOnce): how many chats one forward may go to.
        // 0 (the default, owner 2026-11-13) = no limit. Said here, at the tick that would pass it.
        let most = Limits.forwardChatsAtOnce
        if most > 0, selected.count >= most {
            refusedTitle = "Too many chats"
            refusedNote = "You can forward to up to \(most) chats at once."
            return
        }
        selected.insert(id)
    }

    /// Why this group would not take these messages from me, or nil when it would.
    private func refusal(in c: Conversation) -> String? {
        guard c.isGroup else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        if !c.canSend(me, now: now) || c.groupMod.blocksSending() {
            return "You can't send messages in \(c.displayName(me))."
        }
        // Slow mode (groups audit review 2026-10-26): each forward is its own message, and the server
        // removes a second one inside the wait, so it is refused here instead of vanishing later.
        if c.slowsMember(me) {
            if messages.count > 1 { return "Slow mode is on in \(c.displayName(me)). Forward one message at a time." }
            let wait = c.slowWaitFromSummary(me, now: now)
            if wait > 0 { return "Slow mode is on in \(c.displayName(me)). You can send your next message in \(Conversation.slowWaitText(wait))." }   // audit A13
        }
        guard !isShare else { return nil }
        for m in messages {
            guard let kind = Self.sendKind(of: m), !c.maySend(kind, me) else { continue }
            let verb = kind == .location ? "is" : "are"
            return "\(kind.label) \(verb) off in \(c.displayName(me))."
        }
        return nil
    }

    private static func sendKind(of m: Message) -> Conversation.SendKind? {
        if m.isSticker { return .stickers }
        if m.isGif { return .gifs }
        if m.isVideo { return .videos }
        if m.isImage { return .photos }
        if m.isAudio { return .voice }
        if m.isFile { return .files }
        if m.poll != nil { return .polls }
        if m.locationCard != nil { return .location }
        if LinkPreviewService.firstURL(in: m.text) != nil { return .links }
        return nil
    }

    /// Fire-and-forget: the service caches the card, so Send finds it ready. Once per URL there.
    private func warmShareCard() {
        guard isShare, let text = messages.first?.text,
              let url = LinkPreviewService.firstURL(in: text) else { return }
        Task { _ = await LinkPreviewService.shared.draft(for: url) }
    }

    /// ⛔ ONE TAP STAGES, IT DOES NOT SEND (owner 2026-11-15, reversing his 2026-11-14 "one tap
    /// sends"). The sheet closes, the chat opens, and the messages wait above its composer like a
    /// reply card ("Forward message", the first one's sender and a line of it, an X). The chat's
    /// Send forwards them through `ForwardRun`, the same path as below, and whatever was typed goes
    /// right after as its own message. The hand-off is `AppRouter.pendingForward`, spent by that
    /// chat's ThreadView (or at once, via `.forwardStaged`, when that chat is already on screen).
    private func stage(in id: String) {
        // Same last door as sendAll: the No Forwarding switch may have come on while this was open.
        guard isShare || !ChatRestrictions.isOn(.noForwarding, cid: sourceCid) else { return }
        if !isShare, AppFeature.refused(.forwarding) { return }   // panel switch (owner 2026-12-04)
        guard let c = repo.conversations.first(where: { $0.id == id }) else { return }
        guard takePick() else { return }
        let src = sourceCid
        let srcConv = repo.conversations.first { $0.id == src }
            ?? ChannelFollows.shared.conversations.first { $0.id == src }
        let first = messages.min { $0.createdAt < $1.createdAt }
        let from = first.map { Self.senderName(of: $0, in: srcConv, me: me) } ?? ""
        let router = AppRouter.shared
        let stagedAt = Date()
        router.pendingForward = StagedForward(cid: id, messages: messages, sourceCid: src,
                                              isShare: isShare, senderName: from, at: stagedAt)
        // Not taken by its chat within the open: it goes, so it cannot turn up later by surprise
        // (a quiet copy of the chat skips it, and the old rule kept it for a minute).
        DispatchQueue.main.asyncAfter(deadline: .now() + StagedForward.takeWindow) {
            if let f = router.pendingForward, f.cid == id, f.at == stagedAt { router.pendingForward = nil }
        }
        onSent()
        if router.activeChatId == id {
            // That chat is already on screen (the source chat itself, most often): no navigation,
            // the sheet slides away and the card appears on the composer behind it.
            dismiss()
            NotificationCenter.default.post(name: .forwardStaged, object: nil)
        } else {
            // The same sequence as Quote's pick (`openUnderSheet`): the chat is pushed on top of the
            // one this was opened from, so Back returns to the source chat.
            openUnderSheet(cid: id) {
                router.pendingChatName = c.displayName(me)
                router.pendingChatPhoto = c.displayPhoto(me)
                router.pendingChatPush = true
                router.pendingChatId = id
            }
        }
    }

    /// ⛔ THE CHOSEN CHAT IS OPEN BEFORE THIS SHEET LEAVES (owner 2026-11-15, the reference app's
    /// order: it puts the target chat under the picker, then takes the picker away). `request`
    /// sets `pendingChatId` (+ push); MainShell sees `pendingChatImmediateCid`, pushes the chat
    /// without animation right under this sheet, and a turn later runs `afterImmediatePush`, our
    /// normal animated dismiss, so the sheet slides down over a chat already drawn with its
    /// staged card. Before: the sheet went first and MainShell waited for it (`clearCovers`),
    /// which was a visible stop on the source chat. If nothing takes the intent (no chat-list
    /// stack mounted), the sheet still closes after half a second instead of staying up.
    /// ONE PICK PER SHEET (review 2026-11-15): a second fast tap, while the first is still opening
    /// its chat, would push a second chat and stage / call onSent twice. False = already picked.
    private func takePick() -> Bool {
        guard !picked, AppRouter.shared.immediateToken == nil else { return false }
        picked = true
        return true
    }

    private func openUnderSheet(cid: String, _ request: () -> Void) {
        let router = AppRouter.shared
        let close = dismiss
        let token = UUID()
        router.afterImmediatePush = { close() }
        router.pendingChatImmediateCid = cid
        router.immediateToken = token
        request()
        // Nobody took it (no chat-list stack listening): close the sheet and drop the whole
        // intent, so neither the chat nor its staged card turns up later by surprise.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard router.immediateToken == token else { return }
            router.takeImmediate()
            if router.pendingChatId == cid {
                router.pendingChatId = nil
                router.pendingChatPush = false
                router.pendingChatName = nil
                router.pendingChatPhoto = nil
            }
            if router.pendingForward?.cid == cid { router.pendingForward = nil }
            if router.pendingQuote?.cid == cid { router.pendingQuote = nil }
            close()
        }
    }

    /// Who the staged card names: "You" for my own message, the channel for a channel post, the
    /// member in a group, the other person in a 1:1. Empty when the source chat is not at hand.
    private static func senderName(of m: Message, in src: Conversation?, me: String) -> String {
        if m.authorId == me { return "You" }
        guard let src else { return "" }
        if src.isChannel { return src.displayName(me) }
        if src.isGroup { return src.names[m.authorId] ?? "" }
        return src.displayName(me)
    }

    private func sendAll() {
        // Disable Sharing › No Forwarding (owner, 2026-10-03): every Forward button hides already;
        // this is the last door, for a sheet opened just before the switch was turned on.
        guard isShare || !ChatRestrictions.isOn(.noForwarding, cid: sourceCid) else { return }
        if !isShare, AppFeature.refused(.forwarding) { return }   // panel switch (owner 2026-12-04)
        let targets = selected
        let note = comment.trimmingCharacters(in: .whitespacesAndNewlines)
        // A note is a second message: a slowed group would remove one of the two.
        if !note.isEmpty, let slow = repo.conversations.first(where: { targets.contains($0.id) && $0.slowsMember(me) }) {
            refusedTitle = "Can't send here"
            refusedNote = "Slow mode is on in \(slow.displayName(me)). Send without a comment, or send the comment later."
            return
        }
        // Remote limit forwardChatsAtOnce (0 = no limit): the last door, for a limit lowered while
        // the sheet was open with more chats ticked.
        let most = Limits.forwardChatsAtOnce
        if most > 0, targets.count > most {
            refusedTitle = "Too many chats"
            refusedNote = "You can forward to up to \(most) chats at once."
            return
        }
        let src = sourceCid
        let queued = onQueued
        onSent()
        // ⛔ ONE OTHER CHAT: THE SHEET GOES AT ONCE, NOT SLIDING (owner 2026-11-14, screen recording:
        // the sheet slid away, he sat on the source chat ~0.75 s, THEN the target opened with the
        // forward already in it). The open below goes through MainShell.clearCovers, which waits
        // (PresentationGate.whenClear) for any sheet still being dismissed before it touches the
        // path, because a chat pushed under a sliding sheet never got its appearance. That wait was
        // the whole stop. Taken down without animation the sheet is gone on the next tick, so the
        // gate opens at once and the target chat arrives with its pending bubble already drawn,
        // the reference app's feel. Several chats (toast, stay put) and forwarding into the chat
        // you are in (no navigation) keep the normal slide.
        if targets.count == 1, let only = targets.first, only != src {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { dismiss() }
        } else {
            dismiss()
        }
        // OPTIMISTIC BUBBLES FIRST (inside ForwardRun.start, before it returns), before the
        // navigation below, so the target chat's repository finds them the moment it starts.
        ForwardRun.start(messages: messages, sourceCid: src, targets: targets,
                         notes: note.isEmpty ? [] : [note], isShare: isShare, onFailed: onFailed)
        // the reference app model (owner's 416 report: "i still land on where i sent from"): forwarding to
        // ONE chat lands you IN that chat — watching your forward arrive IS the confirmation, so no
        // toast there. Several chats can't all be landed in → stay put, the toast confirms instead.
        // Same route a banner tap uses; MainShell foregrounds Chats and pushes.
        if targets.count == 1, let cid = targets.first {
            // Forwarding back into the chat you're standing in needs no navigation and no toast —
            // the sheet closes and the forward lands in front of you.
            if cid != src, let c = repo.conversations.first(where: { $0.id == cid }) {
                AppRouter.shared.pendingChatName = c.displayName(me)
                AppRouter.shared.pendingChatPhoto = c.displayPhoto(me)
                AppRouter.shared.pendingChatId = cid
            }
        } else {
            queued("Sent to \(targets.count) chats")
        }
    }
}

/// Messages waiting above one chat's composer to be forwarded there (owner 2026-11-15): set by a
/// one-chat tap in `ForwardPicker`, carried by `AppRouter.pendingForward`, then held by that chat's
/// ThreadView until Send, its X, or leaving the chat. In memory only.
struct StagedForward {
    let cid: String
    let messages: [Message]
    let sourceCid: String
    /// Sharing a line of text (a group's invite link): it goes as my own message, no "Forwarded".
    let isShare: Bool
    /// The first message's sender, for the card ("You", a person, a channel). May be empty.
    let senderName: String
    /// When it was staged: a hand-off that never reached its chat goes stale (see ThreadView).
    let at: Date
    /// How long the hand-off waits for its chat to take it, from the pick. After that the picker
    /// clears `AppRouter.pendingForward`, and a chat never accepts an older one.
    static let takeWindow: TimeInterval = 5
}

extension Notification.Name {
    /// A forward was staged for the chat already on screen: its ThreadView takes
    /// `AppRouter.pendingForward` now, since it will not appear again to do it on its own.
    static let forwardStaged = Notification.Name("AppRouter.forwardStaged")
    /// "Record voice message" for the chat already on screen (bug hunt K-70): its ThreadView takes
    /// `AppRouter.pendingVoiceNoteCid` now.
    static let voiceNoteStaged = Notification.Name("AppRouter.voiceNoteStaged")
}

/// The forward itself, shared by the picker's Send (several chats, or one with a comment) and a
/// chat's Send for a staged forward. Each message is re-sent through ChatService.forwardMessage
/// (which keeps the instant and server-sealed paths); `notes` follow in each chat as their own
/// messages, after the forwards. The optimistic bubbles are parked in PendingOutbox before this
/// returns, so a caller that navigates afterwards lands on a chat that already shows them.
@MainActor enum ForwardRun {
    static func start(messages: [Message], sourceCid: String, targets: Set<String>, notes: [String],
                      isShare: Bool, noteBold: [NSRange] = [], noteLinks: [TextLink] = [],
                      onFailed: @escaping () -> Void) {
        let me = AuthService.shared.uid ?? ""
        // Oldest first so forwarded messages land in the same order they were sent.
        let ordered = messages.sorted { $0.createdAt < $1.createdAt }
        let src = sourceCid
        // The group or channel each message comes from (owner 2026-11-10, "Forwarded from"): read
        // here, where the chat lists are, and handed to the bubble and the send alike.
        let srcConv = ConversationsRepository.shared.conversations.first { $0.id == src }
            ?? ChannelFollows.shared.conversations.first { $0.id == src }
        let sources: [String: ForwardSource] = isShare ? [:] : ordered.reduce(into: [:]) {
            $0[$1.id] = ForwardSource.of($1, in: srcConv, me: me)
        }
        let failed = onFailed
        // Why a forward needed optimistic bubbles at all: a normal send shows its bubble instantly
        // from the bytes already on the phone, but a forward went straight to ChatService and showed
        // NOTHING until a download, a decrypt, a re-encrypt and an upload had all finished. You
        // landed in the chat and watched an empty space (owner report). The bubble now appears
        // immediately and the real message replaces it in place, matched on this clientId.
        // THE POSTER, RESOLVED ONCE, BEFORE THE BUBBLES ARE BUILT.
        //
        // A forwarded copy carries the ORIGINAL message's `thumbUrl` and `thumbEnc`, and those were
        // sealed for the SOURCE conversation. The bubble renders with `SecureImageView(..., cid: cid)`
        // where cid is the TARGET chat, so it tries to open the source chat's thumbnail with the
        // target chat's key and cannot. The picture only appeared if the bytes happened to be sitting
        // in the cache already, and otherwise the bubble stayed blank until the real message came
        // back — which is the late draw the owner saw when forwarding a video.
        //
        // Handing the copy a LOCAL thumbnail sidesteps the key entirely, and it is what every other
        // optimistic bubble in the app already does: draw from bytes the phone is holding. A cache
        // miss changes nothing, so this can only ever make the bubble earlier.
        var posters: [String: Data] = [:]        // message id -> jpeg for the pending bubble
        var albumPosters: [String: [Data]] = [:] // message id -> one jpeg per album tile
        for m in ordered {
            // AN ALBUM HITS THE SAME WALL ONCE PER TILE. Every AlbumItem carries its own `enc`,
            // sealed for the source conversation, so a forwarded four-photo album had four thumbnails
            // it could not open and sat blank until the server echo — the owner timed it at 10.65s.
            // The single-message fix above did nothing for these, because an album's pictures are in
            // `album[i].imageUrl`, not in `thumbUrl`/`imageUrl`.
            if m.isAlbum, m.localAlbum.isEmpty, !m.album.isEmpty {
                var tiles: [Data] = []
                var gotAny = false
                for item in m.album {
                    if let ui = DiskImageCache.shared.smallImageSync(item.imageUrl),
                       let jpeg = ui.jpegData(compressionQuality: 0.8) {
                        tiles.append(jpeg); gotAny = true
                    } else {
                        // A miss stays a hole of the RIGHT LENGTH. The grid sizes itself from
                        // localAlbum.count once that array exists, and the tile falls through to the
                        // encrypted path on its own because UIImage(data:) of nothing is nil. So a
                        // partly-cached album draws the tiles it has and waits only for the rest.
                        tiles.append(Data())
                    }
                }
                if gotAny { albumPosters[m.id] = tiles }
                continue
            }
            guard m.localImageData == nil,
                  let url = m.thumbUrl ?? m.imageUrl, !url.isEmpty,
                  let ui = DiskImageCache.shared.smallImageSync(url),
                  let jpeg = ui.jpegData(compressionQuality: 0.8) else { continue }
            posters[m.id] = jpeg
        }

        var ids: [String: [String]] = [:]   // cid -> clientIds, so a failure can clear the right ones
        // The SOURCE chat used to be skipped here. The outbox is drained once when a repository
        // starts, so a bubble parked for the chat you are already standing in was never claimed and
        // a forward back into your own chat drew only when the server echoed — the one case where a
        // forward felt slower than a normal photo send, and the case people hit most, because the
        // chat you are reading is the obvious thing to forward into. PendingOutbox.didAdd now tells
        // an open chat to claim it, so every target is treated the same.
        for cid in targets {
            for m in ordered {
                let clientId = UUID().uuidString
                var p = m
                p.clientId = clientId
                p.authorId = me
                p.createdAt = Date()
                p.sendState = .sending
                // The same rule the real send uses, so the bubble never flips when it lands.
                p.forwarded = !isShare && ChatService.isForward(m, from: src, to: cid)
                p.forwardSource = p.forwarded ? sources[m.id] : nil
                p.reactions = [:]     // reactions belong to the ORIGINAL message, not this copy
                p.replyTo = nil       // and so does whatever it was replying to over there
                // A Scratch Card's cover only where the real forward keeps it (the same rule as
                // `ChatService.forwardScratch`: Plus on, not a channel), so the bubble never flips.
                if p.scratch != nil, isShare || p.viewOnce || ScratchCard.sendState != .on
                    || Conversation.Right.isChannel(cid) { p.scratch = nil }
                if p.localImageData == nil { p.localImageData = posters[m.id] }
                if p.localAlbum.isEmpty, let tiles = albumPosters[m.id] { p.localAlbum = tiles }
                // An article goes as its post link with its card (2026-12-01, F1,
                // `ChatService.forwardArticle`): its bubble waits as that, never as the old-app photo.
                if m.article != nil, !isShare, !src.contains("_") {
                    var link = Message(localText: ChatService.articleLink(cid: src, aid: m.id), authorId: me,
                                       clientId: clientId, replyTo: nil, sendState: .sending)
                    link.quoteId = ""
                    link.forwarded = p.forwarded
                    link.forwardSource = p.forwardSource
                    p = link
                }
                // In flight until the loop below is done with it, and never retried as a plain
                // photo from its poster (`MediaSend.noteForwardQueued`, bug 9). Before the bubble
                // exists, so no sweep or retry can see it unclaimed. Shares go through sendText
                // and are not filed (nothing would take them out again).
                if !isShare { MediaSend.shared.noteForwardQueued(clientId) }
                PendingOutbox.add(p, to: cid)
                ids[cid, default: []].append(clientId)
            }
        }

        // MESSAGE STATISTICS (owner 2026-11-19): a channel post's forwards are told to the server
        // (groups:notePostShare), since the forwarded copy is sealed and it sees no share otherwise.
        let srcIsChannel = !isShare && srcConv?.isChannel == true
        Task {
            var anyFailed = false
            var landed: [String: [String]] = [:]   // post id -> chats it reached
            // A shared link carries its card, as a pasted one does (owner 2026-10-19: Share Group
            // arrived as a bare link). Looked up once for every chat, the way Send Contact does it.
            var sharePreview: ChatService.OutgoingLinkPreview?
            // Warmed when the sheet opened; at most two seconds more, then the link goes without it.
            if isShare, let text = ordered.first?.text, let url = LinkPreviewService.firstURL(in: text),
               let d = await LinkPreviewService.draft(for: url, within: 2) {
                sharePreview = ChatService.OutgoingLinkPreview(url: d.url.absoluteString, title: d.title,
                                                               desc: d.desc, imageJPEG: d.imageJPEG)
            }
            for cid in targets {
                for (i, m) in ordered.enumerated() {
                    // Same clientId the bubble above carries, so the echo lands ON it.
                    let clientId = ids[cid]?[i]
                    do {
                        if isShare {
                            try await ChatService.sendText(cid: cid, text: m.text, clientId: clientId,
                                                           preview: sharePreview, forwarded: false)
                        } else if let clientId {
                            // ⛔ REGISTERED WITH MediaSend, like a send from the composer (owner
                            // 2026-11-11: X on a forwarded video still uploading only hid the bubble,
                            // and the video arrived anyway once the upload finished). This loop called
                            // forwardMessage bare, so the X had no task to cancel and no send ever
                            // looked at the cancel mark. Checked and registered in one main-actor hop,
                            // so an X tapped while an earlier item was still going skips this one.
                            let task: Task<Void, Error>? = await MainActor.run {
                                if MediaSend.shared.wasCancelled(clientId) { return nil }
                                let t = Task.detached(priority: .userInitiated) {
                                    try await ChatService.forwardMessage(m, from: src, to: cid, clientId: clientId,
                                                                         source: sources[m.id])
                                }
                                MediaSend.shared.register(clientId, t)
                                return t
                            }
                            guard let task else { throw CancellationError() }
                            try await task.value
                            await MainActor.run { MediaSend.shared.finish(clientId) }
                            if srcIsChannel { landed[m.id, default: []].append(cid) }
                        } else {
                            try await ChatService.forwardMessage(m, from: src, to: cid, clientId: nil,
                                                                 source: sources[m.id])
                            if srcIsChannel { landed[m.id, default: []].append(cid) }
                        }
                    }
                    catch {
                        // The user's X, not a failure: no "failed" bubble, no error toast. If the
                        // message document was already written, take it down (same as the composer's
                        // runRegisteredSend), or the receiver keeps a bubble that never loads.
                        if let clientId {
                            let cancelled = await MainActor.run { () -> Bool in
                                let c = MediaSend.shared.wasCancelled(clientId)
                                if c, let announced = MediaSend.shared.announcedId(clientId) {
                                    Task { await ChatService.cancelAnnounced(cid: cid, messageId: announced) }
                                }
                                MediaSend.shared.finish(clientId)
                                return c
                            }
                            if cancelled {
                                PendingOutbox.remove(clientId: clientId)
                                continue
                            }
                        }
                        anyFailed = true
                        // Nothing is coming to replace this one. Clear it from BOTH places: the chat
                        // if it is already open, and the outbox if it has never been opened, or the
                        // user would meet a bubble stuck on "sending" whenever they got there.
                        if let clientId { PendingOutbox.markFailed(clientId: clientId) }
                    }
                }
                // Added text: its OWN message(s), right after the forwards, never glued to a caption.
                // A one-bubble note keeps its bold and links (2026-11-19 review: they were dropped).
                let keepFormat = notes.count == 1
                for note in notes where !note.isEmpty {
                    do { try await ChatService.sendText(cid: cid, text: note,
                                                        bold: keepFormat ? noteBold : [], links: keepFormat ? noteLinks : []) }
                    catch { anyFailed = true }
                }
            }
            for (mid, chats) in landed { PostStats.noteShare(cid: src, mid: mid, to: chats) }
            if anyFailed { await MainActor.run { failed() } }
        }
    }
}


extension Conversation {
    /// ⛔ ONLY CHATS I CAN POST IN (owner 2026-10-31: Share and Forward listed channels he only
    /// follows and groups that keep him from sending). A 1:1 always; a channel only for its own
    /// people (the admins, who are its members; followers are not); a group when it lets me send
    /// right now (announcement mode, a restriction on me, the platform's hold).
    func canPostHere(_ me: String) -> Bool {
        guard isGroup else { return true }
        if isChannel && !users.contains(me) { return false }
        let now = Date().timeIntervalSince1970 * 1000
        return canSend(me, now: now) && !groupMod.blocksSending()
    }
}
