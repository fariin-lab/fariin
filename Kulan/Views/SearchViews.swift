import SwiftUI
import FirebaseFirestore
import FirebaseAuth

// The single search-circle tab (iOS 26 `.search` role) routes to a context-specific
// search based on which main tab the user came from:
//   Chats    -> full message search (names + the text of every message)
//   Calls    -> everyone you've chatted with, tap to start a call
//   Settings -> search within Settings
extension View {
    // Auto-focus a `.searchable` field so the keyboard opens the moment the search
    // page appears (no second tap). `searchFocused` is iOS 18+, so older OS just no-ops.
    @ViewBuilder func autoFocusSearch(_ focused: FocusState<Bool>.Binding) -> some View {
        if #available(iOS 18.0, *) { self.searchFocused(focused) } else { self }
    }
}

struct SearchHubView: View {
    let context: Int            // 0 = Chats, 1 = Calls, 2 = Settings
    var onSignOut: () -> Void = {}
    var onCancel: () -> Void = {}   // tapping the search field's Cancel returns to the prior tab

    var body: some View {
        switch context {
        case 1: ContactsSearchView(onCancel: onCancel)
        case 2: SettingsSearchView(onSignOut: onSignOut, onCancel: onCancel)
        default: ChatSearchView(onCancel: onCancel)
        }
    }
}

// Watches the native search field; when the user cancels (search deactivates with an
// empty query and nothing pushed), it calls onCancel so we can return to the prior tab.
private struct SearchCancelWatcher: View {
    var canReturn: () -> Bool
    var onCancel: () -> Void
    @Environment(\.isSearching) private var isSearching
    @State private var wasSearching = false
    var body: some View {
        Color.clear
            .onChange(of: isSearching) { _, now in
                if now { wasSearching = true }
                else if wasSearching {
                    wasSearching = false
                    if canReturn() { onCancel() }
                }
            }
    }
}

// MARK: - Chats: full message-history search

// One message that matched the query, carrying its chat context for display + tap.
struct MessageHit: Identifiable {
    let messageId: String
    let cid: String
    let chatName: String
    let photoUrl: String?
    let text: String
    let date: Date
    var id: String { cid + "/" + messageId }
}

// Searches names instantly + the decrypted text of every message across all chats.
// Message search is on-demand and bounded (most-recent page per chat) so it can't
// run away on a long history; it's debounced so typing doesn't refire per keystroke.
struct ChatSearchView: View {
    var onCancel: () -> Void
    init(onCancel: @escaping () -> Void = {}) { self.onCancel = onCancel }
    private var repo = ConversationsRepository.shared
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var path = NavigationPath()
    @State private var corpus: [SearchableMessage] = []   // loaded once; filtered in memory
    @State private var loadingCorpus = false
    @State private var loadTask: Task<Void, Never>?
    /// The full load runs behind a kept corpus (loading audit 2026-11-17); the per-chat refresh waits.
    @State private var fullLoadRunning = false
    // 2026-09-24 decision D1: the corpus follows the chats while this screen is open, the way
    // ThreadView's in-chat search re-runs on itemsVersion. `corpusStamps` is what each chat looked
    // like when its messages were indexed; a chat whose stamp moves (new message, edit or delete of
    // the latest, clear, block, rename) is re-indexed on its own, never the whole account.
    @State private var corpusStamps: [String: String] = [:]
    @State private var cappedChats: Set<String> = []       // decision D6: chats searched only back to the cap
    @State private var refreshTask: Task<Void, Never>?
    @State private var openedCid: String?                  // the chat pushed from here, re-indexed on return
    @State private var foundByHandle: UserProfile?         // exact @username match (global — start a new chat)
    @State private var handleTask: Task<Void, Never>?
    @FocusState private var searchFocused: Bool

    private var me: String { AuthService.shared.uid ?? "" }
    private var dark: Bool { scheme == .dark }
    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    // Cheap, instant name matches (no decryption needed).
    private var nameMatches: [Conversation] {
        let q = trimmed.lowercased()
        guard !q.isEmpty else { return [] }
        return repo.conversations
            .filter { Flags.groupsEnabled || !$0.isGroup }
            .filter { !$0.isCleared(me) && $0.name(for: me).lowercased().contains(q) }
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
    }

    // Instant in-memory filter over the cached corpus — no network/decrypt per keystroke.
    // 2026-09-24 decision D2: the same ChatSearch engine as in-chat search (case/diacritic folding,
    // every word prefix-matched), so a message found inside a chat is also found from here.
    private var hits: [MessageHit] {
        let terms = ChatSearch.queryTerms(trimmed)
        guard !terms.isEmpty else { return [] }
        return corpus
            .filter { ChatSearch.matches(tokens: $0.tokens, terms: terms) }
            .sorted { $0.date > $1.date }
            .prefix(60)
            .map { MessageHit(messageId: $0.id, cid: $0.cid, chatName: $0.chatName,
                              photoUrl: $0.photoUrl, text: $0.text, date: $0.date) }
    }

    private var nothingFound: Bool { nameMatches.isEmpty && hits.isEmpty && foundByHandle == nil }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                // Exact @username match — find anyone globally to start a NEW chat.
                if let u = foundByHandle {
                    Section("People") {
                        Button { openUser(u) } label: {
                            HStack(spacing: 12) {
                                // Gated like every other stranger row (2026-09-25 photo audit). This
                                // screen has no caller today; the gate keeps it safe if one returns.
                                AvatarView(name: u.name.isEmpty ? u.handle : u.name,
                                           photoUrl: PrivacyPrefs.allows(u.privacy, "photo",
                                                                         contactOfMine: PrivacyPrefs.mayViewPhotoOf(u.id))
                                               ? u.photoUrl : nil,
                                           size: 44)
                                VStack(alignment: .leading, spacing: 2) {
                                    // Search is where impersonation is actually attempted: somebody
                                    // typing a company's name gets a list, and the mark is what
                                    // separates the real one from the four copies underneath it.
                                    HStack(spacing: 5) {
                                        Text(u.name.isEmpty ? u.handle : u.name).font(.system(size: 15, weight: .semibold))
                                        VerifiedMark(uid: u.id, size: 13)
                                    }
                                    Text("@\(u.handle)").font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "message").foregroundStyle(.tint)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowSeparator(.hidden)
                    }
                }
                if !nameMatches.isEmpty {
                    Section("Chats") {
                        ForEach(nameMatches) { conv in
                            Button { open(conv.id, conv.name(for: me), conv.photoUrl(for: me)) } label: {
                                ChatRow(conv: conv, me: me, dark: dark)
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                        }
                    }
                }
                if !hits.isEmpty {
                    Section("Messages") {
                        ForEach(hits) { hit in
                            Button { open(hit.cid, hit.chatName, hit.photoUrl) } label: {
                                MessageHitRow(hit: hit)
                            }
                            .buttonStyle(.plain)
                            .listRowSeparator(.hidden)
                        }
                    }
                }
                // 2026-09-24 decision D6: say when older history was not searched, as partial local
                // indexes do in mature apps, so a missing old message is not read as proof.
                if showCapNote && !nothingFound {
                    capNote.listRowSeparator(.hidden)
                }
            }
            .listStyle(.plain)
            .overlay {
                if trimmed.isEmpty {
                    EmptyStateView(title: "Search messages", icon: "magnifyingglass",
                                   text: "Search names and the text of every message.")
                } else if loadingCorpus && nothingFound {
                    ChatListSkeleton()   // skeleton rows instead of a spinner while indexing
                } else if !loadingCorpus && nothingFound {
                    VStack(spacing: 0) {
                        NoSearchResults(query: trimmed)
                        if showCapNote { capNote.padding(.bottom, 24) }   // decision D6
                    }
                }
            }
            .navigationTitle("Search")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)   // no top nav bar -> search field anchors at the BOTTOM (above keyboard), consistently
            .background { SearchCancelWatcher(canReturn: { trimmed.isEmpty && path.isEmpty }, onCancel: onCancel) }
            .navigationDestination(for: ChatTarget.self) { t in
                ThreadView(cid: t.id, title: t.name, photoUrl: t.photo).id(t.id)
            }
        }
        .searchable(text: $query,
                    prompt: "Search messages")
        .autoFocusSearch($searchFocused)
        .onChange(of: query) { _, _ in lookupHandle() }   // username (@handle) lookup
        .onAppear {
            repo.start()
            // Focus immediately so the keyboard opens at once; retry shortly as a fallback
            // in case the search field isn't mounted on the very first frame.
            searchFocused = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { searchFocused = true }
            loadTask?.cancel()
            // Loading audit 2026-11-17: reopened, the last index this account built is searched at
            // once; the full load below still runs and replaces it.
            if corpus.isEmpty, !me.isEmpty, let kept = MessageSearch.kept, kept.uid == me {
                // Only what the chats still show: a chat cleared or gone since is cut here too, and a
                // blocked one waits for the full load (its cutoff is per author).
                var floor: [String: Double] = [:]
                for c in MessageSearch.searchableConversations(me: me) where !c.isBlockedByMe(me) {
                    floor[c.id] = c.clearedAt[me] ?? 0
                }
                corpus = kept.corpus.filter { m in
                    guard let f = floor[m.cid] else { return false }
                    return m.date.timeIntervalSince1970 * 1000 > f
                }
                cappedChats = kept.capped
            }
            loadingCorpus = corpus.isEmpty
            fullLoadRunning = true
            let stamps = liveStamps   // decision D1: what the chats looked like when this load began
            let owner = me
            loadTask = Task {
                let loaded = await MessageSearch.loadCorpus(me: owner)
                if Task.isCancelled { return }
                await MainActor.run {
                    corpus = loaded.messages; cappedChats = loaded.capped; loadingCorpus = false
                    fullLoadRunning = false
                    if AuthService.shared.uid == owner { MessageSearch.kept = (owner, corpus, cappedChats) }
                    var s = stamps
                    for cid in loaded.failed.union(loaded.retry) { s[cid] = nil }   // failed chats count as changed: retried below
                    corpusStamps = s
                    refreshCorpus()   // anything that changed while this was loading
                }
            }
        }
        // 2026-09-24 decision D1: re-index the chats that changed while the screen is open.
        .onChange(of: liveStamps) { _, _ in refreshCorpus() }
        // Back from a chat opened here: whatever was edited or deleted inside it is re-indexed.
        .onChange(of: path.isEmpty) { _, empty in
            guard empty, let cid = openedCid else { return }
            openedCid = nil
            corpusStamps[cid] = nil
            refreshCorpus()
        }
        .onDisappear {
            // Cancel background work so it doesn't linger after navigating away.
            loadTask?.cancel();   loadTask   = nil
            fullLoadRunning = false
            handleTask?.cancel(); handleTask = nil
            refreshTask?.cancel(); refreshTask = nil
        }
    }

    private func open(_ cid: String, _ name: String, _ photo: String?) {
        openedCid = cid
        path.append(ChatTarget(id: cid, name: name, photo: photo))
    }

    // MARK: 2026-09-24 decision D1 / D6: keeping the corpus current, and saying where it stops

    /// One comparable value per searchable chat. It moves when the chat's newest message arrives,
    /// is edited or deleted (updatedAt / last cipher), when I clear or block it, and when its name
    /// or photo (shown on every hit) changes. Typing and unread counts do not move it.
    private var liveStamps: [String: String] {
        var out: [String: String] = [:]
        for c in MessageSearch.searchableConversations(me: me) {
            out[c.id] = "\(c.updatedAtMillis)|\(c.lastMessageCipher.hashValue)|\(c.clearedAt[me] ?? 0)|"
                + "\(c.isBlockedByMe(me))|\(c.displayName(me))|\(c.displayPhoto(me) ?? "")"
        }
        return out
    }

    /// Re-index only the chats whose stamp moved, drop chats that left scope. Debounced so a burst
    /// of messages in a busy group costs one fetch, not one per message.
    private func refreshCorpus() {
        guard !loadingCorpus, !fullLoadRunning else { return }   // the first load calls this again when it lands
        refreshTask?.cancel()
        refreshTask = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            if Task.isCancelled { return }
            let live = await MainActor.run { liveStamps }
            let known = await MainActor.run { corpusStamps }
            let changed = Set(live.filter { known[$0.key] != $0.value }.keys)
            let gone = Set(known.keys).subtracting(live.keys)
            guard !changed.isEmpty || !gone.isEmpty else { return }
            var loaded = SearchCorpus()
            if !changed.isEmpty { loaded = await MessageSearch.loadCorpus(me: me, only: changed) }
            if Task.isCancelled { return }
            await MainActor.run {
                let reloaded = changed.subtracting(loaded.failed)
                let drop = reloaded.union(gone)
                corpus = corpus.filter { !drop.contains($0.cid) } + loaded.messages
                cappedChats = cappedChats.subtracting(drop).union(loaded.capped)
                for cid in gone { corpusStamps[cid] = nil }
                for cid in reloaded { corpusStamps[cid] = loaded.retry.contains(cid) ? nil : live[cid] }
                if !me.isEmpty { MessageSearch.kept = (me, corpus, cappedChats) }
            }
        }
    }

    private var showCapNote: Bool { !trimmed.isEmpty && !loadingCorpus && !cappedChats.isEmpty }

    private var capNote: some View {
        Text("Only recent messages are searched.")
            .font(.footnote).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .center)
    }

    // Debounced exact @username lookup across ALL users (not just existing chats), so
    // global search finds people by username. Hidden if they're already in the chat list.
    private func lookupHandle() {
        handleTask?.cancel()
        let q = trimmed
        guard q.count >= 2 else { foundByHandle = nil; return }
        handleTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let u = await ChatService.findByHandle(q)
            // Checked again AFTER the lookup (audit, 2026-09-24): cancelling does not stop a request
            // already in flight, so an older, slower answer could land after a newer query (or after
            // the field was cleared) and put the wrong person back on screen.
            if Task.isCancelled { return }
            await MainActor.run {
                if let u, !nameMatches.contains(where: { $0.otherUid(me) == u.id }) { foundByHandle = u }
                else { foundByHandle = nil }
            }
        }
    }

    // Open (or start) a chat with a user found by @username.
    private func openUser(_ u: UserProfile) {
        Task {
            guard let cid = try? await ChatService.openConversation(other: u) else { return }
            await MainActor.run { open(cid, u.name.isEmpty ? u.handle : u.name, u.photoUrl) }
        }
    }
}

private struct MessageHitRow: View {
    let hit: MessageHit
    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: hit.chatName, photoUrl: hit.photoUrl, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(hit.chatName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                    Text(hit.date.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1).fixedSize()   // never wrap -> row can't grow vertically
                }
                Text(hit.text).font(.system(size: 14)).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// One cached, already-decrypted message (text only) — the unit for fast in-memory search.
struct SearchableMessage {
    let id: String
    let cid: String
    let chatName: String
    let photoUrl: String?
    let text: String
    let date: Date
    /// 2026-09-24 decision D2: normalized tokens, built once, so this search matches exactly like
    /// the in-chat one (ChatSearch: case/diacritic folding, every word prefix-matched).
    var tokens: [String] = []
    /// Who wrote it, so the search page's "Messages from" chip can keep one person's messages.
    var authorId: String = ""
    /// A disappearing message's end: an index topped up rather than re-read still lets it go on time.
    var expiresAt: Date? = nil
}

/// 2026-09-24 decision D6: what one load produced, plus which chats hit `perChatLimit` and so were
/// only searched back that far.
struct SearchCorpus {
    var messages: [SearchableMessage] = []
    var capped: Set<String> = []
    /// Chats whose fetch failed: a refresh keeps what it already had for them.
    var failed: Set<String> = []
    /// Chats that loaded, but some of whose messages could not be opened yet (keys still loading,
    /// offline): what did open is kept, and the chat counts as changed so the next query reads it
    /// again instead of keeping the gap for good.
    var retry: Set<String> = []
    /// Chats read from the phone's own copy (`cacheFirst`): newer messages may be on the server.
    var fromCache: Set<String> = []
    /// Chats whose messages here are ADDED to what the index already holds (`newer`), not a
    /// replacement for it.
    var topUp: Set<String> = []
}

/// Settles a race once (`MessageSearch.fetch`).
private final class SearchFetchOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

// Loads the recent messages across all chats ONCE (decrypting ONLY the text field, not
// reactions/replies), so typing filters this in memory instead of re-querying Firestore
// and re-decrypting on every keystroke (the cause of the lag/freeze).
enum MessageSearch {
    static let perChatLimit = 250

    /// Loading audit 2026-11-17: the last global-search index, for this run only and for one
    /// account, so reopening search finds at once. Decrypted text: cleared by `SessionWipe`.
    @MainActor static var kept: (uid: String, corpus: [SearchableMessage], capped: Set<String>)?

    /// The chats the global search covers. One definition, shared with ChatSearchView's change
    /// detection (2026-09-24 decision D1), so both agree on what is in scope.
    static func searchableConversations(me: String) -> [Conversation] {
        ConversationsRepository.shared.conversations
            .filter { !$0.isCleared(me) }
            .filter { Flags.groupsEnabled || !$0.isGroup }
            // A message request waiting for my answer lives on the Requests page, not in my chats:
            // its words are not searchable, and a hit would open it past Accept / Delete. Once I
            // accept, the chat joins this list and is indexed like any other.
            .filter { MessageRequests.stance($0, myUid: me) != .incoming }
    }

    /// One stored message text, opened for the index. `Crypto.decrypt` never returns "" on a
    /// failure: it gives "…" (keys not ready), "🔒" (did not open) or "[old message]" (a legacy
    /// `enc:` value), and those used to be indexed as the message's words.
    enum Opened { case text(String), skip, retry }

    static func openText(_ raw: String, cid: String, isGroup: Bool, authorId: String) -> Opened {
        // A legacy value has no words to find; "[old message]" matched every search for "old".
        if raw.hasPrefix("enc:") { return .skip }
        let text = isGroup
            ? Crypto.shared.decrypt(raw, cid: cid, authorId: authorId)
            : Crypto.shared.decrypt(raw, cid: cid)
        guard !text.isEmpty else { return .skip }
        let sealed = raw.hasPrefix("enc1:") || raw.hasPrefix("encg1:")
        guard sealed else { return .text(text) }
        // Keys not ready yet (cold start, offline): try this chat again on the next query.
        if text == "…" { return .retry }
        // Did not open. Unless "🔒" are the very words the sender sealed, there is nothing to find.
        // Not retried on every query: a lock does not heal by reading again (the key refetch it
        // triggers lands before the chat's next change, which re-reads it anyway).
        if text == "🔒", Crypto.shared.sealedTextLocked(raw, cid: cid, authorId: authorId) { return .skip }
        return .text(text)
    }

    /// A chat the index already holds: read only what it lacks (`loadCorpus`'s `newer`).
    struct TopUp {
        /// The newest message the index holds: read what came after it.
        var since: Date
        /// Nothing newer means something else moved (an edit, a delete): read the chat whole.
        var orFull: Bool
        /// Indexed from the phone's copy: also read older than this, up to `room` messages, so the
        /// chat still covers its newest `perChatLimit` like a whole read does.
        var before: Date? = nil
        var room = 0
    }

    /// One chat's read, as `loadCorpus` hands it back.
    private struct ChatLoad {
        let cid: String
        var capped = false
        /// nil: the read failed (or timed out).
        var found: [SearchableMessage]? = nil
        var unopened = false
        var cached = false
        var topUp = false
    }

    /// A server read with a time limit (0 = none). Firestore's read does not stop when its task
    /// is cancelled, so the limit is a race on a continuation, not a task group that would wait
    /// for the slow read anyway.
    private static func fetch(_ q: Query, within seconds: Double) async -> QuerySnapshot? {
        guard seconds > 0 else { return try? await q.getDocuments() }
        return await withCheckedContinuation { (cont: CheckedContinuation<QuerySnapshot?, Never>) in
            let once = SearchFetchOnce()
            Task {
                let snap = try? await q.getDocuments()
                if once.claim() { cont.resume(returning: snap) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() { cont.resume(returning: nil) }
            }
        }
    }

    /// `only`: reload just these chats (2026-09-24 decision D1); nil loads every chat.
    ///
    /// Search fix #23 (2026-12-02), all optional, so the old message search screen reads as before:
    /// - `newer`: for these chats read only what came after `since` (the newest message already
    ///   indexed) and hand it back as a top-up (`SearchCorpus.topUp`). With `orFull`, an empty answer
    ///   means something else moved (an edit, a delete) and the chat is read whole instead.
    /// - `cacheFirst`: a whole read tries the phone's own copy first (free, instant); a chat with
    ///   nothing cached goes to the server. Chats read from the cache are in `fromCache`, to be
    ///   topped up from the server after.
    /// - `timeout`: each server read gives up after this many seconds (the chat counts as failed).
    /// - `progress`: called now and then with what has loaded so far, so the first build shows hits
    ///   before the slowest chat answers.
    static func loadCorpus(me: String, only: Set<String>? = nil,
                           newer: [String: TopUp] = [:],
                           cacheFirst: Bool = false, timeout: Double = 0,
                           progress: (@MainActor (SearchCorpus) -> Void)? = nil) async -> SearchCorpus {
        let convs = await MainActor.run {
            searchableConversations(me: me).filter { only?.contains($0.id) ?? true }
        }
        let db = FirestoreHub.db
        var out = SearchCorpus()
        // Fetch all chats CONCURRENTLY instead of sequentially — N serial round-trips
        // become a parallel fan-out, so the search index loads much faster on big accounts.
        await withTaskGroup(of: ChatLoad.self) { group in
            for c in convs {
                let since = newer[c.id]
                group.addTask {
                    var load = ChatLoad(cid: c.id)
                    if Task.isCancelled { return load }
                    let base = HistoryCut.bound(db.collection("conversations").document(c.id)
                        .collection("messages")
                        .order(by: "createdAt", descending: true), cid: c.id)
                    var got: [QueryDocumentSnapshot]?
                    var olderFull = false
                    if let since {
                        // Only what is newer than the index's newest for this chat.
                        guard let s = await fetch(base.whereField("createdAt", isGreaterThan: Timestamp(date: since.since))
                            .limit(to: perChatLimit), within: timeout) else { return load }
                        if s.documents.count >= perChatLimit {
                            got = s.documents             // a full page of newer ones IS the newest page
                        } else if !(s.documents.isEmpty && since.orFull) {
                            var docs = s.documents
                            // A chat indexed from the phone's copy: the older messages the copy did
                            // not hold, down to `perChatLimit` in all.
                            if let before = since.before, since.room > 0 {
                                guard let o = await fetch(base.whereField("createdAt", isLessThan: Timestamp(date: before))
                                    .limit(to: since.room), within: timeout) else { return load }
                                docs += o.documents
                                olderFull = o.documents.count >= since.room
                            }
                            got = docs; load.topUp = true
                        }
                    }
                    if got == nil, cacheFirst,
                       let s = try? await base.limit(to: perChatLimit).getDocuments(source: .cache),
                       !s.documents.isEmpty {
                        got = s.documents; load.cached = true
                    }
                    if got == nil {
                        guard let s = await fetch(base.limit(to: perChatLimit), within: timeout) else { return load }
                        got = s.documents
                    }
                    guard let docs = got else { return load }
                    let capped = olderFull || (!load.topUp && docs.count >= perChatLimit)
                    // Warm the keys needed to decrypt: the 1:1 peer, or EVERY author in a group
                    // (group messages are sealed per-sender). Without this, group search indexed
                    // raw ciphertext and could never match plaintext.
                    let isGroup = c.isGroup
                    if isGroup {
                        let authors = Set(docs.compactMap { $0.data()["authorId"] as? String })
                        // All authors' keys at once (loading audit 2026-11-17), not one after another.
                        await withTaskGroup(of: Void.self) { keys in
                            for a in authors where a != me { keys.addTask { _ = await Crypto.shared.preloadKey(a) } }
                        }
                        // Old sealed history whose keys were RELEASED to later members (`rk`): note
                        // them first, as the thread does, or those messages never open here.
                        for doc in docs { Crypto.shared.noteReleased(cid: c.id, rk: doc.data()["rk"]) }
                    } else {
                        _ = await Crypto.shared.preloadKey(c.otherUid(me))
                    }
                    // The CHAT's name and photo: a group's or channel's own title and picture
                    // (`displayName`), not one member's. `name(for:)` is the 1:1 helper and gave a
                    // group's rows a member's face, or "User" in a channel with one admin.
                    let name = c.displayName(me), photo = c.displayPhoto(me)
                    // Silent block: the thread hides everything that arrived after the block, and the
                    // chat list freezes at that moment — but search indexed the newest 250 docs
                    // regardless, so a blocked person's new messages were fully readable here and
                    // tapping one opened a thread that doesn't contain it (audit).
                    let blockCutoff = c.isBlockedByMe(me) ? c.blockedAtMillis(me) : 0
                    // Clear Chat: nothing up to my `clearedAt` is in the chat, so nothing is found.
                    let clearedMs = c.clearedAt[me] ?? 0
                    var unopened = false
                    let found = docs.compactMap { doc -> SearchableMessage? in
                        let data = doc.data()
                        // View-once is NEVER searchable — the in-chat corpus in this same file
                        // enforces that rule; the global one didn't, so view-once captions leaked
                        // (and stayed searchable after the single view was spent).
                        guard (data["viewOnce"] as? Bool) != true else { return nil }
                        // 2026-09-24 decision D2: the in-chat corpus's other two exclusions, so both
                        // searches agree: a message deleted for me, and a tombstone, are not findable.
                        if HiddenMessages.isHidden(doc.documentID) { return nil }
                        if data["deleted"] as? Bool == true { return nil }
                        // Nor a disappearing message whose time is up (bug hunt J-32).
                        if let e = data["expiresAt"] as? Timestamp, e.dateValue() <= ServerClock.now { return nil }   // server time (triple check 2026-11-26)
                        let author = data["authorId"] as? String ?? ""
                        let text: String
                        switch openText(data["text"] as? String ?? "", cid: c.id, isGroup: isGroup, authorId: author) {
                        case .text(let t): text = t
                        case .skip: return nil
                        case .retry: unopened = true; return nil
                        }
                        let date = (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
                        if blockCutoff > 0, author != me,
                           date.timeIntervalSince1970 * 1000 > blockCutoff { return nil }
                        if date.timeIntervalSince1970 * 1000 <= clearedMs { return nil }
                        // 2026-09-26 block rebuild: the thread's own rule (`BlockList.hides`): past
                        // blocks too, and a blocked member's messages in a group.
                        if author != me,
                           BlockList.snapshot.hides(author: author, atMillis: date.timeIntervalSince1970 * 1000) { return nil }
                        // Index the SAFE label, not the raw "fariin-…:" payload — contact/location
                        // cards then match and display as "Contact"/"Location", never the marker.
                        let safe = quoteSafeLabel(text)
                        return SearchableMessage(id: doc.documentID, cid: c.id, chatName: name,
                                                 photoUrl: photo, text: safe, date: date,
                                                 tokens: ChatSearch.tokens(safe), authorId: author,
                                                 expiresAt: (data["expiresAt"] as? Timestamp)?.dateValue())
                    }
                    load.capped = capped
                    load.found = found
                    load.unopened = unopened
                    return load
                }
            }
            var published = Date()
            for await load in group {
                let cid = load.cid
                guard let chunk = load.found else { out.failed.insert(cid); continue }
                out.messages.append(contentsOf: chunk)
                if load.capped { out.capped.insert(cid) }
                if load.unopened { out.retry.insert(cid) }
                if load.cached { out.fromCache.insert(cid) }
                if load.topUp { out.topUp.insert(cid) }
                if let progress, Date().timeIntervalSince(published) > 0.4 {
                    published = Date()
                    await progress(out)
                }
            }
        }
        return out
    }
}

// MARK: - In-chat search (one conversation's whole history)

// One decrypted message from a single chat, for in-chat search.
struct InChatMessage: Identifiable {
    let id: String
    let text: String
    let authorId: String
    let date: Date
    var tokens: [String] = []   // normalized search tokens, computed ONCE at corpus build (not per keystroke)
    /// A disappearing message's end, so a kept corpus drops it the moment it goes (bug hunt J-32).
    var expiresAt: Date? = nil
}

extension MessageSearch {
    // Load (up to `limit`) of ONE chat's messages, decrypting only the text. Group messages are sealed
    // per-sender, so every author's key is warmed first (same as the global corpus loader).
    // The reference approach indexes messages incrementally instead of re-scanning on every search. Fariin's version:
    // cache the decrypted corpus per chat for a short TTL, so reopening search moments later doesn't
    // re-fetch + re-decrypt up to 1000 messages again.
    /// ⛔ DECRYPTED MESSAGE TEXT, HELD IN A STATIC. Everything about this cache is a deliberate
    /// trade, so the rules it has to keep are written here rather than left to be rediscovered.
    ///
    /// It is the only place in the app that holds a conversation's plaintext outside the repository
    /// that owns it, and it outlives the screen that built it. Two things follow, and neither used
    /// to be true:
    ///
    ///   1. IT MUST BE EMPTIED WHEN THE ACCOUNT GOES. `SessionWipe` clears every other decrypted
    ///      store; this one it could not see, so a signed-out phone kept the last-searched chats'
    ///      plaintext in memory for the life of the process.
    ///   2. IT MUST BE EMPTIED WHEN A MESSAGE IS DESTROYED. "Delete for everyone" genuinely removes
    ///      the ciphertext from the server, and the app tells the user the content is gone. This
    ///      cache could still answer with it, in the clear, for up to two minutes afterwards.
    private static var corpusCache: [String: (at: Date, corpus: [InChatMessage])] = [:]

    /// Drop one chat's cached plaintext — a delete, an edit, or an expiry in that conversation.
    static func invalidateChat(_ cid: String) {
        corpusCache.removeValue(forKey: cid)
        // The chat list's index reads this chat whole again on its next query: a delete or edit
        // in it may not move the chat's stamp, and its top-up reads only newer messages.
        dirtyLock.lock(); dirtyChats.insert(cid); dirtyLock.unlock()
    }
    /// Drop everything — sign-out, account deletion, account switch.
    static func invalidateAll() {
        corpusCache.removeAll()
        dirtyLock.lock(); dirtyChats.removeAll(); dirtyLock.unlock()
    }

    /// Chats `invalidateChat` named since the chat list's index last asked (Search fix #23).
    private static var dirtyChats: Set<String> = []
    private static let dirtyLock = NSLock()
    static func takeDirtyChats() -> Set<String> {
        dirtyLock.lock(); defer { dirtyLock.unlock() }
        let out = dirtyChats
        dirtyChats = []
        return out
    }

    static func loadChat(cid: String, isGroup: Bool, me: String, limit: Int = 1000) async -> [InChatMessage] {
        if let hit = corpusCache[cid], Date().timeIntervalSince(hit.at) < 120 { return hit.corpus }
        let db = FirestoreHub.db
        guard let snap = try? await HistoryCut.bound(db.collection("conversations").document(cid)
            .collection("messages")
            .order(by: "createdAt", descending: true), cid: cid)
            .limit(to: limit)
            .getDocuments() else { return [] }
        if isGroup {
            let authors = Set(snap.documents.compactMap { $0.data()["authorId"] as? String })
            for a in authors where a != me { _ = await Crypto.shared.preloadKey(a) }
            // Released keys of old sealed history (`rk`), noted before decrypting, as the thread does.
            for doc in snap.documents { Crypto.shared.noteReleased(cid: cid, rk: doc.data()["rk"]) }
        } else {
            let other = cid.split(separator: "_").map(String.init).first { $0 != me } ?? ""
            _ = await Crypto.shared.preloadKey(other)
        }
        // Clear Chat: what the chat no longer shows, its search does not find.
        let clearedMs = await MainActor.run {
            ConversationsRepository.shared.conversations.first { $0.id == cid }?.clearedAt[me] ?? 0
        }
        var unopened = false
        let out = snap.documents.compactMap { doc -> InChatMessage? in
            let data = doc.data()
            let author = data["authorId"] as? String ?? ""
            // A message that did not open is not indexed as "…" / "🔒" / "[old message]".
            let text: String
            switch openText(data["text"] as? String ?? "", cid: cid, isGroup: isGroup, authorId: author) {
            case .text(let t): text = t
            case .skip: return nil
            case .retry: unopened = true; return nil
            }
            if data["viewOnce"] as? Bool == true { return nil }   // view-once is never searchable
            // ⛔ NOR IS ANYTHING THE READER HAS DELETED FOR THEMSELVES. This corpus reads Firestore
            // directly, and "Delete for me" is a LOCAL hide — the document survives untouched. So a
            // message the user had removed from their own chat was decrypted straight back into the
            // search index: it came back as a hit, inflated the count, and jumping to it landed on
            // a row that does not exist. The list and the search have to agree about what is in this
            // conversation, and the list is the one the user can see.
            if HiddenMessages.isHidden(doc.documentID) { return nil }
            // The thread hides these, so its search must too (`BlockList.hides`).
            if author != me, let t = data["createdAt"] as? Timestamp,
               BlockList.snapshot.hides(author: author, atMillis: t.dateValue().timeIntervalSince1970 * 1000) { return nil }
            // A tombstone has no content left to find; matching one would be matching the words of
            // a message both sides were told was destroyed.
            if data["deleted"] as? Bool == true { return nil }
            // A disappearing message whose time is up has left the chat (bug hunt J-32).
            let expires = (data["expiresAt"] as? Timestamp)?.dateValue()
            if let expires, expires <= ServerClock.now { return nil }   // server time (triple check 2026-11-26)
            let date = (data["createdAt"] as? Timestamp)?.dateValue() ?? Date()
            if date.timeIntervalSince1970 * 1000 <= clearedMs { return nil }
            // Same raw-marker guard as the global corpus: index/display the safe label.
            let safe = quoteSafeLabel(text)
            return InChatMessage(id: doc.documentID, text: safe, authorId: author, date: date,
                                 tokens: ChatSearch.tokens(safe), expiresAt: expires)
        }
        // Keys still loading: not cached, so the next search in this chat reads it again.
        if !unopened { corpusCache[cid] = (Date(), out) }
        return out
    }
}

// 2026-09-24 decision D7: `InChatSearchView`, a second in-chat search nothing presented, was removed.
// The live one is ThreadView's search bar (activateSearch / updateSearchMatches).

// MARK: - Calls: search anyone you've chatted with, tap to call

struct ContactsSearchView: View {
    var onCancel: () -> Void
    init(onCancel: @escaping () -> Void = {}) { self.onCancel = onCancel }
    private var repo = ConversationsRepository.shared
    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var pendingCall: PendingCall?   // confirm before dialing (thread-view parity)
    @FocusState private var searchFocused: Bool

    private var me: String { AuthService.shared.uid ?? "" }
    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    private var results: [Conversation] {
        let q = trimmed.lowercased()
        // Exclude groups: 1:1 calling needs a real other-uid; a group's otherUid is "" → startCall(to:"").
        let base = repo.conversations.filter { !$0.isCleared(me) && !$0.isGroup }
        let list = q.isEmpty ? base : base.filter { $0.name(for: me).lowercased().contains(q) }
        return list.sorted { $0.name(for: me).lowercased() < $1.name(for: me).lowercased() }
    }

    var body: some View {
        NavigationStack {
            List(results) { conv in
                Button {
                    // Ask first (never dial on a stray tap) — same confirm as the thread view.
                    pendingCall = PendingCall(uid: conv.otherUid(me), name: conv.name(for: me),
                                              photo: conv.photoUrl(for: me), video: false)
                } label: {
                    HStack(spacing: 12) {
                        AvatarView(name: conv.name(for: me), photoUrl: conv.photoUrl(for: me), size: 46)
                        Text(conv.name(for: me)).font(.system(size: 16, weight: .medium))
                        if !conv.isGroup { VerifiedMark(uid: conv.otherUid(me), size: 13) }
                        Spacer()
                        Image(systemName: "phone.fill").foregroundStyle(.tint)
                    }
                }
                .buttonStyle(.plain)
                .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
            .overlay {
                if results.isEmpty {
                    if trimmed.isEmpty {
                        EmptyStateView(title: "Call a contact", icon: "phone",
                                       text: "Search anyone you've chatted with to start a call.")
                    } else {
                        NoSearchResults(query: trimmed)
                    }
                }
            }
            .navigationTitle("Call")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)   // search field anchors at the BOTTOM, consistently
            .background { SearchCancelWatcher(canReturn: { trimmed.isEmpty }, onCancel: onCancel) }
            // Same native confirm the thread view uses before calling back.
            .alert(pendingCall?.video == true ? "Video call" : "Voice call",
                   isPresented: Binding(get: { pendingCall != nil }, set: { if !$0 { pendingCall = nil } }),
                   presenting: pendingCall) { c in
                Button("Cancel", role: .cancel) { }
                Button("Call") {
                    CallService.shared.startCall(to: c.uid, name: c.name, photo: c.photo, video: c.video)
                }
            } message: { c in
                Text("\(c.video ? "Video call" : "Call") \(c.name)?")
            }
        }
        .searchable(text: $query,
                    prompt: "Search contacts")
        .autoFocusSearch($searchFocused)
        .onAppear { repo.start() }
        .task { searchFocused = true; try? await Task.sleep(nanoseconds: 200_000_000); searchFocused = true }
    }
}

// MARK: - Settings search

// `SettingsIndex` (every page AND every row inside it) lives in SettingsSearchIndex.swift.

struct SettingsSearchView: View {
    var onSignOut: () -> Void
    var onCancel: () -> Void
    init(onSignOut: @escaping () -> Void = {}, onCancel: @escaping () -> Void = {}) {
        self.onSignOut = onSignOut; self.onCancel = onCancel
    }
    @State private var query = ""
    @FocusState private var searchFocused: Bool
    private var trimmed: String { query.trimmingCharacters(in: .whitespaces) }

    private var results: [SettingsIndex.Entry] { SettingsIndex.matching(query, onSignOut: onSignOut) }

    var body: some View {
        NavigationStack {
            List(results) { e in
                // The SAME row as the settings page itself, so a result and the row it leads to
                // are the same thing wearing the same icon; a row inside a page carries its path.
                SettingsIndexResultRow(entry: e)
            }
            .listStyle(.insetGrouped)
            .overlay {
                if results.isEmpty { NoSearchResults(query: trimmed) }
            }
            .navigationTitle("Search Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .navigationBar)   // search field anchors at the BOTTOM, consistently
            .background { SearchCancelWatcher(canReturn: { trimmed.isEmpty }, onCancel: onCancel) }
        }
        .searchable(text: $query,
                    prompt: "Search settings")
        .autoFocusSearch($searchFocused)
        .task { searchFocused = true; try? await Task.sleep(nanoseconds: 200_000_000); searchFocused = true }
    }
}
