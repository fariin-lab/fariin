import SwiftUI

// "Add people" from a connected 1:1 call: pick who joins, and the call moves onto a multi-person
// call with them (CallService.moveToGroup). Same people source as New Group and the forward
// picker (my 1:1 chats, no blocked, no demo, no unanswered requests), the reference app's layout:
// count under the title, selected faces in a strip, "Frequently contacted", then A–Z with an index.
struct AddPeopleSheet: View {
    let alreadyIn: Set<String>
    let onAdd: ([CallMember]) -> Void
    /// The bottom button. A link call sends the link instead of adding to a member list.
    let actionTitle: String
    /// Audit M-103, 2026-10-07: the second line of a row that cannot be picked, per uid ("Left",
    /// "Didn't join", "Removed from this call"). Without one an `alreadyIn` row says "In this call",
    /// which it used to say for everyone ever invited, here or not.
    let notes: [String: String]
    /// Audit M-102, 2026-10-07: people who cannot be picked and are not in the call (the owner
    /// removed them). Not counted toward the call's size; one of them in an add made it all fail.
    let unavailable: Set<String>
    /// ⛔ CALL LINK'S ADD PEOPLE (owner 2026-10-23, two screenshots of the reference): "N/30" under
    /// the title, search "Name or @username", the picked people as chips, a green
    /// "+ Add to call" button. Nil = the ad-hoc look the owner chose on 2026-10-07, unchanged.
    /// The number is the cap on people in the call, the invited counted in.
    let linkCap: Int?
    /// A group chat's call (owner 2026-10-28): the people to choose from are the group's members,
    /// not my 1:1 chats. Nil = my chats, as before.
    let candidates: [CallMember]?

    init(alreadyIn: Set<String>, notes: [String: String] = [:], unavailable: Set<String> = [],
         actionTitle: String = "Add to call", linkCap: Int? = nil, candidates: [CallMember]? = nil,
         onAdd: @escaping ([CallMember]) -> Void) {
        self.alreadyIn = alreadyIn.filter { !$0.isEmpty }
        self.notes = notes
        self.unavailable = unavailable.subtracting(alreadyIn)
        self.actionTitle = actionTitle
        self.linkCap = linkCap
        self.candidates = candidates
        self.onAdd = onAdd
    }

    private var cap: Int { linkCap ?? Self.maxInCall }

    /// Audit M-151, 2026-10-07: what I call this person on my own screen. A private contact name
    /// is shown here but never sent: `member(_:)` carries the profile name, because the people I
    /// add are written into the shared call doc that everyone in the call reads.
    private func shown(_ p: CallMember) -> String {
        ContactNames.shared.name(for: p.uid) ?? p.name
    }

    /// Everyone in the call, the people already in it included. Matches the ad-hoc room's cap.
    static let maxInCall = 31

    @Environment(\.dismiss) private var dismiss
    @State private var repo = ConversationsRepository.shared
    @State private var query = ""
    @State private var selected: [CallMember] = []     // in the order they were picked
    @State private var found: [CallMember] = []        // a full @username typed into search
    @State private var abouts: [String: String] = [:]  // uid -> about line, cache only

    private var me: String { AuthService.shared.uid ?? "" }
    private var total: Int { alreadyIn.count + selected.count }

    /// My 1:1 chats, newest first, under the same filters the forward picker uses.
    private var chats: [Conversation] {
        repo.conversations
            .filter { !$0.isGroup && !$0.otherUid(me).isEmpty && !$0.isCleared(me) }
            .filter { !$0.isBlockedByMe(me) && !DemoMode.isDemoConversation($0.id) }
            .filter { MessageRequests.stance($0, myUid: me) != .incoming }
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
    }

    private func member(_ c: Conversation) -> CallMember {
        // The profile name (see `shown`), the same fallback `Conversation.name(for:)` uses.
        let other = c.otherUid(me)
        return CallMember(uid: other, name: c.names[other] ?? "User", photoUrl: c.photoUrl(for: me))
    }

    /// One entry per person, newest chat first.
    private var people: [CallMember] {
        var seen = Set<String>()
        if let candidates {
            return candidates.filter { !$0.uid.isEmpty && $0.uid != me && seen.insert($0.uid).inserted }
        }
        return chats.map { member($0) }.filter { seen.insert($0.uid).inserted }
    }

    private var blockedUids: Set<String> {
        Set(repo.conversations.filter { !$0.isGroup && $0.isBlockedByMe(me) }.map { $0.otherUid(me) })
    }

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespaces) }

    /// The app keeps no per-chat message count, so "frequently" is the most recent people, as in
    /// the forward picker and New Message.
    private var frequent: [CallMember] {
        // A group's members are listed A-Z only: "frequently contacted" means nothing there.
        trimmedQuery.isEmpty && candidates == nil ? Array(people.prefix(7)) : []
    }

    private var matches: [CallMember] {
        let q = trimmedQuery.lowercased()
        let local = people.filter { shown($0).lowercased().contains(q) || $0.name.lowercased().contains(q) }
        let localIds = Set(local.map(\.uid))
        return local + found.filter { !localIds.contains($0.uid) }
    }

    private static func letter(_ name: String) -> String {
        let folded = name.trimmingCharacters(in: .whitespaces)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard let ch = folded.first?.uppercased(), ch.count == 1,
              let scalar = ch.unicodeScalars.first, ("A"..."Z").contains(String(scalar)) else { return "#" }
        return ch
    }

    private struct AZSection: Identifiable {
        let letter: String
        let people: [CallMember]
        var id: String { letter }
    }

    /// A–Z sections, "#" last.
    private var sections: [AZSection] {
        let grouped = Dictionary(grouping: people) { Self.letter(shown($0)) }
        return grouped.keys
            .sorted { ($0 == "#" ? "~" : $0) < ($1 == "#" ? "~" : $1) }
            .map { key in AZSection(letter: key, people: grouped[key, default: []].sorted { shown($0).lowercased() < shown($1).lowercased() }) }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if !selected.isEmpty { if linkCap != nil { chipStrip } else { selectedStrip } }
                    if !trimmedQuery.isEmpty {
                        Section {
                            if matches.isEmpty {
                                Text("No one found").foregroundStyle(.secondary)
                            }
                            ForEach(matches) { row($0) }
                        }
                    } else if people.isEmpty {
                        Text(candidates != nil ? "Everyone in the group is already here."
                                               : "Chat with someone first to add them here.").foregroundStyle(.secondary)
                    } else {
                        if !frequent.isEmpty {
                            Section { ForEach(frequent) { row($0) } } header: { sectionTitle("Frequently contacted") }
                        }
                        ForEach(sections) { s in
                            Section { ForEach(s.people) { row($0) } } header: { sectionTitle(s.letter) }
                                .id("az-\(s.letter)")
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .scrollDismissesKeyboard(.interactively)
                .overlay(alignment: .trailing) {
                    if trimmedQuery.isEmpty, !people.isEmpty {
                        letterIndex(sections.map(\.letter)) { l in
                            proxy.scrollTo("az-\(l)", anchor: .top)
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: linkCap != nil ? "Name or @username"   // the link picker's (owner 2026-10-23)
                                                : "Name or username")   // the app's own wording (NewGroupView); there are no numbers here
            .safeAreaInset(edge: .bottom) { addButton }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // A plain title. The count lives on the members section, the way NewGroupView says
                // "Members · N", not as a fraction under the title (owner, 2026-10-07).
                ToolbarItem(placement: .principal) {
                    if let linkCap {
                        VStack(spacing: 0) {
                            Text("Add people").font(.system(size: 17, weight: .semibold))
                            Text("\(total)/\(linkCap)").font(.system(size: 13)).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    } else {
                        Text("Add people").font(.system(size: 17, weight: .semibold))
                    }
                }
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarTrailing) { CloseXButton { dismiss() } }
                        .sharedBackgroundVisibility(.hidden)   // don't double-wrap the glass X
                } else {
                    ToolbarItem(placement: .topBarTrailing) { CloseXButton { dismiss() } }
                }
            }
            .task { await loadAbouts() }
            .onChange(of: query) { _, q in lookUp(q) }
        }
    }

    // MARK: - Pieces

    private var selectedStrip: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    ForEach(selected) { p in
                        VStack(spacing: 4) {
                            ZStack(alignment: .topTrailing) {
                                AvatarView(name: shown(p), photoUrl: p.photoUrl, size: 52)
                                Button { selected.removeAll { $0.uid == p.uid } } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 18))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .gray)
                                }
                                .buttonStyle(.plain)
                                .offset(x: 4, y: -4)
                            }
                            Text(shown(p)).font(.caption2).lineLimit(1).frame(width: 56)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        } header: {
            sectionTitle(total >= Self.maxInCall ? "Members · \(total) max" : "Members · \(total)")
        }
    }

    /// The link picker's picked people: one row of chips (face, name, x), as the reference has it.
    private var chipStrip: some View {
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(selected) { p in
                        Button { selected.removeAll { $0.uid == p.uid } } label: {
                            HStack(spacing: 6) {
                                AvatarView(name: shown(p), photoUrl: p.photoUrl, size: 26)
                                Text(shown(p)).font(.system(size: 15)).foregroundStyle(.primary).lineLimit(1)
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.leading, 3).padding(.trailing, 10)
                            .frame(height: 32)
                            .background(Capsule().fill(Color(.tertiarySystemFill)))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(shown(p))")
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s).font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary).textCase(nil)
    }

    private func row(_ p: CallMember) -> some View {
        let inCall = alreadyIn.contains(p.uid)
        let locked = inCall || unavailable.contains(p.uid)
        let on = inCall || selected.contains { $0.uid == p.uid }
        let note: String? = notes[p.uid] ?? (inCall ? "In this call" : nil)
        return Button { toggle(p) } label: {
            HStack(spacing: 12) {
                AvatarView(name: shown(p), photoUrl: p.photoUrl, size: 40)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Text(shown(p)).font(.system(size: 17)).foregroundStyle(.primary)
                        VerifiedMark(uid: p.uid, size: 13)
                    }
                    .lineLimit(1)
                    if locked, let note {
                        Text(note).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    } else if let about = abouts[p.uid] {
                        Text(about).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                // The app's own tick (NewGroupView): the accent is white-or-black here, never a
                // brand green (owner, 2026-10-07: "this page looks like the other app").
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(on ? Color.primary : Color.secondary)
                    .opacity(locked ? 0.5 : 1)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(locked)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 28))   // clear of the index
        .alignmentGuide(.listRowSeparatorLeading) { _ in 52 }
    }

    /// The right-hand letters. A drag that starts on them runs through the list the way the
    /// system's own contacts index does; a tap is a drag of zero length.
    private func letterIndex(_ letters: [String], go: @escaping (String) -> Void) -> some View {
        let rowH: CGFloat = 16
        return VStack(spacing: 0) {
            ForEach(letters, id: \.self) { l in
                Text(l).font(.system(size: 11, weight: .semibold)).foregroundStyle(.primary)   // as NewChatView's index
                    .frame(width: 20, height: rowH)
            }
        }
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 0).onChanged { v in
            guard !letters.isEmpty else { return }
            let i = min(max(Int(v.location.y / rowH), 0), letters.count - 1)
            go(letters[i])
        })
        .padding(.trailing, 2)
    }

    private var addButton: some View {
        let ready = !selected.isEmpty
        return Button {
            guard ready else { return }
            let picked = selected
            dismiss()
            onAdd(picked)
        } label: {
            // The app's accent is white-or-black (Theme.accent), so the button is the inverse of the
            // page: white with black lettering in dark mode, black with white in light. No brand
            // green and no plus glyph (owner, 2026-10-07: "make it like my app").
            if linkCap != nil {
                // The link picker (owner 2026-10-23): the reference's green "+ Add to call".
                Label(actionTitle, systemImage: "plus")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Capsule().fill(Color(.systemGreen).opacity(ready ? 1 : 0.4)))
            } else {
                Text(actionTitle)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.onFariinAction)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Capsule().fill(Color.fariinAction.opacity(ready ? 1 : 0.35)))   // one action colour
            }
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
        .background(.bar)
    }

    // MARK: - Actions

    private func toggle(_ p: CallMember) {
        guard !alreadyIn.contains(p.uid), !unavailable.contains(p.uid) else { return }
        if selected.contains(where: { $0.uid == p.uid }) {
            selected.removeAll { $0.uid == p.uid }
            return
        }
        guard total < cap else { Haptics.notify(.warning); return }
        selected.append(p)
    }

    /// Names are matched locally above. A full @username is looked up exactly, the only lookup
    /// the server allows (ChatService.searchUsers).
    /// TODO: "number" in the prompt has no lookup behind it yet; the app has no phone search.
    private func lookUp(_ q: String) {
        let trimmed = q.trimmingCharacters(in: .whitespaces)
        let handle = trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
        guard !handle.isEmpty else { found = []; return }
        Task {
            let r = await ChatService.searchUsers(prefix: handle)
            await MainActor.run {
                guard query.trimmingCharacters(in: .whitespaces) == trimmed else { return }
                let blocked = blockedUids
                found = r.filter { $0.id != me && !blocked.contains($0.id) }
                    .map { CallMember(uid: $0.id, name: $0.name.isEmpty ? $0.handle : $0.name, photoUrl: $0.photoUrl) }
            }
        }
    }

    /// Second lines from the on-disk profile cache, shown at once when the person's own bio audience
    /// allows it (`PrivacyPrefs`). Then the server's audience gate (`bioVisibleToMe`: blocked, or a
    /// "Nobody" the cache has not seen yet) is asked for those rows in parallel, 8 at a time, and any
    /// it refuses is taken off (triple check 2026-11-26: one read after another made 150 chats wait
    /// 10-30 s). Leaving the sheet cancels the reads.
    private func loadAbouts() async {
        var out: [String: String] = [:]
        for p in people where out[p.uid] == nil {
            if let prof = await ProfileStore.shared.cachedPeer(p.uid) {
                let a = prof.about.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !a.isEmpty,
                      PrivacyPrefs.allows(prof.privacy, "bio", contactOfMine: PrivacyPrefs.isContact(p.uid)) else { continue }
                out[p.uid] = a
            }
        }
        guard !out.isEmpty else { return }
        abouts = out
        let uids = Array(out.keys)
        let hidden: [String] = await withTaskGroup(of: (String, Bool).self) { group in
            var refused: [String] = []
            var next = 0
            while next < min(8, uids.count) {
                let uid = uids[next]; next += 1
                group.addTask { (uid, await ProfileStore.shared.bioVisibleToMe(uid) == false) }
            }
            while let (uid, no) = await group.next() {
                if no { refused.append(uid) }
                if Task.isCancelled { group.cancelAll(); break }
                if next < uids.count {
                    let more = uids[next]; next += 1
                    group.addTask { (more, await ProfileStore.shared.bioVisibleToMe(more) == false) }
                }
            }
            return refused
        }
        guard !hidden.isEmpty, !Task.isCancelled else { return }
        for uid in hidden { abouts[uid] = nil }
    }
}
