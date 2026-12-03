import SwiftUI
import UIKit
import Observation
import FirebaseFirestore

// ⛔ THE CHAT LIST'S SEARCH IS ITS OWN PAGE NOW — owner, 2026-09-09, with a screenshot of ours:
// "When I click search button, Chatlist page and search page they are different, because search page
// has Recent … plz search Username and group … also search page make it uikit".
//
// What he photographed: tapping the search field left the chat list exactly where it was — Pinned
// and Chats headings, every row — with a keyboard drawn over the bottom half of it. The reference
// app never does that. Its search field belongs to a `UISearchController` whose
// `searchResultsController` is a SEPARATE view controller with its OWN table, and activating the
// field puts that controller over the inbox. Focus is the boundary between two pages, not a filter
// applied to one.
//
// This file is that second page. `ChatSearchPage` is shown by the chat list as an overlay for
// exactly as long as `\.isSearching` is true (see `chatSearchOverlay` in MainShell), which is the
// SwiftUI spelling of the same arrangement.
//
// ⚠️ TWO REFERENCES ARE MIXED HERE ON PURPOSE, AND ONLY ONE OF THEM COULD BE READ FROM SOURCE.
// The section list, their order and the empty-query behaviour below come from the reference app's
// own `ConversationSearchViewController`, read on 2026-09-09. **Recent does not exist in it at
// all** — its search page is blank until you type. Recent is from the other mainstream messenger he
// named, whose source we cannot read, so what is built here is HIS description of it and nothing
// more: the people and chats he has opened from search before, newest first, capped, clearable.
// Nothing about it is claimed to be a port.

// MARK: - The boundary between the two pages

/// ⛔ FOCUS IS THE BOUNDARY. Their `UISearchController` swaps its `searchResultsController` in the
/// moment the field becomes active; `\.isSearching` is the same fact, and this view is the only
/// thing in the app that reads it.
///
/// ⚠️ A VIEW OF ITS OWN RATHER THAN A BRANCH IN THE CHAT LIST'S BODY, for two reasons.
/// `\.isSearching` is only readable from INSIDE the `.searchable` scope, so it has to be a view
/// placed there. And the chat list's body is one of the two in this app the type-checker has given
/// up on before ("unable to type-check this expression in reasonable time") — one initialiser at the
/// call site is what it costs there instead of a conditional and nine arguments.
struct ChatSearchOverlay: View {
    let query: String
    let me: String
    let dark: Bool
    var searching: Bool
    /// The lowercased query the server rows (`people`, `myPeople`, `groups`) answer. Differs from
    /// `query` while a new one is out: rows kept from the old one must still match what is typed.
    var remoteAnswered: String = ""
    /// The server call for `query` failed and has no answer yet (offline, timeout, rate limit).
    var remoteFailed: Bool = false
    /// Retry tapped on the failed-search message: the Chats tab asks the server again.
    var onRetrySearch: () -> Void = {}
    var chats: () -> [Conversation]
    var people: () -> [UserProfile]
    /// People the server found that I already chat with (its `my` list).
    var myPeople: () -> [UserProfile] = { [] }
    /// Public groups and channels from the same server answer as `people`.
    var groups: () -> [PublicGroupHit]
    /// The server's ranking of `people` and `groups` together ("u:uid" / "g:cid").
    var globalOrder: () -> [String] = { [] }
    /// The chat list's own long-press menu and peek, for chat results here.
    var chatMenu: (Conversation) -> [UIMenuElement] = { _ in [] }
    var chatPeek: ((Conversation) -> UIViewController)? = nil
    var personRow: (UserProfile) -> AnyView
    var onOpenChat: (Conversation) -> Void
    /// A found message: its chat, opened at that message.
    var onOpenMessage: (Conversation, String) -> Void
    var onOpenPerson: (UserProfile) -> Void
    var onOpenPublicGroup: (PublicGroupTarget) -> Void
    /// Whether the search is up, told to the Chats tab so a door from outside can close it first.
    var onSearchingChange: (Bool) -> Void = { _ in }
    /// "Did you mean â€¦?" tapped: the Chats tab writes it into the search field.
    var onSuggest: (String) -> Void = { _ in }

    @Environment(\.isSearching) private var isSearching
    @Environment(\.dismissSearch) private var dismissSearch

    /// Posted by the Chats tab to close its search from outside (a notification, a link). The search
    /// is closed from INSIDE it, with `dismissSearch`, rather than through an `isPresented` binding
    /// on `.searchable`: with that binding iOS 26 sometimes drew its X as a wide capsule instead of
    /// the 44pt circle (owner 2026-10-23).
    static let closeRequest = Notification.Name("chatSearch.close")

    /// ⚠️ SPELLED OUT, NOT SYNTHESISED. A single PRIVATE stored property — the environment read
    /// above — makes Swift's memberwise initialiser private too, and the call site in another file
    /// then cannot see it. That has cost this app a CI round before; it is in the build notes.
    init(query: String, me: String, dark: Bool, searching: Bool,
         remoteAnswered: String = "",
         remoteFailed: Bool = false,
         onRetrySearch: @escaping () -> Void = {},
         chats: @escaping () -> [Conversation],
         people: @escaping () -> [UserProfile],
         myPeople: @escaping () -> [UserProfile] = { [] },
         groups: @escaping () -> [PublicGroupHit] = { [] },
         globalOrder: @escaping () -> [String] = { [] },
         chatMenu: @escaping (Conversation) -> [UIMenuElement] = { _ in [] },
         chatPeek: ((Conversation) -> UIViewController)? = nil,
         personRow: @escaping (UserProfile) -> AnyView,
         onOpenChat: @escaping (Conversation) -> Void,
         onOpenMessage: @escaping (Conversation, String) -> Void,
         onOpenPerson: @escaping (UserProfile) -> Void,
         onOpenPublicGroup: @escaping (PublicGroupTarget) -> Void,
         onSearchingChange: @escaping (Bool) -> Void = { _ in },
         onSuggest: @escaping (String) -> Void = { _ in }) {
        self.onSearchingChange = onSearchingChange
        self.onSuggest = onSuggest
        self.query = query
        self.me = me
        self.dark = dark
        self.searching = searching
        self.remoteAnswered = remoteAnswered
        self.remoteFailed = remoteFailed
        self.onRetrySearch = onRetrySearch
        self.chats = chats
        self.people = people
        self.myPeople = myPeople
        self.groups = groups
        self.globalOrder = globalOrder
        self.chatMenu = chatMenu
        self.chatPeek = chatPeek
        self.personRow = personRow
        self.onOpenChat = onOpenChat
        self.onOpenMessage = onOpenMessage
        self.onOpenPerson = onOpenPerson
        self.onOpenPublicGroup = onOpenPublicGroup
    }

    var body: some View {
        // ⛔ THE COVER COMES AT ONCE, THE RESULTS AFTER (owner 2026-10-19, third report of "the list
        // jumps up when I tap search", screenshot: rows sliding under the rising field). The
        // reference app's `SearchDisplayController.activate` fades an opaque page in the chat list's
        // colour over the list straight away (alpha 0 -> 1, 0.2s linear) and the results over 0.3s;
        // `deactivate` fades that page out over 0.3s. The list underneath is never seen moving. Ours
        // waited 0.28s before covering anything, so the list was on show for the whole rise.
        if isSearching {
            Color(uiColor: .systemBackground).ignoresSafeArea()
                .allowsHitTesting(false)
                .transition(.asymmetric(
                    insertion: .opacity.animation(.linear(duration: 0.2)),
                    removal: .opacity.animation(.easeOut(duration: 0.3))))
        }
        if isSearching {
            ChatSearchPage(query: query, me: me, dark: dark, searching: searching,
                           remoteAnswered: remoteAnswered,
                           remoteFailed: remoteFailed, onRetrySearch: onRetrySearch,
                           chats: chats, people: people, myPeople: myPeople, groups: groups,
                           globalOrder: globalOrder, chatMenu: chatMenu, chatPeek: chatPeek,
                           personRow: personRow,
                           onOpenChat: onOpenChat, onOpenMessage: onOpenMessage, onOpenPerson: onOpenPerson,
                           onOpenPublicGroup: onOpenPublicGroup, onSuggest: onSuggest)
                // ⛔ AFTER THE BAR HAS GONE UP (owner 2026-10-18, build 973: "the Recent heading goes
                // under the search bar"). The page is laid out at once for the bar's FINAL place, so
                // while the field was still rising it passed over Recent and the first rows. The
                // page now fades in once the rise is over (about 0.3s); leaving search is instant.
                .transition(.asymmetric(
                    // 0.3s from the tap, the reference's content fade, no wait (owner 2026-10-19:
                    // "Recent appears late"). The list is already hidden, so nothing shows through.
                    // Closing fades the results out over the same 0.3s as the cover under them
                    // (2026-12-01: they went in one frame while the cover was still fading).
                    insertion: .opacity.animation(.easeOut(duration: 0.3)),
                    removal: .opacity.animation(.easeOut(duration: 0.3))))
        }
        Color.clear.frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: isSearching, initial: true) { _, on in onSearchingChange(on) }
            // ⚠️ AT ONCE, NEVER DEFERRED: `MainShell.clearCovers` posts this and moves `path` 0.35 s
            // later. A close held back past that left the search up under a pushed chat, the
            // half-pushed stack of the 10-23 reports.
            .onReceive(NotificationCenter.default.publisher(for: Self.closeRequest)) { _ in
                if isSearching { dismissSearch() }
            }
    }
}

// MARK: - Recent

/// ⛔ RECENT, AND IT IS LOCAL — his ask, and there is no backend collection behind it. What you have
/// searched for is a list of who you are interested in; it belongs on the phone that did the
/// searching and nowhere else. `UserDefaults`, the same door `ContactNames` and `Drafts` use for
/// their own private-to-this-device state.
///
/// ⚠️ KEYED BY ACCOUNT. The key carries the signed-in uid, so signing out and into another account
/// on the same phone shows that account's Recent and never the previous one's. `syncAccount` is
/// what notices the change; it is called from the page's `onAppear` and before every write, never
/// from a getter — writing `entries` while a view is reading it in its body is a runtime complaint.
///
/// ⚠️ `@Observable`, not `ObservableObject`, like every other store a view reads in this app.
@Observable final class RecentSearches {
    static let shared = RecentSearches()

    /// `.group`: a public group tapped in search (owner 2026-10-21: "I click the group, Recent does
    /// not show it"). Drawn as the chat once I am in it.
    enum Kind: String, Equatable { case chat, person, group }

    struct Entry: Identifiable, Equatable {
        let kind: Kind
        /// A conversation id for `.chat`, a uid for `.person`.
        let key: String
        /// What the row said when it was tapped. Re-read live where the app still knows better — a
        /// recent CHAT is drawn from the live conversation, so this is only the fallback name.
        let title: String
        /// The username, for a person. Empty for a chat.
        let handle: String
        /// A public group's photo url; empty otherwise.
        var photo: String = ""
        /// A public channel (owner 2026-10-29): its Recent row draws the channel shape and followers.
        var channel = false
        /// A public group's Scam / Fake label when it was tapped; empty otherwise.
        var label = ""
        var id: String { "\(kind.rawValue):\(key)" }
    }

    /// ⛔ THE CAP IS OURS AND IT IS ONE LINE. Twenty is a list you can still scan; the reference app
    /// has no cap to copy because it has no Recent. Pruning is the whole story of this store: an
    /// entry that is recorded again MOVES to the front rather than appearing twice, and the tail
    /// past this number is dropped on every write. There is no age rule — a name you searched for
    /// once a year ago is still the last thing you searched for, and the Clear button is the answer
    /// to "I do not want this remembered".
    static let cap = 20

    private(set) var entries: [Entry] = []
    /// The account `entries` was loaded for. Empty before the first load.
    private var account = ""

    /// ⚠️ LOADED HERE, NOT ON THE PAGE'S `onAppear`, AND THAT IS ABOUT ONE FRAME. `onAppear` fires
    /// AFTER the first body pass, so a store that waited for it would hand the first render an empty
    /// list — and an empty Recent draws the "nothing searched yet" state. The whole list would flash
    /// through it. Nothing observes this object while its own initialiser runs, so loading here is
    /// the one place a write is free.
    private init() { syncAccount() }

    /// Re-read for whoever is signed in NOW. Cheap and idempotent; the page calls it every time it
    /// appears so a sign-out between two openings cannot leave the previous account's list on screen.
    func start() { syncAccount() }

    /// ⚠️ THE `twin` ARGUMENT IS A DE-DUPLICATION, AND WITHOUT IT ONE PERSON APPEARS TWICE.
    /// Opening somebody from the People section is what CREATES the chat with them, so the next
    /// search finds them under Chats — record that and Recent holds two rows for one human, one
    /// saying their username and one showing a conversation. Each kind names the other's id so the
    /// newer row replaces the older instead of joining it.
    func record(chat: Conversation, me: String) {
        // ⚠️ `otherUid` RETURNS A PLAIN STRING AND ANSWERS "" FOR A GROUP, not nil. Tested for
        // emptiness rather than unwrapped, or a group's twin would be the id "person:".
        let other = chat.isGroup ? "" : chat.otherUid(me)
        let twin = other.isEmpty ? "\(Kind.group.rawValue):\(chat.id)" : "\(Kind.person.rawValue):\(other)"
        remember(Entry(kind: .chat, key: chat.id, title: chat.displayName(me), handle: ""), twin: twin)
    }

    func record(person: UserProfile, me: String) {
        let twin = me.isEmpty ? nil : "\(Kind.chat.rawValue):\(ChatService.convId(me, person.id))"
        remember(Entry(kind: .person, key: person.id,
                       title: person.name.isEmpty ? person.handle : person.name,
                       handle: person.handle),
                 twin: twin)
    }

    func record(group: PublicGroupHit) {
        remember(Entry(kind: .group, key: group.cid, title: group.title, handle: group.handle,
                       photo: group.photoUrl ?? "", channel: group.isChannel, label: group.label),
                 twin: "\(Kind.chat.rawValue):\(group.cid)")
    }

    /// One row (owner 2026-11-19: "I can't remove one recent chat"): a long press on a Recent row
    /// offers Remove from Recent. Every entry with that id goes, whatever kind recorded it.
    func remove(key: String) {
        syncAccount()
        let next = entries.filter { $0.key != key }
        guard next.count != entries.count else { return }
        entries = next
        persist()
    }

    /// A public group remembered here that the server says is not public any more (deleted, made
    /// private, its @name dropped; owner 2026-12-03, `GroupDirectory.noteGone`). Only the `.group`
    /// entry goes: a chat entry is drawn from the live chat list and needs no help.
    func forgetPublicGroup(cid: String) {
        syncAccount()
        let next = entries.filter { !($0.kind == .group && $0.key == cid) }
        guard next.count != entries.count else { return }
        entries = next
        persist()
    }

    /// Everything, at once.
    func clear() {
        syncAccount()
        entries = []
        persist()
    }

    private func remember(_ e: Entry, twin: String?) {
        syncAccount()
        // Recorded again = MOVED, never duplicated — and the same for the other kind's row for the
        // same person (see `record(chat:me:)`).
        var next = entries.filter { $0.id != e.id && $0.id != twin }
        next.insert(e, at: 0)
        if next.count > Self.cap { next = Array(next.prefix(Self.cap)) }
        entries = next
        persist()
    }

    private func syncAccount() {
        let uid = AuthService.shared.uid ?? ""
        guard uid != account else { return }
        account = uid
        entries = Self.load(for: uid)
    }

    private static func key(for uid: String) -> String { "recentSearches.v1.\(uid)" }

    private static func load(for uid: String) -> [Entry] {
        guard !uid.isEmpty,
              let raw = UserDefaults.standard.array(forKey: key(for: uid)) as? [[String: String]]
        else { return [] }
        return raw.compactMap { d in
            guard let k = d["k"], let kind = Kind(rawValue: k),
                  let key = d["i"], !key.isEmpty else { return nil }
            return Entry(kind: kind, key: key, title: d["t"] ?? "", handle: d["h"] ?? "", photo: d["p"] ?? "",
                         channel: d["c"] == "1", label: d["l"] ?? "")
        }
    }

    private func persist() {
        guard !account.isEmpty else { return }
        let raw = entries.map { ["k": $0.kind.rawValue, "i": $0.key, "t": $0.title, "h": $0.handle, "p": $0.photo,
                                 "c": $0.channel ? "1" : "", "l": $0.label] }
        UserDefaults.standard.set(raw, forKey: Self.key(for: account))
    }
}

// MARK: - The page's model

/// One row of the search page. Deliberately just a KIND and a KEY: the row's content is looked up
/// live when the cell is built, so a row never carries a frozen copy of a conversation.
struct SearchPageRow: Identifiable, Equatable {
    /// `publicGroup` (2026-10-19 groups v2): a public group I am not in, from the server's search.
    /// `message`: a message found in the phone's own index (key "cid/messageId");
    /// `messageLoading`: a placeholder row while that index is still being built.
    enum Kind: String, CaseIterable, Equatable {
        case chat, group, person, recentChat, recentPerson, publicGroup, findChannels, message, messageLoading
        /// `contact`: somebody I gave a name to (`ContactNames`) with no chat yet, key = uid.
        /// `invitePhone`: the query is a phone number, key = the query (see `phoneNumber(in:)`).
        case contact, invitePhone
        /// `dateSuggest`: "Messages in March 2025", key = the range's `key`.
        /// `personSuggest`: "Messages from Abdi", key = their uid.
        case dateSuggest, personSuggest
        /// `postLink`: a pasted channel post link, resolved to its post. key = "cid/messageId".
        case postLink
        /// `messagesCapped`: the note under the last found message that only each chat's newest
        /// messages are searched (Search fix #42). Not a result, not tappable. key = "".
        case messagesCapped
        /// Under the Channels filter (owner 2026-12-02): `joinedChannels` is the one row holding the
        /// horizontal strip of channels I follow or run, key = their ids joined by "," (so the
        /// table redraws it when the set changes); `suggestChannel` is a public channel I am not
        /// in, from Discover or the server's search, key = its cid.
        case joinedChannels, suggestChannel
    }
    let kind: Kind
    /// Conversation id for a chat or a group (a public group too), uid for a person.
    let key: String
    var id: String { "\(kind.rawValue):\(key)" }
}

/// A labelled run of rows. `title` nil collapses the heading the way the chat list's does.
struct SearchPageSection: Equatable {
    var title: String?
    /// The control at the heading's right, by id: "clear" (Recent), "global" or "messages"
    /// (Show More / Show Less). Nil: none.
    var action: String? = nil
    /// What that control says.
    var actionTitle: String? = nil
    /// Recent rows: a long press offers Remove from Recent.
    var isRecent = false
    /// A small spinner beside the heading: the server is still answering this query.
    var loading = false
    var rows: [SearchPageRow] = []
}

// MARK: - Filter bar

/// ⛔ THE SEARCH FILTER BAR IS OURS (owner 2026-12-01: "Make the Search filter bar design different
/// from the reference app. I want a unique, modern UI for Fariin. Only include these filters: Chats,
/// Channels, Groups."). Three glass pills right under the search field, not a tab bar at the bottom.
/// None picked = everything; a pill tapped again lets go.
enum SearchKindFilter: String, CaseIterable, Identifiable, Hashable {
    case chats, channels, groups
    var id: String { rawValue }

    var title: String {
        switch self {
        case .chats: return "Chats"
        case .channels: return "Channels"
        case .groups: return "Groups"
        }
    }

    var symbol: String {
        switch self {
        case .chats: return "person.2"
        case .channels: return "megaphone"
        case .groups: return "person.3"
        }
    }

    /// The kind a chat is, by the same rule the chat folders use (`ChatFolder.typeTakes`): the
    /// official channel and every channel are channels, other groups are groups, the rest 1:1.
    static func of(_ c: Conversation) -> SearchKindFilter {
        if c.isChannel || OfficialChannel.isOfficial(c.id) { return .channels }
        return c.isGroup ? .groups : .chats
    }

    /// A message's chat, when only its id is known: the live chat when this phone has it, otherwise
    /// the id's shape (a 1:1 id is "uidA_uidB").
    static func of(cid: String, in chats: [String: Conversation]) -> SearchKindFilter {
        if let c = chats[cid] { return of(c) }
        if OfficialChannel.isOfficial(cid) { return .channels }
        return cid.contains("_") ? .chats : .groups
    }
}

/// The row of three pills. `counts` is how many results of each kind the current query has;
/// `showCounts` false (an empty query) hides every badge.
struct SearchFilterBar: View {
    let counts: [SearchKindFilter: Int]
    let showCounts: Bool
    @Binding var selected: SearchKindFilter?

    private static let spring = Animation.spring(response: 0.35, dampingFraction: 0.8)

    var body: some View {
        HStack(spacing: 8) {
            ForEach(SearchKindFilter.allCases) { f in
                pill(f)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 8)
        .animation(Self.spring, value: counts)
        .animation(Self.spring, value: showCounts)
    }

    private func count(_ f: SearchKindFilter) -> Int {
        showCounts ? (counts[f] ?? 0) : 0
    }

    private func pill(_ f: SearchKindFilter) -> some View {
        let on = selected == f
        let n = count(f)
        return Button {
            tap(f)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: f.symbol)
                    .font(.system(size: 13, weight: .semibold))
                Text(f.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                if n > 0 {
                    badge(n, on: on)
                }
            }
            .foregroundStyle(on ? Color.fariinAction : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(Capsule().fill(Color.fariinAction.opacity(on ? 0.16 : 0)))
            .liquidGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(n > 0 ? "\(f.title), \(n)" : f.title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func badge(_ n: Int, on: Bool) -> some View {
        Text("\(n)")
            .font(.system(size: 12, weight: .semibold))
            .monospacedDigit()
            .contentTransition(.numericText(value: Double(n)))
            .padding(.horizontal, 6)
            .frame(minWidth: 20, minHeight: 18)
            .background(Capsule().fill(on ? Color.fariinAction.opacity(0.16) : Color(uiColor: .tertiarySystemFill)))
            .transition(.scale.combined(with: .opacity))
    }

    private func tap(_ f: SearchKindFilter) {
        UISelectionFeedbackGenerator().selectionChanged()
        withAnimation(Self.spring) {
            selected = (selected == f) ? nil : f
        }
    }
}

// MARK: - Date and person suggestions

/// ⛔ DATES AND PEOPLE ARE SUGGESTION ROWS, NOT BAR PILLS (owner 2026-12-01: the bar holds only
/// Chats, Channels, Groups). The reference app turns typed dates and matching people into chips
/// that become tokens; ours are rows at the top of the results that become chips in a line under
/// the bar, and the chips narrow the Messages section.

/// A span of time the Messages section can be limited to. `from` is the first second, `to` the
/// last (a month: the 1st at 00:00 to the last day at 23:59:59).
struct SearchDateRange: Equatable {
    let from: Date
    let to: Date
    /// The chip's words: "March 2025", "Today", "Mar 5, 2025".
    let title: String
    /// The suggestion row's words: "Messages in March 2025".
    let rowTitle: String
    /// The query with the date's words taken out; it goes back into the field on the tap.
    var rest: String = ""

    var key: String { "\(Int(from.timeIntervalSince1970))-\(Int(to.timeIntervalSince1970))" }

    func contains(_ d: Date) -> Bool { d >= from && d < to.addingTimeInterval(1) }
}

/// A person the Messages section can be limited to: only what they wrote.
struct SearchPersonPick: Equatable {
    let uid: String
    let name: String
    let photo: String?
    /// Their @name, set only when another offered person has the same name, so two rows never
    /// read the same. Empty otherwise.
    var handle: String = ""

    /// "Kasim", or "Kasim (@kasim882)" when the name alone is not enough.
    var label: String {
        guard !handle.isEmpty else { return name }
        return "\(name) (\(handle.hasPrefix("@") ? handle : "@" + handle))"
    }
}

/// Reads a typed query as a date. Same rules as the reference app's date suggestions, in our
/// words: at least 3 characters; "today", "yesterday"; a year ("2025"); a month ("march",
/// "mar 2025"); a weekday ("monday"); a written date ("5/3/2025", "march 5", "2025-03-05").
/// A date can be part of a longer query ("invoice march 2025"): the longest run of up to three
/// words that reads as one wins, and the other words are kept as `rest`.
@MainActor enum SearchDateSuggest {
    /// Rows offered at most for one query.
    static let maxRows = 3
    /// Nothing before this year: Fariin has no messages from earlier.
    static let floorYear = 2020

    /// Gregorian whatever the phone's calendar is (typed years are Gregorian), in the phone's zone.
    private static var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        c.locale = .current
        return c
    }

    /// The names typed words are matched against: English (the app's language), folded.
    private static let english: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.locale = Locale(identifier: "en_US_POSIX")
        return c
    }()
    private static let months = SearchDateSuggest.english.monthSymbols.map(SearchDateSuggest.fold)
    private static let shortMonths = SearchDateSuggest.english.shortMonthSymbols.map(SearchDateSuggest.fold)
    private static let weekdays = SearchDateSuggest.english.weekdaySymbols.map(SearchDateSuggest.fold)
    private static let shortWeekdays = SearchDateSuggest.english.shortWeekdaySymbols.map(SearchDateSuggest.fold)

    private static let monthYear: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMMyyyy")
        return f
    }()
    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespaces))
    }

    static func suggestions(for query: String, now: Date = Date()) -> [SearchDateRange] {
        let words = query.split(separator: " ").map(String.init)
        guard !words.isEmpty, words.count <= 8 else { return [] }
        for len in stride(from: min(3, words.count), through: 1, by: -1) {
            for start in 0...(words.count - len) {
                let span = words[start..<(start + len)].joined(separator: " ")
                let found = parse(span, now: now)
                guard !found.isEmpty else { continue }
                let rest = (Array(words[..<start]) + Array(words[(start + len)...])).joined(separator: " ")
                return found.prefix(maxRows).map { r in
                    var r = r
                    r.rest = rest
                    return r
                }
            }
        }
        return []
    }

    /// One span, read as a date. Newest first.
    private static func parse(_ span: String, now: Date) -> [SearchDateRange] {
        let t = fold(span)
        guard t.count >= 3 else { return [] }
        let c = cal
        let thisYear = c.component(.year, from: now)
        var out: [SearchDateRange] = []

        // Today / Yesterday, typed whole or begun (4 letters at least, so "yes" is not a date).
        if t == "today" || (t.count >= 4 && "today".hasPrefix(t)) {
            if let r = day(c.startOfDay(for: now), title: "Today", row: "Messages from Today") { out.append(r) }
            return out
        }
        if t == "yesterday" || (t.count >= 4 && "yesterday".hasPrefix(t)) {
            if let y = c.date(byAdding: .day, value: -1, to: c.startOfDay(for: now)),
               let r = day(y, title: "Yesterday", row: "Messages from Yesterday") { out.append(r) }
            return out
        }

        guard t.allSatisfy({ $0.isLetter || $0.isNumber || $0 == " " || $0 == "," || $0 == "/" || $0 == "-" || $0 == "." })
        else { return [] }
        let letters = String(t.filter { $0.isLetter })
        let numbers = t.split(whereSeparator: { !$0.isNumber }).map(String.init)
        let year4 = numbers.first { $0.count == 4 }.flatMap { Int($0) }

        // A year alone.
        if letters.isEmpty, numbers.count == 1, let y = year4 {
            guard y >= floorYear, y <= thisYear,
                  let s = c.date(from: DateComponents(year: y, month: 1, day: 1)),
                  let next = c.date(byAdding: .year, value: 1, to: s) else { return [] }
            return [SearchDateRange(from: s, to: next.addingTimeInterval(-1),
                                    title: String(y), rowTitle: "Messages in \(y)")]
        }

        // A month, with a year or alone (then its latest few that have begun).
        if !letters.isEmpty, numbers.isEmpty || (numbers.count == 1 && year4 != nil),
           let m = monthIndex(letters) {
            let years: [Int] = year4.map { [$0] } ?? Array(stride(from: thisYear, through: floorYear, by: -1))
            for y in years where y >= floorYear && y <= thisYear {
                guard let s = c.date(from: DateComponents(year: y, month: m, day: 1)), s <= now,
                      let next = c.date(byAdding: .month, value: 1, to: s) else { continue }
                let title = monthYear.string(from: s)
                out.append(SearchDateRange(from: s, to: next.addingTimeInterval(-1),
                                           title: title, rowTitle: "Messages in \(title)"))
                if out.count >= maxRows { break }
            }
            return out
        }

        // A weekday: its latest few, today included.
        if !letters.isEmpty, numbers.isEmpty, let w = weekdayIndex(letters) {
            var d = c.startOfDay(for: now)
            while out.count < maxRows {
                if c.component(.weekday, from: d) == w {
                    let title = d.formatted(.dateTime.weekday(.wide).month(.abbreviated).day())
                    if let r = day(d, title: title, row: "Messages on \(title)") { out.append(r) }
                }
                guard let prev = c.date(byAdding: .day, value: -1, to: d) else { break }
                d = prev
            }
            return out
        }

        // A written date. Only with a number in it AND either a separator between numbers or a
        // month name, so "at 5" or a lone number is never read as a time today.
        guard !numbers.isEmpty else { return [] }
        let hasSeparator = t.contains("/") || t.contains("-") || t.contains(".")
        let hasMonth = t.split(whereSeparator: { !$0.isLetter }).contains { monthIndex(String($0)) != nil }
        guard hasSeparator || hasMonth, let detector = Self.detector else { return [] }
        var date: Date?
        for candidate in [t, t.replacingOccurrences(of: ".", with: "/")] {
            let ns = candidate as NSString
            if let hit = detector.firstMatch(in: candidate, options: [], range: NSRange(location: 0, length: ns.length)),
               hit.range.length >= ns.length - 1, let d = hit.date {
                date = d
                break
            }
        }
        guard var d = date.map({ c.startOfDay(for: $0) }) else { return [] }
        // No year typed: the latest one that has begun.
        let yearTyped = year4 != nil || numbers.count >= 3
        if !yearTyped, d > now, let back = c.date(byAdding: .year, value: -1, to: d) { d = back }
        guard d <= now, c.component(.year, from: d) >= floorYear else { return [] }
        let title = d.formatted(.dateTime.day().month(.abbreviated).year())
        if let r = day(d, title: title, row: "Messages on \(title)") { out.append(r) }
        return out
    }

    /// One whole day, from its first second to its last.
    private static func day(_ start: Date, title: String, row: String) -> SearchDateRange? {
        guard let next = cal.date(byAdding: .day, value: 1, to: start) else { return nil }
        return SearchDateRange(from: start, to: next.addingTimeInterval(-1), title: title, rowTitle: row)
    }

    /// 1...12, when the word is a month's short name or begins its full name ("mar", "marc").
    private static func monthIndex(_ w: String) -> Int? {
        for i in 0..<months.count where w == shortMonths[i] || (w.count >= shortMonths[i].count && months[i].hasPrefix(w)) {
            return i + 1
        }
        return nil
    }

    /// 1 (Sunday)...7, by the same rule.
    private static func weekdayIndex(_ w: String) -> Int? {
        for i in 0..<weekdays.count where w == shortWeekdays[i] || (w.count >= shortWeekdays[i].count && weekdays[i].hasPrefix(w)) {
            return i + 1
        }
        return nil
    }
}

/// The chips picked from the suggestion rows, in a line under the filter bar. Each is a small
/// glass capsule with an x that takes it away.
struct SearchChipLine: View {
    let person: SearchPersonPick?
    let date: SearchDateRange?
    var onRemovePerson: () -> Void
    var onRemoveDate: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if let person {
                chip(title: person.name, label: "Messages from \(person.name)", remove: onRemovePerson) {
                    AvatarView(name: person.name, photoUrl: person.photo, size: 22)
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            if let date {
                chip(title: date.title, label: date.rowTitle, remove: onRemoveDate) {
                    Image(systemName: "calendar")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.fariinAction)
                }
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func chip<Icon: View>(title: String, label: String, remove: @escaping () -> Void,
                                  @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: 6) {
            icon()
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Button(action: remove) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Remove \(label)")
        }
        .padding(.leading, 6)
        .padding(.trailing, 4)
        .frame(height: 32)
        .liquidGlass(Capsule())
        .accessibilityElement(children: .contain)
    }
}

// MARK: - The page

/// Kept across body passes without being state, so writing it while the model is built never
/// asks SwiftUI for another pass. `recentOrder`: the Recent order each query first showed, so a
/// row never moves under the finger while the page is up (the reference app freezes it the same
/// way, one list per query).
final class SearchPageMemo {
    var recentOrder: [String: [String]] = [:]
    /// The query the message index was last asked to catch up for.
    var messagesStartedFor = ""
    /// The date rows worked out for one query, so a body pass does not read the date again.
    var dateSuggestFor = ""
    var dateSuggest: [SearchDateRange] = []
    /// A suggestion tapped just emptied the field on purpose (its words became a chip): that one
    /// empty query keeps the chips. Any other emptying (the field's X) takes them off.
    var keepChipsOnEmpty = false
}

/// ⛔ WHAT EACH SECTION HOLDS, AND WHY IN THIS ORDER (rebuilt 2026-12-01 from the reference app's
/// global search, owner: "copy the search, go deep").
///
/// Typed query, top to bottom, every chat or person shown once (the first section that has them
/// keeps them):
///   1. Recent             : things searched before that still match, in the order the page first
///                           showed them for this query
///   2. Chats and Contacts : my chats, groups and channels whose name, @name or the other person's
///                           username matches, in the chat list's own order (pinned, then newest)
///   3. Global Search      : people and public groups from the server, 3 until Show More (20)
///   4. Messages           : messages on this phone that match, newest first, all of them (50 a page)
///
/// Empty query: the top people row and Recent, and nothing else.
struct ChatSearchPage: View {
    /// Already trimmed by the caller (`searchTrimmed`), so this page never re-answers that question.
    let query: String
    let me: String
    let dark: Bool
    /// True while the server lookup for THIS query is out (or has not started yet). It is the only
    /// thing the full-page placeholder waits for (owner 2026-12-01, "akrea").
    var searching: Bool
    /// The lowercased query `people`, `myPeople` and `groups` answer. While it differs from
    /// `query` (a new lookup is out) only rows that still match the text typed now may show.
    var remoteAnswered: String = ""
    /// The server call for `query` failed and has no answer yet: the empty page says so, with
    /// Retry, rather than "No Results" (the Chats tab keeps retrying on its own).
    var remoteFailed: Bool = false
    var onRetrySearch: () -> Void = {}

    /// ⚠️ CLOSURES, NOT ARRAYS, AND THE REASON IS THIS FILE'S NEIGHBOUR. `visible` filters and sorts
    /// every conversation on each read and `newPeople` reads it again; the chat list's own note says
    /// so. Handed as arrays they would be computed on every pass of the chat list's body, search
    /// active or not. Handed as closures they are computed only when this page actually draws
    /// results — which is only while the field is focused AND something has been typed.
    var chats: () -> [Conversation]
    var people: () -> [UserProfile]
    /// People the server found that I already chat with (its `my` list, new servers only). They go
    /// in Chats and Contacts, never in Global Search.
    var myPeople: () -> [UserProfile] = { [] }
    /// Public groups and channels from the same server answer as `people` (one call since
    /// 2026-12-01; this page used to make its own second call).
    var groups: () -> [PublicGroupHit]
    /// The server's ranking of `people` and `groups` together ("u:uid" / "g:cid").
    var globalOrder: () -> [String] = { [] }
    /// The chat list's own long-press menu and peek, for chat results here.
    var chatMenu: (Conversation) -> [UIMenuElement] = { _ in [] }
    var chatPeek: ((Conversation) -> UIViewController)? = nil
    /// The stranger row itself, still built by the chat list — the same handover `ChatListTable`
    /// already uses, and for the same reason: `newPersonRow` stays the single place that row is
    /// described, privacy rules included.
    var personRow: (UserProfile) -> AnyView

    var onOpenChat: (Conversation) -> Void
    /// A found message: its chat, opened at that message (the reference app scrolls to it).
    var onOpenMessage: (Conversation, String) -> Void
    var onOpenPerson: (UserProfile) -> Void
    var onOpenPublicGroup: (PublicGroupTarget) -> Void
    var onSuggest: (String) -> Void = { _ in }

    @Environment(\.dismissSearch) private var dismissSearch
    private var repo = ConversationsRepository.shared
    private var recents = RecentSearches.shared
    /// A recent person's profile fetch failed (offline, or the account is gone) and there was no
    /// existing chat with them to fall back to, so tapping the row did nothing to open on.
    @State private var recentPersonOpenFailed = false
    /// Show More on Global Search. Kept for the whole search, not reset per query (the reference
    /// app keeps it too); Show Less in the same place folds it again.
    @State private var showAllPeople = false
    /// Bumped by Show More / Show Less, the one change of rows the table animates.
    @State private var animateSeq = 0
    /// The full-page placeholder has gone once on this page: later hides fade.
    @State private var shimmerHidOnce = false
    /// The query whose Messages stopped waiting for Global Search (`messagesHeldMax` after it was
    /// typed). Offline or on a slow line the server call runs up to 8 s and its fallback longer;
    /// this phone's own messages must not wait that long behind it.
    @State private var messagesHoldOver = ""
    static let messagesHeldMax: UInt64 = 1_200_000_000
    /// A pasted channel post link, resolved to its channel and post (`resolvePostLink`).
    @State private var linkedPost: LinkedPost? = nil
    struct LinkedPost: Equatable {
        let query: String
        let cid: String
        let mid: String
        let title: String
        let photo: String?
    }
    /// How many messages are drawn: 50, then 80 more each time the list nears its end.
    @State private var messagePage = ChatSearchPage.messagesFirstPage
    /// The messages matching `messageHitsQuery`, newest first.
    @State private var messageHits: [SearchableMessage] = []
    @State private var messageHitsQuery = ""
    @State private var showFindChannels = false
    @State private var memo = SearchPageMemo()
    /// The filter bar's pick (nil: everything). Lives as long as the page, so closing the search
    /// clears it.
    @State private var kindFilter: SearchKindFilter? = nil
    /// The chips under the filter bar, picked from the suggestion rows: Messages only from this
    /// span of time, only from this person. Both can be on, with the bar too.
    @State private var dateChip: SearchDateRange? = nil
    @State private var personChip: SearchPersonPick? = nil
    /// Show Full List on Channels You Joined: the strip unfolds into one chat row per channel.
    @State private var showAllJoined = false
    /// Discover's public channels (`ExploreCache`), the Similar Channels rows under the Channels filter.
    @State private var discoverChannels: [ChannelService.Discovered] = []
    /// Global results shown before Show More (the reference collapses its global section past 3).
    static let globalCollapsed = 3
    /// Global results shown after Show More (the server's own limit).
    static let globalMax = 20
    /// Messages: every hit, 50 first, then 80 more each time the list nears its end (the
    /// reference app folds only its public hashtag posts at 3, never the Messages section).
    static let messagesFirstPage = 50
    static let messagesNextPage = 80

    init(query: String, me: String, dark: Bool, searching: Bool,
         remoteAnswered: String = "",
         remoteFailed: Bool = false,
         onRetrySearch: @escaping () -> Void = {},
         chats: @escaping () -> [Conversation],
         people: @escaping () -> [UserProfile],
         myPeople: @escaping () -> [UserProfile] = { [] },
         groups: @escaping () -> [PublicGroupHit] = { [] },
         globalOrder: @escaping () -> [String] = { [] },
         chatMenu: @escaping (Conversation) -> [UIMenuElement] = { _ in [] },
         chatPeek: ((Conversation) -> UIViewController)? = nil,
         personRow: @escaping (UserProfile) -> AnyView,
         onOpenChat: @escaping (Conversation) -> Void,
         onOpenMessage: @escaping (Conversation, String) -> Void,
         onOpenPerson: @escaping (UserProfile) -> Void,
         onOpenPublicGroup: @escaping (PublicGroupTarget) -> Void,
         onSuggest: @escaping (String) -> Void = { _ in }) {
        self.query = query
        self.me = me
        self.dark = dark
        self.searching = searching
        self.remoteAnswered = remoteAnswered
        self.remoteFailed = remoteFailed
        self.onRetrySearch = onRetrySearch
        self.chats = chats
        self.people = people
        self.myPeople = myPeople
        self.groups = groups
        self.globalOrder = globalOrder
        self.chatMenu = chatMenu
        self.chatPeek = chatPeek
        self.personRow = personRow
        self.onOpenChat = onOpenChat
        self.onOpenMessage = onOpenMessage
        self.onOpenPerson = onOpenPerson
        self.onOpenPublicGroup = onOpenPublicGroup
        self.onSuggest = onSuggest
    }

    /// Every name and @name search could show on this phone: what a typo is most likely aiming at.
    /// Only chats the page can list (no pending request, nothing cleared, no 1:1 nobody wrote in,
    /// no groups while they are off), so "Did you mean" never offers a dead end or a request
    /// sender's name; plus the people I saved a name for. None for a "#" tag: a chat name is not
    /// what a mistyped tag is aiming at.
    private var knownNames: [String] {
        guard !query.hasPrefix("#") else { return [] }
        var out: [String] = []
        for c in repo.conversations where listable(c) && (Flags.groupsEnabled || !c.isGroup) {
            if !c.isGroup, c.lastMessageCipher.isEmpty, !c.hasUnreadMark(me), !c.isPinned(me) { continue }
            out.append(c.displayName(me))
            if c.isGroup, !c.publicName.isEmpty { out.append(c.publicName) }
        }
        for p in ContactNames.shared.named where !BlockList.shared.contains(p.uid) { out.append(p.name) }
        return out
    }

    static let chipSpring = Animation.spring(response: 0.35, dampingFraction: 0.8)

    private var hasChips: Bool { dateChip != nil || personChip != nil }

    /// What the Messages section was found for: the query and the chips.
    private var messageKey: String {
        "\(query)|\(dateChip?.key ?? "")|\(personChip?.uid ?? "")"
    }

    /// A message the chips let through.
    private static func chipsTake(_ h: SearchableMessage, date: SearchDateRange?, person: SearchPersonPick?) -> Bool {
        if let date, !date.contains(h.date) { return false }
        if let person, h.authorId != person.uid { return false }
        return true
    }

    var body: some View {
        let model = buildModel()
        let shimmer = showsShimmer(model)
        // Worked out once a pass: it filters and sorts every chat, and three places below read it.
        let topPeers = peers
        ZStack {
            // ⚠️ OPAQUE, AND THAT IS THE WHOLE POINT OF THE PAGE. A translucent overlay would be the
            // chat list with a keyboard over it again, which is the screenshot he sent.
            Color(uiColor: .systemBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                // Right under the search field from the moment the page opens.
                SearchFilterBar(counts: model.counts, showCounts: !query.isEmpty || hasChips, selected: $kindFilter)
                if hasChips {
                    SearchChipLine(person: personChip, date: dateChip,
                                   onRemovePerson: { withAnimation(Self.chipSpring) { personChip = nil } },
                                   onRemoveDate: { withAnimation(Self.chipSpring) { dateChip = nil } })
                        .transition(.opacity)
                }
                results(model, shimmer: shimmer, peers: topPeers)
                    .onChange(of: shimmer) { _, on in if !on && !shimmerHidOnce { shimmerHidOnce = true } }
            }
        }
        .overlay(alignment: .bottomTrailing) { if query.isEmpty && !hasChips { findChannelsButton } }
        .onAppear { recents.start() }
        // The field cleared with its X: the chips go too, and the page is back to Recent.
        .onChange(of: query) { old, new in
            guard new.isEmpty, !old.isEmpty else { memo.keepChipsOnEmpty = false; return }
            if memo.keepChipsOnEmpty { memo.keepChipsOnEmpty = false; return }
            // Search review: backspacing the last letter (one character gone) keeps the chips, so
            // fixing the word under "From: Abdi" does not drop the filter; each chip has its own X.
            // The field's X (or cutting the whole word) empties more than one letter at once.
            guard hasChips, old.count > 1 else { return }
            withAnimation(Self.chipSpring) {
                dateChip = nil
                personChip = nil
            }
        }
        // A Recent person still being fetched opens nothing once the search has closed.
        .onDisappear {
            RecentOpening.shared.token &+= 1
            RecentOpening.shared.uid = nil
        }
        // The top row's order, worked out again (at most once a minute) whenever it is on screen.
        .task(id: query.isEmpty) { if query.isEmpty { TopPeersRating.shared.refresh(me: me) } }
        .sheet(isPresented: $showFindChannels) {
            // A channel opens the way a public result does, behind the sheet, then the search closes.
            DiscoverChannelsView(onOpen: { cid, handle in
                showFindChannels = false
                onOpenPublicGroup(PublicGroupTarget(cid: cid, name: handle))
                dismissSearch()
            }, opensInPlace: true)
            // A channel left from here shows its Undo here too (owner 2026-11-20), not only on the
            // chat list under this sheet.
            .overlay(alignment: .bottom) { LeaveUndoBar() }
        }
        // A pasted post link: its channel and post, looked up once per query.
        .task(id: query) { await resolvePostLink() }
        // Discover's channels, for Similar Channels, once the Channels filter is picked.
        .task(id: kindFilter == .channels) { await loadDiscoverChannels() }
        // The Messages hold has an end: past it they show whether or not the server answered.
        .task(id: "hold|\(query)") {
            try? await Task.sleep(nanoseconds: Self.messagesHeldMax)
            if !Task.isCancelled { messagesHoldOver = query }
        }
        // The message index: asked again when the query moves or the index has news.
        .task(id: "\(messageKey)|\(SearchMessageStore.shared.version)") { await findMessages() }
        .alert("Couldn't open", isPresented: $recentPersonOpenFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
    }

    /// The results under the filter bar: the table and the layers over it.
    @ViewBuilder private func results(_ model: PageModel, shimmer: Bool, peers: [Conversation]) -> some View {
        ZStack {
            SearchResultsTable(
                sections: model.sections,
                query: query,
                // Erased at the handover, because the table draws several unrelated row types
                // through one closure — see `SearchResultsTable.content`.
                content: { row in AnyView(content(row, model)) },
                onSelect: { row in select(row, model) },
                onAction: { id in headerAction(id) },
                onNearBottom: { loadMoreMessages() },
                header: peers.isEmpty ? nil : AnyView(TopPeersRow(peers: peers, me: me, onOpen: openPeer,
                                                                        chatMenu: chatMenu, chatPeek: chatPeek)),
                animateSeq: animateSeq,
                look: model.look,
                chatFor: { row in
                    switch row.kind {
                    case .chat, .group, .recentChat: return model.chats[row.key]
                    default: return nil
                    }
                },
                chatMenu: chatMenu,
                chatPeek: chatPeek)

            // The bottom edge fades the rows into the page (the reference app's results edge):
            // as tall as the bottom inset plus 8, the fade over its first 50 at most.
            if !shimmer { bottomFade }

            if model.isEmpty && peers.isEmpty && !shimmer {
                emptyState
                    .transition(.opacity.animation(.spring(duration: 0.4)))
            }
            // ⛔ THE PLACEHOLDER IS ITS OWN LAYER (2026-12-01, the reference app's search): it
            // appears at once and leaves by fading out over 0.2s after 0.1s, so the rows it covered
            // are simply there when it goes. Only while nothing at all can be shown yet and the
            // server is answering; local matches never wait for it.
            // The first time it goes on this page it goes at once (the reference app's first
            // transition is immediate); after that it fades.
            if shimmer {
                SearchShimmer()
                    .allowsHitTesting(false)
                    .transition(.asymmetric(
                        insertion: .identity,
                        removal: shimmerHidOnce ? AnyTransition.opacity.animation(.linear(duration: 0.2).delay(0.1))
                                                 : AnyTransition.identity))
            }
            // 2026-09-24 feature-audit: older chats are still being fetched for this search, so
            // more matches may come. Under the results, out of the way of the rows.
            if !query.isEmpty, repo.loadingWholeList, !shimmer {
                VStack { Spacer(); ProgressView().padding(.bottom, 16) }
                    .allowsHitTesting(false)
            }
        }
    }

    private var bottomFade: some View {
        GeometryReader { geo in
            let h = geo.safeAreaInsets.bottom + 8
            let solid = 1 - min(h, 50) / max(h, 1)
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                LinearGradient(stops: [.init(color: Color(uiColor: .systemBackground).opacity(0), location: 0),
                                       .init(color: Color(uiColor: .systemBackground), location: 1 - solid)],
                               startPoint: .top, endPoint: .bottom)
                    .frame(height: h)
            }
            .ignoresSafeArea(edges: .bottom)
        }
        .allowsHitTesting(false)
    }

    /// The full-page placeholder: a typed query with nothing to show yet, while the server answers.
    private func showsShimmer(_ m: PageModel) -> Bool {
        // With a chip on, only this phone's messages are shown: the server is not waited for.
        !query.isEmpty && !hasChips && searching && !m.hasResults
    }

    /// ⛔ FIND CHANNELS IS ONE ROUND BUTTON (owner 2026-10-31: "remove that card, one 44 pt circle
    /// above the keyboard with the find icon"). It rides the keyboard's top edge on the empty
    /// search and goes once something is typed, where results take the page.
    /// Filled like the compose pen (owner 2026-10-31): black with a white icon, white with a black one at night.
    private var findChannelsButton: some View {
        Button { showFindChannels = true } label: {
            Image(systemName: "safari")
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(Color.onFariinAction)
                .frame(width: 44, height: 44)
                .glassEffect(.regular.tint(Color.fariinAction).interactive(), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Find Channels")
        .padding(.trailing, 16).padding(.bottom, 12)
    }

    // MARK: Sections

    /// Everything the table needs for one pass: the sections, plus the lookup tables its cells read.
    private struct PageModel {
        var sections: [SearchPageSection] = []
        var chats: [String: Conversation] = [:]
        var people: [String: UserProfile] = [:]
        var groups: [String: PublicGroupHit] = [:]
        var recents: [String: RecentSearches.Entry] = [:]
        /// Named contacts with no chat: uid to the name I gave them.
        var contacts: [String: String] = [:]
        /// Found messages by row key ("cid/messageId").
        var messages: [String: SearchableMessage] = [:]
        /// Suggestion rows: date ranges by their key, people by uid.
        var dates: [String: SearchDateRange] = [:]
        var suggestPeople: [String: SearchPersonPick] = [:]
        /// Channels You Joined, in the strip's order, and Similar Channels by cid.
        var joined: [Conversation] = []
        var suggestedChannels: [String: ChannelService.Discovered] = [:]
        /// Results of each kind for the filter bar's badges, counted before the filter applies.
        var counts: [SearchKindFilter: Int] = [:]
        /// What the chat rows show (unread, muted, name, photo), as one number: when it moves while
        /// the rows stay the same, the table redraws the rows on screen (see `look(of:me:)`).
        var look = 0
        /// The Find Channels door does not count: with nothing else, the empty state still shows.
        var isEmpty: Bool { sections.allSatisfy { $0.rows.allSatisfy { $0.kind == .findChannels } } }
        /// Something real to show: a placeholder row for the message index is not a result, and
        /// neither is a date or "Messages from" suggestion (2026-12-02: three suggestion rows took
        /// the placeholder away while the server was still answering, and the page looked final).
        var hasResults: Bool {
            sections.contains { $0.rows.contains { r in
                r.kind != .findChannels && r.kind != .messageLoading
                    && r.kind != .dateSuggest && r.kind != .personSuggest
                    && r.kind != .messagesCapped
            } }
        }
    }

    private func buildModel() -> PageModel {
        var m = query.isEmpty && !hasChips ? recentModel() : resultsModel()
        m.look = Self.look(of: m.chats, me: me)
        return m
    }

    /// ⚠️ THE TABLE REDRAWS ONLY WHEN ITS ROW IDS CHANGE, so a chat row's unread count, mute or
    /// name would stay as first drawn while the page is up (a message landing in a found chat).
    /// This folds what those rows draw into one number; order-free, since `chats` is a dictionary.
    private static func look(of chats: [String: Conversation], me: String) -> Int {
        let now = Date().timeIntervalSince1970 * 1000
        var out = 0
        for (id, c) in chats {
            var h = Hasher()
            h.combine(id)
            h.combine(c.unread(me))
            h.combine(c.isMuted(me, now: now))
            h.combine(c.displayName(me))
            h.combine(c.displayPhoto(me))
            out ^= h.finalize()
        }
        return out
    }

    /// The top people row (owner 2026-10-25, the reference app's row above Recent): the people I
    /// chat with, 1:1 chats only, up to 20. Ordered by who I write to (`TopPeersRating`), then by
    /// the chat list's order for chats with no score yet. Only on an empty query.
    private var peers: [Conversation] {
        guard query.isEmpty, !hasChips else { return [] }
        // The row is 1:1 chats only: gone under Channels or Groups.
        if let f = kindFilter, f != .chats { return [] }
        let hidden = TopPeersHidden.shared.hidden(for: me)
        let list = repo.conversations.filter { c in
            !c.isGroup && c.id.contains("_") && !hidden.contains(c.id)
                && !c.otherUid(me).isEmpty && c.otherUid(me) != me
                && MessageRequests.stance(c, myUid: me) != .incoming && !c.isCleared(me) && !c.isArchived(me)
        }
        let score = TopPeersRating.shared.rating(for: me)
        let sorted = list.sorted { a, b in
            let sa = score[a.id] ?? 0, sb = score[b.id] ?? 0
            return sa != sb ? sa > sb : a.updatedAtMillis > b.updatedAtMillis
        }
        return Array(sorted.prefix(20))
    }

    /// A face in the top row (or its peek): pushed first, then the search closes, the same order
    /// `select` uses. Without the dismiss the chat sat on top of a still-open search.
    private func openPeer(_ c: Conversation) {
        recents.record(chat: c, me: me)
        onOpenChat(c)
        dismissSearch()
    }

    private func recentModel() -> PageModel {
        var m = PageModel()
        var rows: [SearchPageRow] = []
        // A conversation lookup for the whole list, once, rather than a scan per entry.
        var byId: [String: Conversation] = [:]
        // A pending request is not a chat (owner, 2026-09-11) — the same filter the chat list
        // applies, so a request remembered here from before it was hidden cannot resurface. A
        // cleared or archived chat is filtered the same way `MainShell.visible` filters it, so
        // one you cleared or archived cannot resurface with its name and last message either.
        for c in repo.conversations
            where MessageRequests.stance(c, myUid: me) != .incoming && !c.isCleared(me) && !c.isArchived(me) {
            byId[c.id] = c
        }

        // One row per chat: a person remembered before the chat existed and the chat itself
        // would otherwise both draw it.
        var chatRows = Set<String>()
        for e in recents.entries {
            switch e.kind {
            case .chat:
                // ⛔ THE SECOND PRUNING RULE. A remembered chat is drawn from the LIVE conversation,
                // so its name and photo are today's. A chat that is no longer in the list (deleted,
                // archived, cleared, or a different account's) has nothing to draw and is simply
                // skipped: a row that cannot say who it is is worse than one fewer row.
                guard let c = byId[e.key], chatRows.insert(e.key).inserted else { continue }
                m.chats[e.key] = c
                rows.append(SearchPageRow(kind: .recentChat, key: e.key))
            case .person:
                // Our chat exists now (I wrote to them since): drawn as the live chat, with its
                // name, unread count and menu, as a typed query already draws it.
                let cid = ChatService.convId(me, e.key)
                if let c = byId[cid] {
                    guard chatRows.insert(cid).inserted else { continue }
                    m.chats[cid] = c
                    rows.append(SearchPageRow(kind: .recentChat, key: cid))
                    continue
                }
                m.recents[e.key] = e
                rows.append(SearchPageRow(kind: .recentPerson, key: e.key))
            case .group:
                // In it now: the chat row. Otherwise the public group row from what was saved.
                if let c = byId[e.key] {
                    guard chatRows.insert(e.key).inserted else { continue }
                    m.chats[e.key] = c
                    rows.append(SearchPageRow(kind: .recentChat, key: e.key))
                } else if !GroupDirectory.isGone(cid: e.key), let hit = Self.savedGroup(e) {
                    m.groups[e.key] = hit
                    rows.append(SearchPageRow(kind: .publicGroup, key: e.key))
                    let cid = e.key
                    // Opens at once (2026-10-21); and asks whether it is still public, so one made
                    // private or deleted leaves Recent (owner 2026-12-03, `GroupDirectory.recheck`).
                    DispatchQueue.main.async { GroupDirectory.warm(cid: cid); GroupDirectory.recheck(cid: cid) }
                }
            }
        }
        // ⛔ THE DOOR TO PUBLIC CHANNELS (owner 2026-10-30: "where will channels show up"): a round
        // button above the keyboard (`findChannelsButton`, owner 2026-10-31), not a row here.
        if let f = kindFilter {
            let model = m
            rows = rows.filter { kind(of: $0, model) == f }
        }
        // ⛔ CHANNELS FILTER, NOTHING TYPED (owner 2026-12-02): every channel I follow or run in
        // the strip, newest first; then what is left of Recent (public channels I am not in);
        // then Discover's channels as Similar Channels.
        if kindFilter == .channels {
            rows.removeAll { $0.kind == .recentChat }
            let joined = repo.conversations
                .filter { SearchKindFilter.of($0) == .channels && listable($0) }
                .sorted { $0.updatedAtMillis > $1.updatedAtMillis }
            var out: [SearchPageSection] = []
            if let s = joinedChannelsSection(&m, joined) { out.append(s) }
            if !rows.isEmpty {
                out.append(SearchPageSection(title: "Recent", action: "clear", actionTitle: "Clear",
                                             isRecent: true, rows: rows))
            }
            if let s = similarChannelsSection(&m, hits: [], skip: Set(rows.map(\.key))) { out.append(s) }
            m.sections = out
            return m
        }
        m.sections = []
        if !rows.isEmpty {
            m.sections.append(SearchPageSection(title: "Recent", action: "clear", actionTitle: "Clear",
                                                isRecent: true, rows: rows))
        }
        return m
    }

    /// A chat the search page may show as a chat: not somebody's pending request to me (it lives on
    /// Message Requests only, and a blocked stranger's with it), not one I cleared. The same rules
    /// `MainShell.visible` and `recentModel` apply.
    private func listable(_ c: Conversation) -> Bool {
        MessageRequests.stance(c, myUid: me) != .incoming && !c.isCleared(me)
            && !(MessageRequests.rawStance(c, myUid: me) == .incoming && c.isBlockedByMe(me))
    }

    /// `chats` in match tiers (0 exact, 1 whole words, 2 the rest), stable inside each tier.
    private static func byMatch(_ chats: [Conversation], query: String, me: String) -> [Conversation] {
        let q = ChatSearch.normalize(query).split(separator: " ").map(String.init)
        guard !q.isEmpty, chats.count > 1 else { return chats }
        let whole = q.joined(separator: " ")
        func tier(_ c: Conversation) -> Int {
            var names = [c.displayName(me)]
            if c.isGroup {
                if !c.publicName.isEmpty { names.append(c.publicName) }
            } else {
                let other = c.otherUid(me)
                if !other.isEmpty, let h = ProfileStore.shared.known(other)?.handle ?? HandleIndex.handle(other) {
                    names.append(h)
                }
            }
            var best = 2
            for n in names where !n.isEmpty {
                let words = ChatSearch.normalize(n).split(separator: " ").map(String.init)
                if words.joined(separator: " ") == whole { return 0 }
                if q.allSatisfy({ words.contains($0) }) { best = 1 }
            }
            return best
        }
        return chats.enumerated()
            .map { (tier: tier($0.element), index: $0.offset, chat: $0.element) }
            .sorted { $0.tier != $1.tier ? $0.tier < $1.tier : $0.index < $1.index }
            .map { $0.chat }
    }

    /// Two queries the server would answer the same way: case, accents, "@" and punctuation aside.
    private static func sameQuery(_ a: String, _ b: String) -> Bool {
        ChatSearch.normalize(a).split(separator: " ") == ChatSearch.normalize(b).split(separator: " ")
    }

    /// A public group remembered in Recent, rebuilt from what was saved.
    private static func savedGroup(_ e: RecentSearches.Entry) -> PublicGroupHit? {
        PublicGroupHit(["kind": "group", "cid": e.key, "handle": e.handle,
                        "title": e.title, "photoUrl": e.photo, "channel": e.channel, "label": e.label])
    }

    // MARK: Channels filter (owner 2026-12-02)

    /// Channels You Joined: one row holding the horizontal strip, or after Show Full List one chat
    /// row per channel. Nil with no channel.
    private func joinedChannelsSection(_ m: inout PageModel, _ list: [Conversation]) -> SearchPageSection? {
        guard !list.isEmpty else { return nil }
        for c in list { m.chats[c.id] = c }
        m.joined = list
        let rows: [SearchPageRow]
        if showAllJoined {
            rows = list.map { SearchPageRow(kind: .group, key: $0.id) }
        } else {
            rows = [SearchPageRow(kind: .joinedChannels, key: list.map(\.id).joined(separator: ","))]
        }
        let folds = list.count > 1
        return SearchPageSection(title: "Channels You Joined",
                                 action: folds ? "joined" : nil,
                                 actionTitle: folds ? (showAllJoined ? "Show Less" : "Show Full List") : nil,
                                 rows: rows)
    }

    /// Similar Channels: Discover's public channels (all of them with nothing typed, those whose
    /// name or @name match otherwise), then the server's public channels for the query. Never a
    /// channel I follow or run, never one already shown in `skip`.
    private func similarChannelsSection(_ m: inout PageModel, hits: [PublicGroupHit],
                                        skip: Set<String>) -> SearchPageSection? {
        var taken = skip
        for c in repo.conversations where SearchKindFilter.of(c) == .channels || c.isGroup { taken.insert(c.id) }
        // A News-only follow is not a chat while News is on: it may show here as a channel hit
        // (newsfeed SPEC 6.8 consumer table); `follows` answers false for it then.
        for cid in ChannelFollows.shared.entries.keys where ChannelFollows.shared.follows(cid) { taken.insert(cid) }
        var candidates: [ChannelService.Discovered] = discoverChannels.filter { d in
            query.isEmpty || ChatSearch.peerMatch(query: query, names: [d.title, d.handle])
        }
        let follows = ChannelFollows.shared
        for g in hits where g.isChannel && (!g.isMember || (follows.isNewsOnly(g.cid) && !follows.follows(g.cid))) {
            candidates.append(Self.discovered(from: g))
        }
        var rows: [SearchPageRow] = []
        for d in candidates {
            guard rows.count < Self.globalMax else { break }
            // Explore's kept answer can be a minute old: one gone private or deleted since is skipped.
            guard !GroupDirectory.isGone(cid: d.cid), taken.insert(d.cid).inserted else { continue }
            m.suggestedChannels[d.cid] = d
            rows.append(SearchPageRow(kind: .suggestChannel, key: d.cid))
            // The first few open with nothing to wait for, as Global Search's do.
            if rows.count <= 3 {
                let cid = d.cid
                DispatchQueue.main.async { GroupDirectory.warm(cid: cid) }
            }
        }
        guard !rows.isEmpty else { return nil }
        return SearchPageSection(title: "Similar Channels", loading: !query.isEmpty && searching, rows: rows)
    }

    /// A public channel the server's search found, in Discover's shape. Its description comes from
    /// a preview this phone already holds, when it has one.
    private static func discovered(from g: PublicGroupHit) -> ChannelService.Discovered {
        let p = GroupDirectory.cachedPreview(name: nil, cid: g.cid)
        let followers = g.memberCount > 0 ? g.memberCount : (p?.followerCount ?? 0)
        return ChannelService.Discovered(cid: g.cid, handle: g.handle, title: g.title, photoUrl: g.photoUrl,
                                         description: p?.description ?? "", followerCount: followers,
                                         verified: g.verified, label: g.label)
    }

    /// Discover's channels: what this phone kept at once, then the server's when the kept answer is old.
    private func loadDiscoverChannels() async {
        guard kindFilter == .channels else { return }
        if discoverChannels.isEmpty, let kept = ExploreCache.cachedChannels() { discoverChannels = kept }
        if let fresh = ExploreCache.freshChannels() {
            discoverChannels = fresh
            return
        }
        guard let rows = try? await ExploreCache.fetchChannels(), !Task.isCancelled else { return }
        discoverChannels = rows
    }

    /// A suggested channel tapped: kept in Recent, then opened the way a public result opens.
    private func openSuggested(_ d: ChannelService.Discovered) {
        let saved: [String: Any] = ["kind": "group", "cid": d.cid, "handle": d.handle, "title": d.title,
                                    "photoUrl": d.photoUrl ?? "", "channel": true, "label": d.label,
                                    "verified": d.verified, "memberCount": d.followerCount]
        if let g = PublicGroupHit(saved) { recents.record(group: g) }
        // Followed meanwhile: the chat, as a public result I am in opens.
        if let c = repo.conversations.first(where: { $0.id == d.cid }), c.users.contains(me) || c.isFollower(me) {
            onOpenChat(c)
            dismissSearch()
            return
        }
        onOpenPublicGroup(PublicGroupTarget(cid: d.cid, name: d.handle.isEmpty ? nil : d.handle))
        dismissSearch()
    }

    private func resultsModel() -> PageModel {
        var m = PageModel()
        let dateRows = dateSuggestionRows(&m)
        let suggestions: SearchPageSection? = dateRows.isEmpty ? nil : SearchPageSection(title: nil, rows: dateRows)
        // ⛔ A CHIP ON MEANS MESSAGES ONLY (the reference app drops its peer rows once a date or a
        // person token is set): the date rows still on offer, then the Messages they narrow, led
        // by the people still on offer (only a date chip can be on here).
        if hasChips {
            var out: [SearchPageSection] = []
            if let suggestions { out.append(suggestions) }
            let personRows = personSuggestionRows(&m, from: chats())
            if let messages = messageSection(&m, lead: personRows) { out.append(messages) }
            m.sections = out
            return m
        }
        // ⛔ ONE LIST OF WHO IS ALREADY ON THE PAGE (2026-12-01): chat ids and, for a 1:1 chat, the
        // other person's uid too. Each section skips what an earlier one showed, so one person is
        // never a Recent row, a chat and a Global Search row at once.
        var seen = Set<String>()
        func mark(_ c: Conversation) {
            seen.insert(c.id)
            if !c.isGroup {
                let other = c.otherUid(me)
                if !other.isEmpty { seen.insert(other) }
            }
        }
        // ⚠️ THE SERVER'S ROWS MAY ANSWER THE PREVIOUS QUERY: they stay on screen until the new
        // answer lands. Until then only those that also match what is typed now are kept (typing
        // on narrows them, a different word shows none), as `messageSection` does for messages.
        let stale: Bool = !remoteAnswered.isEmpty && !Self.sameQuery(remoteAnswered, query)
        let hits: [PublicGroupHit] = stale ? groups().filter { ChatSearch.peerMatch(query: query, names: [$0.title, $0.handle]) } : groups()
        let serverMine: [UserProfile] = stale ? myPeople().filter { ChatSearch.peerMatch(query: query, names: [$0.name, $0.handle]) } : myPeople()
        let serverPeople: [UserProfile] = stale ? people().filter { ChatSearch.peerMatch(query: query, names: [$0.name, $0.handle]) } : people()
        // A channel I follow is mine too: followers are not in `users` (the same test `select` makes).
        let mine = Set(repo.conversations.filter { $0.isGroup && ($0.users.contains(me) || $0.isFollower(me)) }.map { $0.id })

        // ⚠️ ALREADY FILTERED AND SORTED. `visible` has applied the query, the archive rule, the
        // never-messaged rule and the list filter; nothing here decides which chats match.
        var local = chats()
        var localIds = Set(local.map(\.id))
        // ⛔ A PUBLIC GROUP I AM IN, FOUND BY ITS @NAME — owner 2026-10-21 ("waraa3", No Results):
        // Global Search leaves out groups I am in, so one whose @name matched but whose title did
        // not showed nowhere. It goes with my chats, as my chat.
        for g in hits where g.isMember || mine.contains(g.cid) {
            guard !localIds.contains(g.cid), let c = repo.conversations.first(where: { $0.id == g.cid }) else { continue }
            local.append(c)
            localIds.insert(g.cid)
        }
        // ⛔ AN EXACT NAME FIRST (the reference app's local ranking): "ali" puts the chat named Ali
        // above pinned and newer chats that merely start with it. Three tiers, exact name or @name,
        // then every word a whole word, then the rest; the chat list's order inside each tier.
        local = Self.byMatch(local, query: query, me: me)
        var byId: [String: Conversation] = [:]
        for c in local { byId[c.id] = c }

        // 1. Recent: what I searched for before and still matches, pulled out of the local list.
        var recentRows: [SearchPageRow] = []
        let key = query.lowercased()
        let order: [String]
        if let frozen = memo.recentOrder[key] {
            order = frozen
        } else {
            order = recents.entries.map(\.id)
            memo.recentOrder[key] = order
        }
        var entries: [String: RecentSearches.Entry] = [:]
        for e in recents.entries where entries[e.id] == nil { entries[e.id] = e }
        for id in order {
            guard let e = entries[id] else { continue }
            switch e.kind {
            case .chat, .group:
                if let c = byId[e.key] {
                    guard !seen.contains(c.id) else { continue }
                    m.chats[c.id] = c
                    mark(c)
                    recentRows.append(SearchPageRow(kind: .recentChat, key: c.id))
                } else if e.kind == .group, !seen.contains(e.key), !GroupDirectory.isGone(cid: e.key),
                          ChatSearch.peerMatch(query: query, names: [e.title, e.handle]),
                          let hit = Self.savedGroup(e) {
                    m.groups[e.key] = hit
                    seen.insert(e.key)
                    recentRows.append(SearchPageRow(kind: .publicGroup, key: e.key))
                    // Still public? (owner 2026-12-03, see `GroupDirectory.recheck`.)
                    let cid = e.key
                    DispatchQueue.main.async { GroupDirectory.recheck(cid: cid) }
                }
            case .person:
                guard !seen.contains(e.key) else { continue }
                // Our chat, when it matched, is drawn as the chat.
                let cid = ChatService.convId(me, e.key)
                if let c = byId[cid] {
                    guard !seen.contains(cid) else { continue }
                    m.chats[cid] = c
                    mark(c)
                    recentRows.append(SearchPageRow(kind: .recentChat, key: cid))
                    continue
                }
                guard ChatSearch.peerMatch(query: query, names: [e.title, e.handle]) else { continue }
                m.recents[e.key] = e
                seen.insert(e.key)
                seen.insert(cid)
                recentRows.append(SearchPageRow(kind: .recentPerson, key: e.key))
            }
        }

        // 2. Chats and Contacts: chats, groups and channels together, in the chat list's order.
        var localRows: [SearchPageRow] = []
        for c in local where !seen.contains(c.id) {
            if !c.isGroup, seen.contains(c.otherUid(me)) { continue }
            m.chats[c.id] = c
            mark(c)
            localRows.append(SearchPageRow(kind: c.isGroup ? .group : .chat, key: c.id))
        }
        // Then the people I named but have no chat with, A-Z, at the end of the same section (the
        // reference app lists its contacts without a chat there too).
        // ⚠️ A CHAT ON THIS PAGE IS ALREADY IN `seen`; only that one replaces the contact row. A
        // saved contact whose chat the list hides (cleared, deleted for me, never written in) is
        // found by the name I gave them here, and a tap opens that same chat (`openPerson`).
        // Somebody's pending request stays on Message Requests, never a contact row here.
        let withChat = Set(repo.conversations.filter { !$0.isGroup && MessageRequests.stance($0, myUid: me) == .incoming }
            .map { $0.otherUid(me) })
        let named = ContactNames.shared.named.sorted {
            $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
        }
        for p in named where p.uid != me && !seen.contains(p.uid) && !withChat.contains(p.uid)
            && !BlockList.shared.contains(p.uid) {
            let handle = ProfileStore.shared.known(p.uid)?.handle ?? HandleIndex.handle(p.uid) ?? ""
            guard ChatSearch.peerMatch(query: query, names: [p.name, handle]) else { continue }
            m.contacts[p.uid] = p.name
            seen.insert(p.uid)
            localRows.append(SearchPageRow(kind: .contact, key: p.uid))
        }

        // Then the people the server found by name that I already chat with (its `my` list,
        // 2026-12-01): a chat whose title did not match here (the name I see differs from theirs).
        // The chat when this phone has it, as with a group found by its @name above; otherwise
        // the person, and a tap opens that same chat.
        for u in serverMine where u.id != me && !seen.contains(u.id) && !BlockList.shared.contains(u.id) {
            let cid = ChatService.convId(me, u.id)
            guard !seen.contains(cid) else { continue }
            if let c = repo.conversations.first(where: { $0.id == cid }), listable(c) || !c.isCleared(me)
                || MessageRequests.stance(c, myUid: me) == .incoming
                || MessageRequests.rawStance(c, myUid: me) == .incoming {
                // The server counts any 1:1 doc as a shared chat, a pending request and a chat I
                // cleared too. A pending request stays off the page as it does in the chat list,
                // and no person row stands in for it (a tap would open the request past Requests).
                guard listable(c) else { continue }
                m.chats[cid] = c
                mark(c)
                localRows.append(SearchPageRow(kind: .chat, key: cid))
            } else {
                // No chat on this phone, or one I cleared (search review): the chat list hides a
                // cleared chat, but the person must stay findable, the same as for anybody else,
                // or "delete the chat, then search to write again" finds nobody.
                m.people[u.id] = u
                seen.insert(u.id)
                seen.insert(cid)
                localRows.append(SearchPageRow(kind: .person, key: u.id))
            }
        }
        // 3. Global Search: the server's people and its public groups I am not in, in the server's
        // own order when it gave one (it ranks both kinds in one list).
        var globalRows: [SearchPageRow] = []
        for u in serverPeople where !seen.contains(u.id) {
            m.people[u.id] = u
            seen.insert(u.id)
            globalRows.append(SearchPageRow(kind: .person, key: u.id))
        }
        var warmed = 0
        // A group the server has since said is not public (a tap, Recent's recheck) stays out even
        // while the page still holds the older answer that listed it (owner 2026-12-03).
        for g in hits where !g.isMember && !mine.contains(g.cid) && !seen.contains(g.cid)
            && !GroupDirectory.isGone(cid: g.cid) {
            m.groups[g.cid] = g
            seen.insert(g.cid)
            // The first few public hits are fetched ahead, so a tap opens with nothing to wait for
            // (owner 2026-10-21). Next turn: not while the page's model is being built.
            if warmed < 3 {
                warmed += 1
                let cid = g.cid
                DispatchQueue.main.async { GroupDirectory.warm(cid: cid) }
            }
            globalRows.append(SearchPageRow(kind: .publicGroup, key: g.cid))
        }
        let ranking = globalOrder()
        if !ranking.isEmpty {
            var rank: [String: Int] = [:]
            for (i, k) in ranking.enumerated() where rank[k] == nil { rank[k] = i }
            // Stable: a row the ranking does not name keeps its place after the named ones.
            var indexed: [(Int, Int, SearchPageRow)] = []
            for (i, r) in globalRows.enumerated() {
                let k = (r.kind == .person ? "u:" : "g:") + r.key
                indexed.append((rank[k] ?? Int.max, i, r))
            }
            globalRows = indexed.sorted { $0.0 != $1.0 ? $0.0 < $1.0 : $0.1 < $1.1 }.map { $0.2 }
        }
        // ⛔ "MESSAGES FROM" ONLY FOR A PERSON WHOSE CHAT IS ON THIS PAGE (owner 2026-12-02, "kasi"
        // showed three "Messages from kasim" rows and nothing else). The rows came from every 1:1
        // chat this phone holds, requests, cleared and never-written chats too, so old empty chats
        // with three other "kasim" accounts filled the page while the real chat was not offered.
        let pageChats: [Conversation] = (recentRows + localRows).compactMap { r in
            (r.kind == .chat || r.kind == .recentChat) ? m.chats[r.key] : nil
        }
        let personRows = personSuggestionRows(&m, from: pageChats)
        // The filter bar: every kind counted first, then only the picked kind kept.
        var counts: [SearchKindFilter: Int] = [:]
        for r in recentRows + localRows + globalRows {
            if let k = kind(of: r, m) { counts[k, default: 0] += 1 }
        }
        m.counts = counts
        if let f = kindFilter {
            let model = m
            recentRows = recentRows.filter { kind(of: $0, model) == f }
            localRows = localRows.filter { kind(of: $0, model) == f }
            globalRows = globalRows.filter { kind(of: $0, model) == f }
        }
        // ⛔ CHANNELS FILTER (owner 2026-12-02): the channels I follow or run that matched go in
        // the Channels You Joined strip, not as rows; the public channels the server found become
        // Similar Channels, after Discover's that match. A Recent public channel stays in Recent.
        var joinedSection: SearchPageSection? = nil
        var similarSection: SearchPageSection? = nil
        if kindFilter == .channels {
            let chatKinds: Set<SearchPageRow.Kind> = [.chat, .group, .recentChat]
            let joined: [Conversation] = (recentRows + localRows).compactMap { r in
                chatKinds.contains(r.kind) ? m.chats[r.key] : nil
            }
            recentRows.removeAll { chatKinds.contains($0.kind) }
            localRows.removeAll { chatKinds.contains($0.kind) }
            joinedSection = joinedChannelsSection(&m, joined)
            let model = m
            let found: [PublicGroupHit] = globalRows.compactMap { $0.kind == .publicGroup ? model.groups[$0.key] : nil }
            similarSection = similarChannelsSection(&m, hits: found, skip: Set(recentRows.map(\.key)))
            globalRows = []
        }

        // Folded past 3, counted after the duplicates above are gone.
        let globalFolds = globalRows.count > Self.globalCollapsed
        if globalFolds {
            globalRows = Array(globalRows.prefix(showAllPeople ? Self.globalMax : Self.globalCollapsed))
        }

        var out: [SearchPageSection] = []
        // A date the query reads as comes first. The people ("Messages from") lead the Messages
        // section below, after the chats and people the query found, never in their place.
        if let suggestions { out.append(suggestions) }
        if let joinedSection { out.append(joinedSection) }
        if !recentRows.isEmpty {
            out.append(SearchPageSection(title: "Recent", isRecent: true, rows: recentRows))
        }
        if !localRows.isEmpty {
            out.append(SearchPageSection(title: "Chats and Contacts", rows: localRows))
        }
        if !globalRows.isEmpty {
            out.append(SearchPageSection(title: "Global Search",
                                         action: globalFolds ? "global" : nil,
                                         actionTitle: globalFolds ? (showAllPeople ? "Show Less" : "Show More") : nil,
                                         loading: searching,
                                         rows: globalRows))
        }
        if let similarSection { out.append(similarSection) }
        // ⛔ NOT WHILE GLOBAL SEARCH IS STILL OUT (the reference app leaves the whole Messages
        // block out until its remote peers land), so the messages never jump down when people
        // arrive above them. With nothing local yet, the placeholder covers the wait. Held
        // `messagesHeldMax` at most: a server that is slow or out of reach does not hide them.
        let held = searching && messagesHoldOver != query
        if !held, let messages = messageSection(&m, lead: personRows) { out.append(messages) }
        // A pasted post link: the post itself, after Global Search (the reference app resolves
        // a pasted message link to that one message).
        if !held, let p = linkedPost, p.query == query {
            out.append(SearchPageSection(title: "Post",
                                         rows: [SearchPageRow(kind: .postLink, key: p.cid + "/" + p.mid)]))
        }
        // ⛔ A PHONE NUMBER GETS ONE ROW, LAST, UNDER ITS OWN HEADING (the reference app's phone
        // row). Fariin has no phone numbers (accounts are username-based), so nobody can be found
        // by one; what the row offers is the app's own invite, the share sheet Settings and New
        // Chat open.
        // Not for a date: "2025-03-05" reads as eight digits too, and it already has its date row.
        if dateRows.isEmpty, Self.phoneNumber(in: query) != nil, kindFilter == nil || kindFilter == .chats {
            out.append(SearchPageSection(title: "Phone Number",
                                         rows: [SearchPageRow(kind: .invitePhone, key: query)]))
        }
        m.sections = out
        return m
    }

    /// 4. Messages: what this phone's own index finds, newest first. Until the index has been
    /// built once, six placeholder rows under the heading instead (never the whole page).
    /// `lead`: the "Messages from" rows, first under the heading, shown even with no hits (a tap
    /// lists everything that person wrote).
    private func messageSection(_ m: inout PageModel, lead: [SearchPageRow] = []) -> SearchPageSection? {
        // In the 0.2 s before the index answers a NEW query, the hits on hand belong to the old
        // one: only those that also match what is typed now stay (typing on narrows them, a
        // different word shows none), so a message never sits under a query it does not match.
        // The chips count too: the same for a chip just picked or taken away.
        var messageHits = self.messageHits
        if messageHitsQuery != messageKey {
            let terms = ChatSearch.queryTerms(query)
            let date = dateChip, person = personChip
            if terms.isEmpty && date == nil && person == nil {
                messageHits = []
            } else {
                messageHits = messageHits.filter {
                    (terms.isEmpty || ChatSearch.matches(tokens: $0.tokens, terms: terms))
                        && Self.chipsTake($0, date: date, person: person)
                }
            }
        }
        // The filter bar: only messages from chats of the picked kind. With a chip on, the peer
        // rows are gone, so the bar's badges count these messages instead.
        if (kindFilter != nil || hasChips), !messageHits.isEmpty {
            var byId: [String: Conversation] = [:]
            for c in repo.conversations { byId[c.id] = c }
            if hasChips {
                var counts: [SearchKindFilter: Int] = [:]
                for h in messageHits { counts[SearchKindFilter.of(cid: h.cid, in: byId), default: 0] += 1 }
                m.counts = counts
            }
            if let f = kindFilter {
                messageHits = messageHits.filter { SearchKindFilter.of(cid: $0.cid, in: byId) == f }
            }
        }
        if messageHits.isEmpty {
            guard SearchMessageStore.shared.loading else {
                return lead.isEmpty ? nil : SearchPageSection(title: "Messages", rows: lead)
            }
            let rows = (0..<6).map { SearchPageRow(kind: .messageLoading, key: "\($0)") }
            return SearchPageSection(title: "Messages", rows: lead + rows)
        }
        var rows: [SearchPageRow] = lead
        for h in messageHits.prefix(messagePage) {
            let k = h.cid + "/" + h.id
            guard m.messages[k] == nil else { continue }
            m.messages[k] = h
            rows.append(SearchPageRow(kind: .message, key: k))
        }
        // Search fix #42: some chat was searched only back to its newest `perChatLimit` messages.
        // Said once, under the last hit (not mid-list while more are still to page in).
        if messageHits.count <= messagePage, !ChatSearch.queryTerms(query).isEmpty,
           !SearchMessageStore.shared.capped.isEmpty {
            rows.append(SearchPageRow(kind: .messagesCapped, key: ""))
        }
        return SearchPageSection(title: "Messages", rows: rows)
    }

    // MARK: Messages

    /// The Messages section's matches for `query`, from the phone's index, 0.2 s after the last
    /// keystroke. Newest first (time, then id, so equal times keep one order).
    private func findMessages() async {
        let q = query
        let key = messageKey
        let date = dateChip, person = personChip
        let chips = date != nil || person != nil
        let store = SearchMessageStore.shared
        guard !q.isEmpty || chips, !me.isEmpty else {
            messageHits = []
            messageHitsQuery = ""
            return
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        if Task.isCancelled { return }
        // Catch the index up once per query (it re-reads only the chats that changed), AFTER the
        // 0.2 s pause (Search fix #23): a letter typed within it no longer costs a catch-up.
        if memo.messagesStartedFor != key {
            memo.messagesStartedFor = key
            store.start(me: me)
        }
        // No words but a chip: every message the chips let through.
        let terms = ChatSearch.queryTerms(q)
        guard !terms.isEmpty || chips else {
            messageHits = []
            messageHitsQuery = key
            return
        }
        // Only what the chats still show: a chat cleared or gone since the index was built is cut
        // here too, and so is everything up to my own Clear Chat.
        var floor: [String: Double] = [:]
        for c in MessageSearch.searchableConversations(me: me) { floor[c.id] = c.clearedAt[me] ?? 0 }
        let now = ServerClock.now
        let found = store.corpus.filter { msg in
            guard let f = floor[msg.cid], msg.date.timeIntervalSince1970 * 1000 > f else { return false }
            // A disappearing message whose time is up has left the chat (kept across top-ups).
            if let e = msg.expiresAt, e <= now { return false }
            guard Self.chipsTake(msg, date: date, person: person) else { return false }
            return terms.isEmpty || ChatSearch.matches(tokens: msg.tokens, terms: terms)
        }.sorted { a, b in a.date != b.date ? a.date > b.date : a.id > b.id }
        if Task.isCancelled { return }
        if messageHitsQuery != key { messagePage = Self.messagesFirstPage }
        messageHits = found
        messageHitsQuery = key
        // Search fix #22: chats still paging in (the whole list) when this query began are indexed
        // once the list is complete, so their messages show for the query on screen. The index's
        // news re-runs this (its version is in the task id); by then nothing is paging.
        guard repo.loadingWholeList else { return }
        while repo.loadingWholeList {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled { return }
        }
        store.start(me: me)
    }

    // MARK: Suggestions

    /// The date rows that turn into a chip: the dates the query reads as. None for a "#" query or
    /// while a date chip is on.
    private func dateSuggestionRows(_ m: inout PageModel) -> [SearchPageRow] {
        guard !query.isEmpty, !query.hasPrefix("#"), dateChip == nil else { return [] }
        if memo.dateSuggestFor != query {
            memo.dateSuggestFor = query
            memo.dateSuggest = SearchDateSuggest.suggestions(for: query)
        }
        var rows: [SearchPageRow] = []
        for r in memo.dateSuggest where m.dates[r.key] == nil {
            m.dates[r.key] = r
            rows.append(SearchPageRow(kind: .dateSuggest, key: r.key))
        }
        return rows
    }

    /// ⛔ "MESSAGES FROM" ROWS (owner 2026-12-02): one per PERSON (by uid, never by name), only
    /// for people whose 1:1 chat `found` holds (the chats the query found on this page, so never
    /// a request, a cleared chat or one nobody ever wrote in), the most recent chat first,
    /// `personSuggestMax` at most. The name is the chat row's name; two people with one name get
    /// their @name too. The photo is the chat row's, or their profile's when the chat's own copy
    /// is empty, through the Profile Picture audience. None while a person chip is on, for a "#"
    /// query, or under the Channels or Groups filter.
    private func personSuggestionRows(_ m: inout PageModel, from found: [Conversation]) -> [SearchPageRow] {
        guard personChip == nil, !query.isEmpty, !query.hasPrefix("#") else { return [] }
        // "@", an emoji or punctuation alone has no words to be a name: no "Messages from" rows.
        guard ChatSearch.normalize(query).contains(where: { !$0.isWhitespace }) else { return [] }
        if let f = kindFilter, f != .chats { return [] }
        let newestFirst = found.filter { !$0.isGroup && $0.id.contains("_") }
            .sorted { $0.updatedAtMillis > $1.updatedAtMillis }
        var picked: [Conversation] = []
        var uids = Set<String>()
        for c in newestFirst {
            let uid = c.otherUid(me)
            guard !uid.isEmpty, uid != me, !uids.contains(uid), !c.isDeletedAccount(uid),
                  !BlockList.shared.contains(uid) else { continue }
            uids.insert(uid)
            picked.append(c)
            if picked.count >= Self.personSuggestMax { break }
        }
        var rows: [SearchPageRow] = []
        for c in picked {
            let uid = c.otherUid(me)
            let name = c.displayName(me)
            let sameName = picked.contains { other in
                other.id != c.id && other.displayName(me).lowercased() == name.lowercased()
            }
            let handle = sameName ? (ProfileStore.shared.known(uid)?.handle ?? HandleIndex.handle(uid) ?? "") : ""
            let mirror: String? = c.displayPhoto(me).flatMap { $0.isEmpty ? nil : $0 }
            let photo: String? = mirror ?? ProfilePhotoIndex.header(uid: uid, fallbackPhoto: nil, fallbackPoster: nil,
                                                                     iAmContact: PrivacyPrefs.mayViewPhotoOf(uid)).photoUrl
            m.suggestPeople[uid] = SearchPersonPick(uid: uid, name: name, photo: photo, handle: handle)
            rows.append(SearchPageRow(kind: .personSuggest, key: uid))
        }
        return rows
    }

    /// "Messages from" rows offered at most for one query (owner 2026-12-02).
    static let personSuggestMax = 2

    /// A suggestion row tapped: it becomes a chip. A date's words leave the field (the rest of
    /// the query stays); a person's name leaves it whole, since the whole query was their name.
    private func pick(_ row: SearchPageRow, _ m: PageModel) {
        UISelectionFeedbackGenerator().selectionChanged()
        switch row.kind {
        case .dateSuggest:
            guard let r = m.dates[row.key] else { return }
            withAnimation(Self.chipSpring) { dateChip = r }
            memo.keepChipsOnEmpty = r.rest.trimmingCharacters(in: .whitespaces).isEmpty
            onSuggest(r.rest)
        case .personSuggest:
            guard let p = m.suggestPeople[row.key] else { return }
            withAnimation(Self.chipSpring) { personChip = p }
            memo.keepChipsOnEmpty = true
            onSuggest("")
        default:
            break
        }
    }

    /// 80 more messages each time the list is near its end.
    private func loadMoreMessages() {
        guard messagePage < messageHits.count else { return }
        messagePage += Self.messagesNextPage
    }

    /// Which filter-bar kind a peer row belongs to. Nil: a row that is not a peer result
    /// (messages are filtered in `messageSection`).
    private func kind(of r: SearchPageRow, _ m: PageModel) -> SearchKindFilter? {
        switch r.kind {
        case .chat, .group, .recentChat:
            guard let c = m.chats[r.key] else { return nil }
            return SearchKindFilter.of(c)
        case .person, .recentPerson, .contact:
            return .chats
        case .publicGroup:
            guard let g = m.groups[r.key] else { return nil }
            return g.isChannel ? .channels : .groups
        case .joinedChannels, .suggestChannel:
            return .channels
        case .findChannels, .message, .messageLoading, .invitePhone, .dateSuggest, .personSuggest, .postLink:
            return nil
        case .messagesCapped:
            return nil
        }
    }

    /// A heading's control.
    private func headerAction(_ id: String) {
        switch id {
        case "clear":
            recents.clear()
        case "global":
            animateSeq &+= 1
            showAllPeople.toggle()
        case "joined":
            animateSeq &+= 1
            showAllJoined.toggle()
        default:
            break
        }
    }

    // MARK: Rows

    /// ⚠️ BUILT AT `cellForRowAt`, NOT UP FRONT. The table calls this for the rows it is about to
    /// show, so a hundred remembered names cost a handful of SwiftUI views.
    ///
    /// ⛔ ONE ROW SIZE FOR EVERY ROW (owner 2026-12-02, `SearchRowMetrics`): a peer is the face,
    /// the name and one grey line; a message adds the date and two lines of the message, at the
    /// same face size, insets and fonts.
    @ViewBuilder private func content(_ row: SearchPageRow, _ m: PageModel) -> some View {
        switch row.kind {
        case .recentChat, .chat, .group:
            // Recent is who, not what was said (owner 2026-10-26): a person's last seen, a group's
            // member count. A chat found by name shows its name and, for a group, its size.
            // A chat found by name is the name only (the reference app's local rows); the
            // count stays on Recent. Both carry my unread count, grey when muted.
            if let c = m.chats[row.key] {
                let unread = c.unread(me)
                let muted = c.isMuted(me, now: Date().timeIntervalSince1970 * 1000)
                if c.isGroup {
                    SearchPeerRow(name: c.displayName(me), photo: c.displayPhoto(me),
                                  line: row.kind == .recentChat ? c.memberCountLabel : nil,
                                  groupBadge: c.showsGroupBadge,
                                  groupLabel: c.groupMod.label, squircle: c.isChannel,
                                  unread: unread, muted: muted,
                                  groupKind: c.groupVerifiedType, official: OfficialChannel.isOfficial(c.id))
                } else {
                    SearchPeerRow(name: c.displayName(me), photo: c.displayPhoto(me), uid: c.otherUid(me),
                                  lastSeen: row.kind == .recentChat, unread: unread, muted: muted,
                                  personName: true, official: OfficialChannel.isOfficial(c.id))
                }
            }
        case .person:
            if let u = m.people[row.key] { personRow(u) }
        case .publicGroup:
            if let g = m.groups[row.key] {
                SearchPeerRow(name: g.title, photo: g.photoUrl, line: Self.groupCount(g), handle: g.handle,
                              groupBadge: g.verified, groupLabel: g.label, squircle: g.isChannel)
            }
        case .recentPerson:
            if let e = m.recents[row.key] {
                RecentPersonRow(uid: e.key, title: e.title, handle: e.handle)
            }
        case .contact:
            if let name = m.contacts[row.key] {
                RecentPersonRow(uid: row.key, title: name, handle: "")
            }
        case .postLink:
            if let p = linkedPost {
                SearchPeerRow(name: p.title, photo: p.photo, line: "Open post", squircle: true)
            }
        case .joinedChannels:
            JoinedChannelsRow(channels: m.joined, me: me, onOpen: openPeer,
                              chatMenu: chatMenu, chatPeek: chatPeek)
        case .suggestChannel:
            if let d = m.suggestedChannels[row.key] {
                SuggestedChannelRow(channel: d)
            }
        case .invitePhone:
            HStack(spacing: SearchRowMetrics.gap) {
                Image(systemName: "person.badge.plus")
                    .font(SearchRowMetrics.iconFont)
                    .foregroundStyle(Color.onFariinAction)
                    .frame(width: SearchRowMetrics.avatar, height: SearchRowMetrics.avatar)
                    .background(Circle().fill(Color.fariinAction))
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.key).font(SearchRowMetrics.titleFont).foregroundStyle(.primary).lineLimit(1)
                    Text("Invite to Fariin").font(SearchRowMetrics.lineFont).foregroundStyle(Color.fariinAction).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.leading, SearchRowMetrics.leading)
            .padding(.trailing, SearchRowMetrics.trailing)
            .padding(.vertical, SearchRowMetrics.verticalPad)
            .frame(minHeight: SearchRowMetrics.minHeight)
            .contentShape(Rectangle())
        case .dateSuggest:
            if let r = m.dates[row.key] {
                suggestionRow(title: r.rowTitle) {
                    Image(systemName: "calendar")
                        .font(SearchRowMetrics.iconFont)
                        .foregroundStyle(Color.fariinAction)
                        .frame(width: SearchPeerRow.avatar, height: SearchPeerRow.avatar)
                        .background(Circle().fill(Color.fariinAction.opacity(0.14)))
                }
            }
        case .personSuggest:
            if let p = m.suggestPeople[row.key] {
                suggestionRow(title: "Messages from \(p.label)") {
                    AvatarView(name: p.name, photoUrl: p.photo, size: SearchPeerRow.avatar)
                }
            }
        case .message:
            if let h = m.messages[row.key] {
                // The chat's mark after its name: a person's tick, a group's badge.
                let c = repo.conversations.first(where: { $0.id == h.cid })
                SearchMessageRow(hit: h, query: query,
                                 uid: c?.isGroup == false ? c?.otherUid(me) : nil,
                                 groupBadge: c?.showsGroupBadge ?? false,
                                 groupLabel: c?.groupMod.label ?? "",
                                 squircle: c?.isChannel ?? false,
                                 groupKind: c?.groupVerifiedType,
                                 official: OfficialChannel.isOfficial(h.cid),
                                 face: c.map { (name: $0.displayName(me), photo: $0.displayPhoto(me)) })
            }
        case .messagesCapped:
            Text("Only recent messages in each chat are searched.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, SearchRowMetrics.leading)
                .padding(.vertical, 12)
                .accessibilityAddTraits(.isStaticText)
        case .messageLoading:
            // The Messages placeholder: its own row shape, with one shine running down all six.
            SearchShimmer(kind: .message, slice: (index: Int(row.key) ?? 0, count: 6))
                .frame(height: SearchShimmer.rowHeight)
                .allowsHitTesting(false)
        case .findChannels:
            HStack(spacing: SearchRowMetrics.gap) {
                Image(systemName: "megaphone.fill").font(SearchRowMetrics.iconFont)
                    .foregroundStyle(Color.onFariinAction)
                    .frame(width: SearchRowMetrics.avatar, height: SearchRowMetrics.avatar)
                    .background(SquircleShape().fill(Color.fariinAction))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Find Channels").font(SearchRowMetrics.titleFont).foregroundStyle(.primary)
                    Text("Public channels to follow").font(SearchRowMetrics.lineFont).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .padding(.leading, SearchRowMetrics.leading)
            .padding(.trailing, SearchRowMetrics.trailing)
            .padding(.vertical, SearchRowMetrics.verticalPad)
            .frame(minHeight: SearchRowMetrics.minHeight)
            .contentShape(Rectangle())
        }
    }

    /// A date or person suggestion: the icon or face where a peer's photo goes, one line of words,
    /// and the filter mark at the end so it reads as "narrow the results", not "open this".
    private func suggestionRow<Icon: View>(title: String, @ViewBuilder icon: () -> Icon) -> some View {
        HStack(spacing: SearchRowMetrics.gap) {
            icon()
            Text(title)
                .font(SearchRowMetrics.titleFont)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            Image(systemName: "line.3.horizontal.decrease")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.leading, SearchRowMetrics.leading)
        .padding(.trailing, SearchRowMetrics.trailing)
        .padding(.vertical, SearchRowMetrics.verticalPad)
        .frame(minHeight: SearchRowMetrics.minHeight)
        .contentShape(Rectangle())
    }

    /// The query read as a phone number ("+252 61 234 5678", "(555) 123-4567"): 7 to 15 digits,
    /// an optional + first, and only spaces, dashes, dots and brackets between. Nil otherwise.
    static func phoneNumber(in q: String) -> String? {
        var digits = 0
        for (i, ch) in q.enumerated() {
            if ch.isASCII, ch.isNumber { digits += 1; continue }
            if ch == "+", i == 0 { continue }
            if " -.()".contains(ch) { continue }
            return nil
        }
        // 7 at least: the shortest local numbers; fewer is a code, a year or a count.
        return (7...15).contains(digits) ? q : nil
    }

    /// "12 members" / "40 followers" for a public group's row; nil when nobody knows the count
    /// (a Recent row rebuilt from what was saved, owner 2026-10-23: no "0 members").
    private static func groupCount(_ g: PublicGroupHit) -> String? {
        let n = g.memberCount > 0 ? g.memberCount : (GroupDirectory.cachedPreview(name: nil, cid: g.cid)?.memberCount ?? 0)
        guard n > 0 else { return nil }
        return g.isChannel ? GroupDirectory.followersLine(n) : GroupDirectory.membersLine(n)
    }

    // MARK: Taps

    /// ⛔ TAPPING A RESULT DOES TWO THINGS, AND THE ORDER MATTERS.
    ///
    /// It records the row in Recent and it opens it. The open is pushed FIRST and the search is
    /// dismissed after, which is the same order `NewChatView`'s sheet already uses for the same
    /// reason: "push behind the sheet, then dismiss — no flash back to the list".
    ///
    /// ⚠️ WE DISMISS SEARCH; THE REFERENCE ONLY RESIGNS THE KEYBOARD (`conversationSearchDidSelectRow`
    /// keeps the results up and re-focuses on the way back). Ours cannot: this page exists for
    /// exactly as long as `\.isSearching`, and pushing a chat while a SwiftUI search is active is
    /// the kind of half-state that has cost this app builds before. Say it plainly rather than
    /// pretend it is their behaviour.
    private func select(_ row: SearchPageRow, _ m: PageModel) {
        switch row.kind {
        case .findChannels:
            showFindChannels = true
        case .messageLoading, .messagesCapped:
            return
        case .message:
            guard let h = m.messages[row.key],
                  let c = repo.conversations.first(where: { $0.id == h.cid }) else { return }
            onOpenMessage(c, h.id)
            dismissSearch()
        case .chat, .group, .recentChat:
            guard let c = m.chats[row.key] else { return }
            recents.record(chat: c, me: me)
            onOpenChat(c)
            dismissSearch()
        case .person:
            guard let u = m.people[row.key] else { return }
            recents.record(person: u, me: me)
            onOpenPerson(u)
            dismissSearch()
        case .publicGroup:
            // The join page (or the chat, when I joined meanwhile), presented by the Chats tab.
            guard let g = m.groups[row.key] else { return }
            recents.record(group: g)
            // A group I am in opens the way a chat row does (owner 2026-10-23: a Recent group
            // dropped him on a blank list with no tab bar). The router door pushed the chat a turn
            // later, while the search was closing, and the stack came out half pushed.
            // A channel I follow too (2026-10-28): followers are not in `users`.
            if let c = repo.conversations.first(where: { $0.id == g.cid }), c.users.contains(me) || c.isFollower(me) {
                onOpenChat(c)
                dismissSearch()
                return
            }
            // ⛔ AND A GROUP I AM NOT IN OPENS THE SAME WAY, ON THIS TAP (owner 2026-10-23, 4th
            // report: list on screen, top buttons blank, no tab bar). `GroupDirectory.open` goes
            // through the router, which appends a main-queue turn later while the search is closing;
            // the stack took the page (its tab bar and toolbar preferences won) but kept showing the
            // list. Appended here before the search closes, it is the same navigation as a chat row.
            onOpenPublicGroup(PublicGroupTarget(cid: g.cid, name: g.handle))
            dismissSearch()
        case .recentPerson:
            guard let e = m.recents[row.key] else { return }
            openPerson(uid: e.key)
        case .contact:
            guard m.contacts[row.key] != nil else { return }
            openPerson(uid: row.key)
        case .invitePhone:
            // The search stays open under the share sheet, as it does under Find Channels.
            InviteShare.present()
        case .dateSuggest, .personSuggest:
            // Becomes a chip; the search stays up.
            pick(row, m)
        case .postLink:
            guard let p = linkedPost else { return }
            openPost(p)
        case .joinedChannels:
            // The strip's own cells open their channel; the row around them opens nothing.
            return
        case .suggestChannel:
            guard let d = m.suggestedChannels[row.key] else { return }
            openSuggested(d)
        }
    }

    /// A pasted post link's row: my channel opens at the post, as a found message does; any other
    /// channel opens its page, which lands on the post from `pendingMessageId` too.
    private func openPost(_ p: LinkedPost) {
        let mine = repo.conversations.first { $0.id == p.cid && ($0.users.contains(me) || $0.isFollower(me)) }
            ?? ChannelFollows.shared.conversations.first { $0.id == p.cid }
        if let mine {
            if p.mid.isEmpty { onOpenChat(mine) } else { onOpenMessage(mine, p.mid) }
        } else {
            if !p.mid.isEmpty {
                AppRouter.shared.pendingMessageId = p.mid
                let mid = p.mid
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    if AppRouter.shared.pendingMessageId == mid { AppRouter.shared.pendingMessageId = nil }
                }
            }
            onOpenPublicGroup(PublicGroupTarget(cid: p.cid, name: nil))
        }
        dismissSearch()
    }

    /// The query as a channel post link (fariin.com/<name>/<post> or /c/<cid>/<post>): its channel
    /// and the post's id, read the way a tapped link reads them. Nil for anything else.
    private func resolvePostLink() async {
        let q = query
        guard q.range(of: "fariin.com/", options: .caseInsensitive) != nil,
              let t = ChannelPostLink.first(in: q) else {
            if linkedPost != nil { linkedPost = nil }
            return
        }
        guard let cid = await ChannelPostLink.cid(for: t), !Task.isCancelled else { return }
        let mid = await ChannelPostLink.mid(for: t, cid: cid) ?? ""
        guard !Task.isCancelled, q == query else { return }
        let conv = repo.conversations.first { $0.id == cid }
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }
        let title = conv?.displayName(me) ?? t.name.map { "@" + $0 } ?? "Channel"
        linkedPost = LinkedPost(query: q, cid: cid, mid: mid, title: title, photo: conv?.displayPhoto(me))
    }

    /// A person who may have no chat with me yet (a Recent person, a named contact): the chat
    /// when there is one, else their profile from memory, the phone, then the server.
    private func openPerson(uid: String) {
        // ⚠️ ONE DOCUMENT, BY UID. Recent stores who you opened, not a copy of their profile —
        // a stored photo url would keep showing a picture they have since hidden. This is the
        // same `get` on `users/{uid}` the app makes everywhere; it is NOT a directory query,
        // and it must never become one (see `ChatService.searchUsers`).
        // ⛔ OPENS AT ONCE (owner 2026-10-19: "Recent takes time to open"). It waited for the
        // server's copy of the profile before doing anything. A chat we already have opens
        // straight away; otherwise the phone's own copy of the profile, and only then the server.
        let existing = ChatService.convId(me, uid)
        if let c = repo.conversations.first(where: { $0.id == existing }) {
            // Recorded as the chat, so it moves to the top of Recent (and replaces the person row).
            recents.record(chat: c, me: me)
            onOpenChat(c)
            dismissSearch()
            return
        }
        // This run's copy of the profile opens on the tap itself (loading audit 2026-11-17).
        if let u = ProfileStore.shared.known(uid) {
            recents.record(person: u, me: me)
            onOpenPerson(u)
            dismissSearch()
            return
        }
        guard RecentOpening.shared.uid != uid else { return }
        // ⚠️ MARKED BEFORE THE FIRST AWAIT, CHECKED AFTER EVERY ONE. A second tap while the phone's
        // copy was being read started a second Task and pushed twice; a slow fetch that came back
        // after Cancel pushed the chat over whatever was open by then. The page's `onDisappear`
        // moves the token on, so an answer for a closed search (or another account) opens nothing.
        let opening = RecentOpening.shared
        opening.token &+= 1
        let token = opening.token
        opening.uid = uid
        let account = me
        Task { @MainActor in
            // Still this tap, this search and this account.
            // A closure, not a nested func: a nested func is not main-actor isolated even inside
            // a `Task { @MainActor in }`, and it reads main-actor state (CI 2026-12-02).
            let current: @MainActor () -> Bool = {
                opening.token == token && opening.uid == uid && AuthService.shared.uid == account
            }
            defer { if opening.token == token, opening.uid == uid { opening.uid = nil } }
            if let u = await ProfileStore.shared.cachedPeer(uid) {
                guard current() else { return }
                recents.record(person: u, me: me)
                onOpenPerson(u)
                dismissSearch()
                return
            }
            guard current() else { return }
            // Only the server is left: the row's spinner (on since the tap) says it is working.
            let fetched = await ProfileStore.shared.fetch(uid)
            guard current() else { return }
            if let u = fetched {
                recents.record(person: u, me: me)
                onOpenPerson(u)
                dismissSearch()
                return
            }
            // The profile fetch failed. Tapping did nothing before this — fall back to the
            // chat itself if one already exists between us, and only say so when it does not.
            let cid = ChatService.convId(me, uid)
            if let c = repo.conversations.first(where: { $0.id == cid }) {
                recents.record(chat: c, me: me)
                onOpenChat(c)
                dismissSearch()
            } else {
                recentPersonOpenFailed = true
            }
        }
    }

    // MARK: Empty states

    @ViewBuilder private var emptyState: some View {
        if (!query.isEmpty || hasChips) && !me.isEmpty && messageHitsQuery != messageKey {
            // The phone's messages for this text are not looked up yet (0.2 s plus the index
            // scan): "No Results" or "Did you mean" here would flash and then make way for the
            // Messages section. Nothing until `findMessages` has answered this query.
            EmptyView()
        } else if hasChips {
            // A chip on and nothing it lets through (or the index still building: its placeholder
            // rows are a section, so this only shows once it is done).
            VStack(spacing: 10) {
                Image(systemName: "text.bubble")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
                Text("No Messages")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(query.isEmpty ? "Nothing here matches the filters above."
                                   : "Nothing here matches \u{201C}\(query)\u{201D} with the filters above.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if query.isEmpty {
            // Nothing searched yet on this account. Theirs shows a spinner here; a spinner that
            // never resolves is what his screenshot is complaining about in another form.
            // ⛔ THE MESSAGE REQUESTS EMPTY PAGE'S TYPE — owner 2026-10-16: title 17 semibold, line 15
            // secondary (MessageRequestsView `emptyLine`). The magnifier stays.
            VStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 40))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
                Text("Search")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                Text("Find your chats and groups, or a person by their username.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if remoteFailed && !searching {
            // The server could not be asked (offline, a timeout, the per-minute limit): not "No
            // Results", which would be a guess. The Chats tab asks again on its own when the
            // phone is back online; Retry asks now.
            VStack(spacing: 8) {
                Text(ConnectionStatus.shared.routeUp ? "Couldn't Search" : "No Connection")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(ConnectionStatus.shared.routeUp
                     ? "Couldn't search Fariin for \u{201C}\(query)\u{201D} right now."
                     : "Search runs again when you're back online.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button(action: onRetrySearch) {
                    Text("Retry")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.fariinAction)
                        .padding(.horizontal, 18).frame(height: 40)
                        .overlay(Capsule().strokeBorder(Color.fariinAction.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !searching && !repo.loadingWholeList {
            // Only once the server has answered this query and every chat is in: until then the
            // placeholder (server) or the small spinner (older chats) says so.
            NoSearchResults(query: query, suggestion: SearchSuggest.closest(to: query, in: knownNames),
                            onSuggest: onSuggest, onFindChannels: { showFindChannels = true })
        }
    }
}

// MARK: - The phone's message index, shared

/// ⛔ MESSAGES IN THE CHAT LIST'S SEARCH (2026-12-01, the reference app's fourth section). The
/// index is the one the message search screen builds (`MessageSearch.loadCorpus`: the newest 250
/// messages of each chat, decrypted text only), kept in `MessageSearch.kept` for this run so the
/// decrypted text has ONE home, the one `SessionWipe` already clears.
///
/// Built the first time something is typed, not when the field is tapped (a full build reads every
/// chat). After that, each new query re-reads only the chats whose newest message, clear point,
/// block, name or photo moved since.
@MainActor @Observable final class SearchMessageStore {
    static let shared = SearchMessageStore()

    /// The first full build is running: the Messages section shows placeholder rows meanwhile.
    private(set) var loading = false
    /// Moves every time the index changes, so a page asking again sees the news.
    private(set) var version = 0

    @ObservationIgnored private var stamps: [String: String] = [:]
    @ObservationIgnored private var owner = ""
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Asked to catch up while a build was running: run once more when it ends (Search fix #22).
    @ObservationIgnored private var pending = false

    private init() {}

    /// Chats searched only back to their newest `MessageSearch.perChatLimit` messages.
    var capped: Set<String> {
        _ = version
        let uid = AuthService.shared.uid ?? ""
        guard !uid.isEmpty, let kept = MessageSearch.kept, kept.uid == uid else { return [] }
        return kept.capped
    }

    /// The index for whoever is signed in now; empty when it belongs to nobody or someone else.
    var corpus: [SearchableMessage] {
        _ = version
        let uid = AuthService.shared.uid ?? ""
        guard !uid.isEmpty, let kept = MessageSearch.kept, kept.uid == uid else { return [] }
        return kept.corpus
    }

    /// Chats indexed from the phone's own copy on the first build: the server may hold newer
    /// messages, so the next catch-up reads only those for them.
    @ObservationIgnored private var fromCache: Set<String> = []

    /// A server read for one chat gives up after this long; that chat counts as failed and is
    /// tried again on the next query, and the rest of the index does not wait for it.
    private static let chatTimeout: Double = 10

    /// When each chat was last read WHOLE from the server. Search review (regression): a top-up
    /// reads only messages newer than the index's newest, so a delete for everyone (a `deleted`
    /// tombstone) or an edit of an OLDER message made on another phone was never seen, and the
    /// gone text stayed findable until relaunch. A changed chat is read whole again once this is
    /// older than `fullEvery`: at most one 250-message read per busy chat per 10 minutes, not
    /// one per letter as before fix #23.
    @ObservationIgnored private var fullAt: [String: Date] = [:]
    private static let fullEvery: TimeInterval = 600

    /// Build the index, or catch it up with the chats that changed. Free when nothing did.
    ///
    /// ⛔ SEARCH FIX #23 (2026-12-02): this used to read the newest 250 messages of every changed
    /// chat from the server on every query, so a busy group cost 250 reads per letter and a cold
    /// first build was one full server read per chat. Now:
    /// - the first build reads the phone's own copy first and the server only for chats with
    ///   nothing cached, shows hits as chats finish, then tops the cached chats up from the server
    ///   with only what is newer;
    /// - a changed chat whose clear point, block, name and photo did not move reads only messages
    ///   newer than the newest it already has (nothing newer means an edit or a delete: read whole);
    /// - a chat with a delete or edit made on this phone (`MessageSearch.invalidateChat`) is read whole;
    /// - every server read has a time limit.
    func start(me: String) {
        guard !me.isEmpty else { return }
        // A build is running: chats that arrived since (paging) are read when it ends.
        guard task == nil else { pending = true; return }
        let live = Self.liveStamps(me: me)
        let warm = owner == me && MessageSearch.kept?.uid == me
        let dirty = MessageSearch.takeDirtyChats()
        var only: Set<String>? = nil
        var gone = Set<String>()
        var newer: [String: MessageSearch.TopUp] = [:]
        if warm, let kept = MessageSearch.kept {
            let changed = Set(live.filter { stamps[$0.key] != $0.value }.keys)
            gone = Set(stamps.keys).subtracting(live.keys)
            let topUp = fromCache.intersection(live.keys)
            let redo = dirty.intersection(live.keys)
            let read = changed.union(topUp).union(redo)
            guard !read.isEmpty || !gone.isEmpty else { return }
            // The newest and oldest message the index holds, and how many, for each chat to read.
            var newest: [String: Date] = [:], oldest: [String: Date] = [:], count: [String: Int] = [:]
            for m in kept.corpus where read.contains(m.cid) {
                if m.date > newest[m.cid] ?? .distantPast { newest[m.cid] = m.date }
                if m.date < oldest[m.cid] ?? .distantFuture { oldest[m.cid] = m.date }
                count[m.cid, default: 0] += 1
            }
            for cid in read where !redo.contains(cid) {
                guard let since = newest[cid] else { continue }
                if !changed.contains(cid) {
                    // Read from the phone's copy: the server's newer ones, and the older ones the
                    // copy did not hold.
                    let room = kept.capped.contains(cid) ? 0 : max(0, MessageSearch.perChatLimit - (count[cid] ?? 0))
                    newer[cid] = MessageSearch.TopUp(since: since, orFull: false, before: oldest[cid], room: room)
                } else if Self.sameFrame(stamps[cid], live[cid]), !fromCache.contains(cid),
                          let full = fullAt[cid], Date().timeIntervalSince(full) < Self.fullEvery {
                    // New messages; none newer means something else moved.
                    newer[cid] = MessageSearch.TopUp(since: since, orFull: true)
                }
            }
            only = read
        } else {
            stamps = [:]
            fromCache = []
            loading = true
        }
        owner = me
        let reload = only
        let dropped = gone
        let reads = newer
        let feed: (@MainActor (SearchCorpus) -> Void)?
        if reload == nil {
            feed = { [weak self] part in self?.publish(me: me, part) }
        } else {
            feed = nil
        }
        task = Task {
            var loaded = SearchCorpus()
            if reload.map({ !$0.isEmpty }) ?? true {
                loaded = await MessageSearch.loadCorpus(me: me, only: reload, newer: reads,
                                                        cacheFirst: reload == nil, timeout: Self.chatTimeout,
                                                        progress: feed)
            }
            self.finish(me: me, live: live, only: reload, gone: dropped, dirty: dirty, loaded: loaded)
        }
    }

    /// The first build's hits so far, while the slowest chats are still answering.
    private func publish(me: String, _ part: SearchCorpus) {
        guard task != nil, loading, AuthService.shared.uid == me, owner == me else { return }
        MessageSearch.kept = (me, part.messages, part.capped)
        version &+= 1
    }

    private func finish(me: String, live: [String: String], only: Set<String>?, gone: Set<String>,
                        dirty: Set<String>, loaded: SearchCorpus) {
        task = nil
        loading = false
        let again = pending
        pending = false
        // Signed out or switched meanwhile: nothing of this load is kept.
        guard AuthService.shared.uid == me, owner == me else { version &+= 1; return }
        var topUpNext = again
        if let only {
            let read = only.subtracting(loaded.failed)
            let replaced = read.subtracting(loaded.topUp)
            let readAt = Date()
            for cid in replaced { fullAt[cid] = readAt }
            let drop = replaced.union(gone)
            if let kept = MessageSearch.kept, kept.uid == me {
                var corpus = kept.corpus.filter { !drop.contains($0.cid) }
                var capped = kept.capped.subtracting(drop).union(loaded.capped)
                if loaded.topUp.isEmpty {
                    corpus += loaded.messages
                } else {
                    // A top-up adds to what the chat already has: no doubles, and still only the
                    // newest `perChatLimit` per chat.
                    let have = Set(corpus.lazy.filter { loaded.topUp.contains($0.cid) }.map { $0.cid + "/" + $0.id })
                    corpus += loaded.messages.filter { !have.contains($0.cid + "/" + $0.id) }
                    var counts: [String: Int] = [:]
                    for m in corpus where loaded.topUp.contains(m.cid) { counts[m.cid, default: 0] += 1 }
                    let over = Set(counts.filter { $0.value > MessageSearch.perChatLimit }.keys)
                    if !over.isEmpty {
                        var keep: [String: Set<String>] = [:]
                        for cid in over {
                            let newest = corpus.filter { $0.cid == cid }.sorted { $0.date > $1.date }
                                .prefix(MessageSearch.perChatLimit)
                            keep[cid] = Set(newest.map { $0.id })
                        }
                        corpus = corpus.filter { m in keep[m.cid].map { $0.contains(m.id) } ?? true }
                        capped.formUnion(over)
                    }
                }
                MessageSearch.kept = (me, corpus, capped)
            }
            for cid in gone { stamps[cid] = nil; fromCache.remove(cid) }
            // A chat with messages that did not open yet stays "changed": read again next query.
            for cid in read {
                stamps[cid] = loaded.retry.contains(cid) ? nil : live[cid]
                fromCache.remove(cid)
            }
            // A chat with a delete or edit made here whose read failed: read whole next time.
            for cid in dirty.intersection(loaded.failed) { stamps[cid] = nil }
        } else {
            MessageSearch.kept = (me, loaded.messages, loaded.capped)
            var s = live
            // A chat whose read failed counts as changed, so the next query tries it again.
            for cid in loaded.failed.union(loaded.retry) { s[cid] = nil }
            stamps = s
            // Read whole from the server: every chat but the failed ones and the phone-copy ones.
            let readAt = Date()
            fullAt = [:]
            for cid in live.keys where !loaded.failed.contains(cid) && !loaded.fromCache.contains(cid) {
                fullAt[cid] = readAt
            }
            // Read from the phone's copy: top them up from the server now, newer messages only.
            fromCache = loaded.fromCache.subtracting(loaded.failed)
            topUpNext = !fromCache.isEmpty
        }
        version &+= 1
        if topUpNext { start(me: me) }
    }

    /// Two stamps that differ only in the newest message (time, cipher): same clear point, block,
    /// name and photo, so what the index holds for the chat is still right and only newer
    /// messages need reading.
    private static func sameFrame(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return false }
        func frame(_ s: String) -> Substring? {
            s.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).dropFirst(2).first
        }
        return frame(a) != nil && frame(a) == frame(b)
    }

    /// One comparable value per searchable chat, the message search screen's rule: it moves when
    /// the newest message arrives, is edited or deleted, when I clear or block the chat, and when
    /// its name or photo changes. Typing and unread counts do not move it.
    private static func liveStamps(me: String) -> [String: String] {
        var out: [String: String] = [:]
        for c in MessageSearch.searchableConversations(me: me) {
            out[c.id] = "\(c.updatedAtMillis)|\(c.lastMessageCipher.hashValue)|\(c.clearedAt[me] ?? 0)|"
                + "\(c.isBlockedByMe(me))|\(c.displayName(me))|\(c.displayPhoto(me) ?? "")"
        }
        return out
    }
}

/// One found message: the chat's face and name, the date, and two lines of the message with the
/// matched words in the primary colour. A match far into a long message is brought into view: past
/// the 24th character the text starts about 12 characters before it, after an ellipsis.
struct SearchMessageRow: View {
    let hit: SearchableMessage
    let query: String
    /// A 1:1 chat's other person, for their verified mark after the name; nil for a group.
    var uid: String? = nil
    var groupBadge: Bool = false
    var groupLabel: String = ""
    /// A channel's photo is the channel shape, as on every other row of the page.
    var squircle: Bool = false
    /// The group's badge type: gold for a company, as in the chat list.
    var groupKind: Verification.Kind? = nil
    /// The official Fariin channel: its own tick, from the fixed id.
    var official: Bool = false
    /// The chat's name and photo as they are NOW (a group's title, not a member's). The index's
    /// copy is the fallback, for a chat no longer in the list.
    var face: (name: String, photo: String?)? = nil

    private var chatName: String { face?.name ?? hit.chatName }
    private var chatPhoto: String? { face.map { $0.photo } ?? hit.photoUrl }

    /// The reference app's message row, and the size every search row takes (`SearchRowMetrics`):
    /// a 60 pt face at 16, the text from 86, the chat's name 16 semibold with its mark, the date 14.
    var body: some View {
        HStack(alignment: .top, spacing: SearchRowMetrics.gap) {
            AvatarView(name: chatName, photoUrl: chatPhoto, size: SearchRowMetrics.avatar)
                .avatarSquircle(squircle)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(chatName).font(SearchRowMetrics.titleFont)
                        .foregroundStyle(.primary).lineLimit(1)
                    if official {
                        VerifiedTick(size: 14)
                    } else if let uid, !uid.isEmpty {
                        VerifiedMark(uid: uid, size: 14)
                    } else {
                        GroupVerifiedMark(on: groupBadge, size: 14, kind: groupKind, label: groupLabel)
                    }
                    Spacer(minLength: 8)
                    Text(Self.dateText(hit.date)).font(.system(size: 14))
                        .foregroundStyle(.secondary).lineLimit(1).fixedSize()
                }
                Text(Self.preview(hit.text, query: query))
                    .font(SearchRowMetrics.lineFont)
                    .lineLimit(2)
            }
        }
        .padding(.leading, SearchRowMetrics.leading)
        .padding(.trailing, SearchRowMetrics.trailing)
        .padding(.vertical, SearchRowMetrics.verticalPad)
        .frame(minHeight: SearchRowMetrics.minHeight)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    /// The time today, the weekday within the last six days, then "5 Mar" this year and
    /// "5 Mar 2024" before it (the reference app's search dates).
    static func dateText(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day,
           days < 7 {
            return d.formatted(.dateTime.weekday(.abbreviated))
        }
        if cal.component(.year, from: d) == cal.component(.year, from: Date()) {
            return d.formatted(.dateTime.day().month(.abbreviated))
        }
        return d.formatted(.dateTime.day().month(.abbreviated).year())
    }

    /// The found words coloured, the rest grey. ⛔ THE REFERENCE APP'S TWO RULES (2026-12-01):
    /// a whole word is coloured when what was typed covers at least 63% of it from its start
    /// (`(word - typed) / word < 0.37`), and a long lead-in is cut at a word boundary at least
    /// 12 characters before the first hit.
    static func preview(_ raw: String, query: String) -> AttributedString {
        var text = raw.replacingOccurrences(of: "\n", with: " ")
        if let first = ChatSearch.highlightRanges(in: text, query: query).map(\.lowerBound).min(),
           text.distance(from: text.startIndex, to: first) > 24,
           var start = text.index(first, offsetBy: -12, limitedBy: text.startIndex) {
            // Back to the start of the word it fell in.
            while start > text.startIndex, !text[text.index(before: start)].isWhitespace {
                start = text.index(before: start)
            }
            if start > text.startIndex { text = "\u{2026}" + String(text[start...]) }
        }
        var out = AttributedString(text)
        out.foregroundColor = Color.secondary
        for r in wordRanges(in: text, query: query) {
            if let a = Range(r, in: out) { out[a].foregroundColor = Color.primary }
        }
        return out
    }

    /// Each hit widened to the end of its word, kept only when the typed part covers 63% of it.
    static func wordRanges(in text: String, query: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        for r in ChatSearch.highlightRanges(in: text, query: query) {
            var end = r.upperBound
            while end < text.endIndex, text[end].isLetter || text[end].isNumber {
                end = text.index(after: end)
            }
            let word = Double(text.distance(from: r.lowerBound, to: end))
            let typed = Double(text.distance(from: r.lowerBound, to: r.upperBound))
            guard word > 0, (word - typed) / word < 0.37 else { continue }
            out.append(r.lowerBound..<end)
        }
        return out
    }
}

/// ⛔ HIS WORDS, EVERY SEARCH — owner, 2026-09-27, with the screenshot: "No Results / There were no
/// results for "…". / Try a new search." One view, so the chat search and the message search
/// cannot say it two ways.
struct NoSearchResults: View {
    let query: String
    /// A close spelling of a name this phone already knows (owner 2026-10-31: "fix the typo for
    /// them"), tapped to search it instead.
    var suggestion: String? = nil
    var onSuggest: ((String) -> Void)? = nil
    /// The next search to try when nothing here matched: public channels.
    var onFindChannels: (() -> Void)? = nil
    /// ⛔ THE MESSAGE REQUESTS EMPTY PAGE'S TYPE — owner 2026-10-16: "exactly the size, type and
    /// font of the message requests page". Title 17 semibold, line 15 secondary
    /// (MessageRequestsView `emptyLine`). Same words, still no icon (the reference app draws an
    /// animated one here; we have no art of our own for it, so the slot stays empty).
    /// 8 between the lines and 16 at the sides, the reference's spacing (2026-12-01).
    var body: some View {
        VStack(spacing: 8) {
            Text("No Results")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
            Text("There were no results for \"\(query)\".\nTry a new search.")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let suggestion, let onSuggest {
                Button { onSuggest(suggestion) } label: {
                    (Text("Did you mean ").foregroundStyle(.secondary)
                     + Text(suggestion).foregroundStyle(Color.fariinAction).fontWeight(.semibold)
                     + Text("?").foregroundStyle(.secondary))
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .padding(.top, 4)
            }
            if let onFindChannels {
                Button(action: onFindChannels) {
                    Label("Find Channels", systemImage: "megaphone")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.fariinAction)
                        .padding(.horizontal, 18).frame(height: 40)
                        .overlay(Capsule().strokeBorder(Color.fariinAction.opacity(0.35), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .padding(.top, 6)
            }
        }
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A remembered person, drawn from what Recent stores plus what the app already knows.
///
/// ⚠️ THE PHOTO IS RESOLVED LIVE, NOT REMEMBERED. `ProfilePhotoIndex.header` answers synchronously
/// AND applies the Profile Picture audience, so somebody who has since set their photo to Contacts
/// Only stops showing one here without this row knowing anything about privacy. The compact search
/// row (`SearchPeerRow`), with their last seen under the name.
private struct RecentPersonRow: View {
    let uid: String
    let title: String
    let handle: String

    var body: some View {
        SearchPeerRow(name: shownName, photo: photo, uid: uid, lastSeen: true,
                      personName: true)
            .overlay(alignment: .trailing) {
                if RecentOpening.shared.uid == uid { ProgressView().padding(.trailing, 16) }
            }
    }

    /// The name I saved them under wins over the one stored when the row was tapped.
    private var shownName: String {
        if let saved = ContactNames.shared.name(for: uid), !saved.isEmpty { return saved }
        return title.isEmpty ? handle : title
    }

    private var photo: String? {
        ProfilePhotoIndex.header(uid: uid, fallbackPhoto: nil, fallbackPoster: nil,
                                 iAmContact: PrivacyPrefs.mayViewPhotoOf(uid)).photoUrl
    }
}

/// The Recent person whose profile is being fetched from the server after a tap: their row shows a
/// small spinner until it opens or fails (loading audit 2026-11-17: the tap gave no sign at all).
/// Observed by the row itself, since the results table does not rebuild cells for screen state.
@MainActor @Observable final class RecentOpening {
    static let shared = RecentOpening()
    var uid: String?
    /// Moved on by every tap that starts a fetch and by the search page closing: a fetch whose
    /// token is no longer this one opens nothing (`ChatSearchPage.openPerson`).
    @ObservationIgnored var token = 0
}

/// ⛔ ONE ROW SIZE FOR THE WHOLE SEARCH PAGE (owner 2026-12-02, circling a small Recent row next
/// to a big Messages row: "size is different"). Every row on the page, Recent, chats, contacts,
/// people, channels and groups, suggestions and messages, uses these numbers, taken from the
/// Messages row and its placeholder (`SearchShimmerRow`): a 60 pt face 16 pt from the edge, the
/// text from 86, at least 76 tall, the title 16 semibold, the line under it 15, the hairline from
/// the text's start to 16 short of the right edge. Channels and groups keep their squircle.
enum SearchRowMetrics {
    static let avatar: CGFloat = 60
    static let leading: CGFloat = 16
    /// Where the text starts, and where the separator under the row starts.
    static let textInset: CGFloat = 86
    static let trailing: CGFloat = 16
    static let minHeight: CGFloat = 76
    static let verticalPad: CGFloat = 8
    /// The gap between the face and the text.
    static var gap: CGFloat { textInset - leading - avatar }
    static var titleFont: Font { .system(size: 16, weight: .semibold) }
    static var lineFont: Font { .system(size: 15) }
    /// An icon drawn where a face goes (invite, date, Find Channels).
    static var iconFont: Font { .system(size: 24, weight: .medium) }
}

/// ⛔ THE SEARCH PAGE'S PEER ROW: the face, the name, one grey line, sized by `SearchRowMetrics`
/// like every other row on the page. A global result writes its @name in the accent colour, then
/// ", 12 members". Every peer on the page uses it: Recent, my chats found by name, people and
/// public groups; Messages uses `SearchMessageRow` with the same numbers.
///
/// A person's line, when nothing else is given and `lastSeen` is on, is their last seen, read
/// once per person (`RecentLastSeen`); "online" in the accent colour.
struct SearchPeerRow: View {
    let name: String
    let photo: String?
    /// A person: their verified mark, and their last seen when asked for.
    var uid: String?
    var line: String?
    /// A global result's @name, drawn first in the accent colour.
    var handle: String?
    var lastSeen: Bool
    var groupBadge: Bool
    /// Fariin's Scam / Fake label on a group, shown in place of the tick (owner 2026-10-28).
    var groupLabel: String
    /// The group's badge type (`Conversation.groupVerifiedType`): gold for a company, as in the chat list.
    var groupKind: Verification.Kind?
    /// The official Fariin channel: its own tick (`VerifiedTick`), drawn from the fixed id as the
    /// chat list does, never from a field.
    var official: Bool
    /// A channel's photo is the channel shape, as in the chat list (owner 2026-10-29).
    var squircle: Bool
    /// My chat's unread count, drawn at the end of the row (grey when muted), as in the chat list.
    var unread: Int
    var muted: Bool
    /// A person's name. No longer changes the drawing (one title font on every row, 2026-12-02).
    var personName: Bool
    @State private var seen: RecentLastSeen.Line?

    static let avatar: CGFloat = SearchRowMetrics.avatar
    static let leading: CGFloat = SearchRowMetrics.leading
    /// Where the text starts, and where the separator under the row starts.
    static let textInset: CGFloat = SearchRowMetrics.textInset
    static let minHeight: CGFloat = SearchRowMetrics.minHeight

    /// ⚠️ SPELLED OUT: the private `@State` above would make the synthesised one private, and
    /// the chat list (another file) builds this row for found people.
    init(name: String, photo: String?, uid: String? = nil, line: String? = nil, handle: String? = nil,
         lastSeen: Bool = false, groupBadge: Bool = false, groupLabel: String = "", squircle: Bool = false,
         unread: Int = 0, muted: Bool = false, personName: Bool = false,
         groupKind: Verification.Kind? = nil, official: Bool = false) {
        self.groupKind = groupKind
        self.official = official
        self.unread = unread
        self.muted = muted
        self.personName = personName
        self.name = name
        self.photo = photo
        self.uid = uid
        self.line = line
        self.handle = handle
        self.lastSeen = lastSeen
        self.groupBadge = groupBadge
        self.groupLabel = groupLabel
        self.squircle = squircle
    }

    var body: some View {
        HStack(spacing: Self.textInset - Self.leading - Self.avatar) {
            AvatarView(name: name, photoUrl: photo, size: Self.avatar)
                .avatarSquircle(squircle)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    nameText.font(SearchRowMetrics.titleFont).foregroundStyle(.primary).lineLimit(1)
                    if official {
                        VerifiedTick(size: 14)
                    } else if let uid {
                        VerifiedMark(uid: uid, size: 14)
                    } else {
                        GroupVerifiedMark(on: groupBadge, size: 14, kind: groupKind, label: groupLabel)
                    }
                }
                subtitle
            }
            Spacer(minLength: 0)
            if unread > 0 { unreadPill }
        }
        .padding(.leading, Self.leading)
        .padding(.trailing, SearchRowMetrics.trailing)
        .padding(.vertical, SearchRowMetrics.verticalPad)
        .frame(minHeight: Self.minHeight)
        .contentShape(Rectangle())
        // VoiceOver: one stop per row (name, mark, line, count), not four.
        .accessibilityElement(children: .combine)
        .task(id: uid) {
            guard lastSeen, let uid, line == nil else { return }
            seen = RecentLastSeen.cached(uid)
            if let fresh = await RecentLastSeen.load(uid) { seen = fresh }
        }
    }

    /// The whole name in the page's title font (owner 2026-12-02: one title font on every row, the
    /// Messages row's). `personName` no longer splits the weight; kept so callers stay unchanged.
    private var nameText: Text {
        Text(name)
    }

    /// The chat list's count: 20 pt tall, at least round, 14 pt figures, grey when muted.
    private var unreadPill: some View {
        Text(unread > 999 ? "999+" : "\(unread)")
            .font(.system(size: 14, weight: .regular).monospacedDigit())
            // fariinAction is white at night: its figures take onFariinAction, as the top row's do.
            .foregroundStyle(muted ? Color.white : Color.onFariinAction)
            .padding(.horizontal, 5)
            .frame(minWidth: 20, minHeight: 20)
            .background(Capsule().fill(muted ? Color(uiColor: .systemGray) : Color.fariinAction))
            .padding(.leading, 8)
            .accessibilityLabel("\(unread) unread")
    }

    @ViewBuilder private var subtitle: some View {
        if let handle, !handle.isEmpty {
            (Text("@" + handle).foregroundStyle(Color.fariinAction)
             + Text(line.map { ", " + $0 } ?? "").foregroundStyle(.secondary))
                .font(SearchRowMetrics.lineFont)
                .lineLimit(1)
        } else if let text = line ?? (lastSeen ? seen?.text : nil) {
            Text(text).font(SearchRowMetrics.lineFont)
                .foregroundStyle(line == nil && seen?.online == true ? Color.fariinAction : .secondary)
                .lineLimit(1)
        }
    }
}

/// Last seen for a Recent row, the chat header's rules: my own last seen hidden from everyone (or
/// shared off) means I see nobody's; theirs must allow me; a refused or missing answer reads
/// "last seen recently", as the reference app says it. One read per person, kept for the session.
@MainActor enum RecentLastSeen {
    struct Line: Equatable { let text: String; let online: Bool }
    private static var memo: [String: Line] = [:]

    /// When each answer in `memo` was read.
    private static var readAt: [String: Date] = [:]

    static func cached(_ uid: String) -> Line? { memo[uid] }

    /// The kept answer while it is younger than `maxAge`, otherwise a new read. The top people row
    /// asks this way, so scrolling it back and forth reads each face at most once a minute.
    static func loadIfStale(_ uid: String, maxAge: TimeInterval = 60) async -> Line? {
        if let kept = memo[uid], let at = readAt[uid], Date().timeIntervalSince(at) < maxAge { return kept }
        return await load(uid)
    }

    static func load(_ uid: String) async -> Line? {
        readAt[uid] = Date()
        let hidden = Line(text: "last seen recently", online: false)
        let shareMine = UserDefaults.standard.object(forKey: "shareLastSeen") as? Bool ?? true
        guard PrivacyPrefs.mine("lastSeen") != .nobody, shareMine else { memo[uid] = hidden; return hidden }
        let db = FirestoreHub.db
        let privacy = ((try? await db.collection("users").document(uid).getDocument())?
            .data()?["privacy"] as? [String: String]) ?? [:]
        guard PrivacyPrefs.allows(privacy, "lastSeen", contactOfMine: PrivacyPrefs.isContact(uid)),
              let d = (try? await db.collection("users").document(uid)
                        .collection("presence").document("state").getDocument())?.data() else {
            memo[uid] = hidden
            return hidden
        }
        let out: Line
        if d["online"] as? Bool == true {
            out = Line(text: "online", online: true)
        } else if let la = (d["lastActive"] as? Timestamp)?.dateValue() {
            let f = RelativeDateTimeFormatter(); f.unitsStyle = .short
            out = Line(text: "last seen " + f.localizedString(for: la, relativeTo: Date()), online: false)
        } else {
            out = hidden
        }
        memo[uid] = out
        return out
    }
}

// MARK: - The results list, in UIKit

/// ⛔ THE LIST IS A `UITableView` — his explicit ask, 2026-09-09: "also search page make it uikit",
/// and the chat list beside it already is one.
///
/// ⚠️ THIS FOLLOWS `ChatListTable`'S SHAPE ON PURPOSE, NOT A SECOND ONE OF ITS OWN: a
/// `UIViewControllerRepresentable` wrapping a grouped table whose rows are SwiftUI views in a
/// `UIHostingConfiguration`, with a held header view per section and `leastNormalMagnitude`
/// headers/footers so the grouped style adds no spacing of its own. What it deliberately does NOT
/// carry over is everything that exists there for the pin animation — the render state, the
/// `beginUpdates`/`endUpdates` diff, the in-place `refreshVisibleContent`, the select mode and the
/// swipe actions. Nothing on a search page moves between sections; a new query is a new list.
/// People taken off the top row by a long press, per account, on this phone (theirs resets the
/// server rating; ours has none, so the choice is remembered here).
@Observable final class TopPeersHidden {
    static let shared = TopPeersHidden()
    private(set) var ids: Set<String> = []
    private var account = ""

    private static func key(_ uid: String) -> String { "topPeersHidden.v1.\(uid)" }

    private init() { sync() }

    private func sync() {
        let uid = AuthService.shared.uid ?? ""
        guard uid != account else { return }
        account = uid
        ids = Set(UserDefaults.standard.stringArray(forKey: Self.key(uid)) ?? [])
    }

    /// The ids hidden by `uid`. `ids` is loaded for the account signed in when it was last synced
    /// (the first use, or a hide), so after switching accounts it can still be the previous one's:
    /// a 1:1 id names both people, and B would lose A's chat from the row because A hid it.
    func hidden(for uid: String) -> Set<String> {
        if uid == account { return ids }
        return Set(UserDefaults.standard.stringArray(forKey: Self.key(uid)) ?? [])
    }

    func hide(_ cid: String) {
        sync()
        ids.insert(cid)
        UserDefaults.standard.set(Array(ids), forKey: Self.key(account))
    }
}

/// ⛔ THE TOP ROW'S ORDER (2026-12-01, the reference app's top peers rating): who I write to, not
/// who wrote last. Each 1:1 chat scores the sum of exp(-age in days / 7) over the messages I sent
/// in it in the last 30 days, so a message today counts 1, a week ago 0.37, a month ago 0.01.
///
/// The reference app rates on its server; ours reads the phone's own copy of the messages (the
/// Firestore cache, the same `source: .cache` read `ThreadRepository` makes for my unacked sends),
/// so it costs no server read and never leaves the phone. Worked out at most once a minute, off
/// the main thread, and only for chats that moved in the last 30 days.
@MainActor @Observable final class TopPeersRating {
    static let shared = TopPeersRating()
    /// Score by conversation id, for `account` only. A chat with no score has none of my messages
    /// on this phone in the window.
    private(set) var scores: [String: Double] = [:]
    @ObservationIgnored private var account = ""
    @ObservationIgnored private var lastRun = Date.distantPast
    @ObservationIgnored private var task: Task<Void, Never>?

    static let window: TimeInterval = 30 * 86_400
    static let decayDays: Double = 7
    /// The most chats read per pass, newest first.
    static let maxChats = 60

    private init() {}

    /// The scores for whoever asks, empty when they belong to someone else.
    /// Named apart from `scores` on purpose: a method and an observed property sharing one base
    /// name leaves the `\.scores` key path the Observation macro writes open to two readings.
    func rating(for me: String) -> [String: Double] { me == account ? self.scores : [:] }

    /// Work the scores out again, unless that was done less than a minute ago.
    func refresh(me: String) {
        guard !me.isEmpty else { return }
        if account != me {
            account = me
            scores = [:]
            lastRun = .distantPast
            task?.cancel()
            task = nil
        }
        guard task == nil, Date().timeIntervalSince(lastRun) >= 60 else { return }
        lastRun = Date()
        let since = Date().addingTimeInterval(-Self.window)
        let sinceMs = since.timeIntervalSince1970 * 1000
        let cids = ConversationsRepository.shared.conversations
            .filter { !$0.isGroup && $0.id.contains("_") && $0.updatedAtMillis >= sinceMs }
            .sorted { $0.updatedAtMillis > $1.updatedAtMillis }
            .prefix(Self.maxChats)
            .map(\.id)
        let db = FirestoreHub.db
        let decay = Self.decayDays
        task = Task {
            var out: [String: Double] = [:]
            await withTaskGroup(of: (String, Double).self) { group in
                for cid in cids {
                    group.addTask {
                        let q = db.collection("conversations").document(cid).collection("messages")
                            .whereField("authorId", isEqualTo: me)
                            .whereField("createdAt", isGreaterThan: Timestamp(date: since))
                        guard let snap = try? await q.getDocuments(source: .cache) else { return (cid, 0) }
                        let now = Date()
                        var sum = 0.0
                        for doc in snap.documents {
                            guard let t = (doc.data()["createdAt"] as? Timestamp)?.dateValue() else { continue }
                            sum += exp(-max(0, now.timeIntervalSince(t)) / 86_400 / decay)
                        }
                        return (cid, sum)
                    }
                }
                for await (cid, sum) in group where sum > 0 { out[cid] = sum }
            }
            // Cancelled: an account switch already let go of this pass (and may have started another).
            guard !Task.isCancelled else { return }
            self.task = nil
            // Signed out or switched meanwhile: this pass belongs to nobody.
            guard self.account == me, AuthService.shared.uid == me else { return }
            if out != self.scores { self.scores = out }
        }
    }
}

/// The reference app's top people row: 60pt faces, the name under each in 11pt on one line, an
/// unread count at the face's top right (grey when muted). Tap opens the chat; a long press offers
/// Remove. Scrolling sideways.
///
/// Its numbers (2026-12-01): the row 96 tall, each cell 80 wide, the face at 4 from the top, the
/// name's top at 68. The count is a 20 pt tall pill, as wide as its text plus 10 (never under 20),
/// its left edge at the cell width minus 1.8 times its own width, 2 from the top.
struct TopPeersRow: View {
    static let height: CGFloat = 96
    static let cellWidth: CGFloat = 80
    static let face: CGFloat = 60
    let peers: [Conversation]
    let me: String
    var onOpen: (Conversation) -> Void
    /// The chat list's own long-press menu and peek (the reference app's top row long press:
    /// the chat's preview, its red Clear from Recents first, then the chat menu).
    var chatMenu: (Conversation) -> [UIMenuElement] = { _ in [] }
    var chatPeek: ((Conversation) -> UIViewController)? = nil

    /// ⛔ A UIKIT STRIP, NOT A SWIFTUI `ScrollView` (2026-12-01): iOS scrolls to the top on a
    /// status-bar tap only when exactly ONE visible scroll view has `scrollsToTop`, and a SwiftUI
    /// `ScrollView` cannot switch it off. This strip turns it off, so the tap reaches the results.
    var body: some View {
        TopPeersStrip(peers: peers, cell: { c in AnyView(item(c)) }, onOpen: onOpen,
                      onHide: { c in
                          withAnimation(.easeInOut(duration: 0.2)) { TopPeersHidden.shared.hide(c.id) }
                      },
                      menu: chatMenu, peek: chatPeek)
            .frame(height: Self.height)
    }

    private func item(_ c: Conversation) -> some View {
        let name = c.displayName(me)
        let first = name.split(separator: " ").first.map(String.init) ?? name
        let unread = c.unread(me)
        let muted = c.isMuted(me, now: Date().timeIntervalSince1970 * 1000)
        let count = unread > 99 ? "99+" : "\(unread)"
        let badgeW = Self.badgeWidth(count)
        return ZStack(alignment: .topLeading) {
            AvatarView(name: name, photoUrl: c.displayPhoto(me), size: Self.face)
                .avatarSquircle(c.isChannel)
                .offset(x: (Self.cellWidth - Self.face) / 2, y: 4)
            Text(first)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(width: Self.cellWidth - 8)
                .offset(x: 4, y: 68)
            // Online: a green dot on the face's lower right, its left edge 14 past the middle.
            TopPeerOnlineDot(uid: c.otherUid(me))
                .offset(x: Self.cellWidth / 2 + 14, y: Self.cellWidth - TopPeerOnlineDot.size - 30)
            if unread > 0 {
                Text(count)
                    .font(.system(size: 14))
                    .foregroundStyle(muted ? Color.white : Color.onFariinAction)
                    .lineLimit(1)
                    .frame(width: badgeW, height: 20)
                    .background(Capsule().fill(muted ? Color(.systemGray) : Color.fariinAction))
                    .overlay(Capsule().stroke(Color(.systemBackground), lineWidth: 2))
                    // The left edge stays where a one-digit dot sits and a wider pill grows to the
                    // right (it used to grow left over the face), never past the cell.
                    .offset(x: min(Self.cellWidth - 36, Self.cellWidth - badgeW), y: 2)
            }
        }
        .frame(width: Self.cellWidth, height: Self.height, alignment: .topLeading)
        .contentShape(Rectangle())
        // VoiceOver: the whole name and the count as one button, not a first name and a number.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(unread > 0 ? "\(name), \(unread) unread" : name)
        .accessibilityAddTraits(.isButton)
    }

    /// The count pill's width: its text plus 10, never under 20 (a round dot for one digit).
    static func badgeWidth(_ text: String) -> CGFloat {
        let w = (text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 14)]).width
        return max(ceil(w) + 10, 20)
    }
}

/// The top row's online dot (the reference app's 14 pt mark: a 10 pt green dot in a 2 pt ring of
/// the page colour). Nothing in the app keeps everyone's presence live, and a listener per face
/// would be twenty of them, so it reads the same one-time last seen the Recent rows read
/// (`RecentLastSeen`, which applies both people's last-seen privacy), kept for a minute.
struct TopPeerOnlineDot: View {
    static let size: CGFloat = 14
    let uid: String
    @State private var online = false

    var body: some View {
        ZStack {
            if online {
                Circle()
                    .fill(Color(.systemGreen))
                    .frame(width: Self.size - 4, height: Self.size - 4)
                    .background(Circle().fill(Color(.systemBackground)).frame(width: Self.size, height: Self.size))
            }
        }
        .frame(width: Self.size, height: Self.size)
        .allowsHitTesting(false)
        .task(id: uid) {
            guard !uid.isEmpty else { return }
            online = RecentLastSeen.cached(uid)?.online == true
            if let fresh = await RecentLastSeen.loadIfStale(uid) { online = fresh.online }
        }
    }
}

/// ⛔ CHANNELS YOU JOINED (owner 2026-12-02): under the Channels filter, the channels I follow or
/// run in one horizontal row, the top people row's geometry (an 80 pt cell, a 60 pt face in the
/// channel squircle, the name under it cut with "…", my unread count on the face's top right).
/// The same UIKit strip, so a status-bar tap still reaches the results, with the chat list's long
/// press and no Remove.
struct JoinedChannelsRow: View {
    let channels: [Conversation]
    let me: String
    var onOpen: (Conversation) -> Void
    var chatMenu: (Conversation) -> [UIMenuElement] = { _ in [] }
    var chatPeek: ((Conversation) -> UIViewController)? = nil

    var body: some View {
        TopPeersStrip(peers: channels, cell: { c in AnyView(item(c)) }, onOpen: onOpen, onHide: nil,
                      menu: chatMenu, peek: chatPeek)
            .frame(height: TopPeersRow.height)
            .padding(.vertical, 4)
    }

    private func item(_ c: Conversation) -> some View {
        let w = TopPeersRow.cellWidth
        let face = TopPeersRow.face
        let name = c.displayName(me)
        let unread = c.unread(me)
        let muted = c.isMuted(me, now: Date().timeIntervalSince1970 * 1000)
        let count = unread > 99 ? "99+" : "\(unread)"
        let badgeW = TopPeersRow.badgeWidth(count)
        return ZStack(alignment: .topLeading) {
            AvatarView(name: name, photoUrl: c.displayPhoto(me), size: face)
                .avatarSquircle(true)
                .offset(x: (w - face) / 2, y: 4)
            Text(name)
                .font(.system(size: 11))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: w - 8)
                .offset(x: 4, y: 68)
            if unread > 0 {
                Text(count)
                    .font(.system(size: 14))
                    .foregroundStyle(muted ? Color.white : Color.onFariinAction)
                    .lineLimit(1)
                    .frame(width: badgeW, height: 20)
                    .background(Capsule().fill(muted ? Color(.systemGray) : Color.fariinAction))
                    .overlay(Capsule().stroke(Color(.systemBackground), lineWidth: 2))
                    .offset(x: min(w - 36, w - badgeW), y: 2)
            }
        }
        .frame(width: w, height: TopPeersRow.height, alignment: .topLeading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(unread > 0 ? "\(name), \(unread) unread" : name)
        .accessibilityAddTraits(.isButton)
    }
}

/// A Similar Channels row (owner 2026-12-02): the squircle photo, the name and its tick, a small
/// grey pill with the follower count cut short ("8.6M+", "404K+"), and the channel's description
/// in grey on up to two lines (its @name when it has none). `SearchRowMetrics` like every row.
struct SuggestedChannelRow: View {
    let channel: ChannelService.Discovered

    var body: some View {
        HStack(spacing: SearchRowMetrics.gap) {
            AvatarView(name: channel.title, photoUrl: channel.photoUrl, size: SearchRowMetrics.avatar)
                .avatarSquircle(true)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(channel.title).font(SearchRowMetrics.titleFont).foregroundStyle(.primary).lineLimit(1)
                    GroupVerifiedMark(on: channel.verified, size: 14, label: channel.label)
                    if channel.followerCount > 0 {
                        Text(Self.pill(channel.followerCount))
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
                            .fixedSize()
                            .accessibilityLabel(GroupDirectory.followersLine(channel.followerCount))
                    }
                }
                if !channel.description.isEmpty {
                    Text(channel.description)
                        .font(SearchRowMetrics.lineFont)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                } else if !channel.handle.isEmpty {
                    Text("@" + channel.handle)
                        .font(SearchRowMetrics.lineFont)
                        .foregroundStyle(Color.fariinAction)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.leading, SearchRowMetrics.leading)
        .padding(.trailing, SearchRowMetrics.trailing)
        .padding(.vertical, SearchRowMetrics.verticalPad)
        .frame(minHeight: SearchRowMetrics.minHeight)
        .contentShape(Rectangle())
    }

    /// 8,600,000 = "8.6M+", 404,500 = "404K+", 19,000,000 = "19M+"; under 1,000 the number itself.
    static func pill(_ n: Int) -> String {
        func cut(_ v: Double, _ unit: String) -> String {
            let s = v < 10 ? String(format: "%.1f", (v * 10).rounded(.down) / 10) : String(Int(v))
            return (s.hasSuffix(".0") ? String(s.dropLast(2)) : s) + unit + "+"
        }
        if n >= 1_000_000 { return cut(Double(n) / 1_000_000, "M") }
        if n >= 1_000 { return cut(Double(n) / 1_000, "K") }
        return "\(n)"
    }
}

/// The top people row's horizontal list: a collection view with `scrollsToTop` off, each cell
/// the SwiftUI face, and the chat list's long press on each (peek, Remove first, chat menu).
struct TopPeersStrip: UIViewRepresentable {
    let peers: [Conversation]
    var cell: (Conversation) -> AnyView
    var onOpen: (Conversation) -> Void
    /// The menu's red Remove (the top people row). Nil: no Remove (Channels You Joined).
    var onHide: ((Conversation) -> Void)?
    var menu: (Conversation) -> [UIMenuElement]
    var peek: ((Conversation) -> UIViewController)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.itemSize = CGSize(width: TopPeersRow.cellWidth, height: TopPeersRow.height)
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = UIEdgeInsets(top: 0, left: 6, bottom: 0, right: 6)
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.showsHorizontalScrollIndicator = false
        cv.alwaysBounceHorizontal = true
        cv.scrollsToTop = false
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Coordinator.reuse)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        context.coordinator.peers = peers
        return cv
    }

    func updateUIView(_ cv: UICollectionView, context: Context) {
        let c = context.coordinator
        c.parent = self
        // Only when what the faces show changed: this runs on every pass of the page.
        guard c.peers != peers else { return }
        let sameIds = c.peers.map(\.id) == peers.map(\.id)
        c.peers = peers
        if sameIds {
            cv.reconfigureItems(at: cv.indexPathsForVisibleItems)
        } else {
            cv.reloadData()
        }
    }

    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate {
        static let reuse = "peer"
        var parent: TopPeersStrip
        var peers: [Conversation] = []
        init(_ parent: TopPeersStrip) { self.parent = parent }

        func collectionView(_ cv: UICollectionView, numberOfItemsInSection section: Int) -> Int { peers.count }

        func collectionView(_ cv: UICollectionView, cellForItemAt ip: IndexPath) -> UICollectionViewCell {
            let cell = cv.dequeueReusableCell(withReuseIdentifier: Self.reuse, for: ip)
            guard let c = peers[safe: ip.item] else { return cell }
            let view = parent.cell(c)
            cell.contentConfiguration = UIHostingConfiguration { view }.margins(.all, 0)
            cell.backgroundColor = .clear
            return cell
        }

        func collectionView(_ cv: UICollectionView, didSelectItemAt ip: IndexPath) {
            cv.deselectItem(at: ip, animated: true)
            guard let c = peers[safe: ip.item] else { return }
            parent.onOpen(c)
        }

        func collectionView(_ cv: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                            point: CGPoint) -> UIContextMenuConfiguration? {
            guard indexPaths.count == 1, let c = peers[safe: indexPaths[0].item] else { return nil }
            let parent = self.parent
            var preview: UIContextMenuContentPreviewProvider? = nil
            if let peek = parent.peek { preview = { peek(c) } }
            return UIContextMenuConfiguration(identifier: c.id as NSString, previewProvider: preview) { _ in
                var children: [UIMenuElement] = []
                if let hide = parent.onHide {
                    let remove = UIAction(title: "Remove", image: UIImage(systemName: "trash"),
                                          attributes: .destructive) { _ in hide(c) }
                    children.append(UIMenu(options: .displayInline, children: [remove]))
                }
                let items = parent.menu(c)
                if !items.isEmpty { children.append(UIMenu(options: .displayInline, children: items)) }
                return UIMenu(children: children)
            }
        }

        /// A tap on the peek opens the chat, as on the chat list.
        func collectionView(_ cv: UICollectionView,
                            willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                            animator: UIContextMenuInteractionCommitAnimating) {
            guard let id = configuration.identifier as? String,
                  let c = peers.first(where: { $0.id == id }) else { return }
            let open = parent.onOpen
            animator.preferredCommitStyle = .dismiss
            animator.addAnimations {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { open(c) }
            }
        }
    }
}

struct SearchResultsTable: UIViewControllerRepresentable {
    var sections: [SearchPageSection]
    /// The query these rows answer. A new query swaps the list in one go; the same query (the
    /// server's rows landing, Show More, Show Less) animates what came and went.
    var query: String = ""
    /// The row's view, built on demand. `AnyView` because this table draws several row types
    /// and one of them is handed in from the screen — the same handover `ChatListTable.personRow`
    /// already makes. The cost is that a re-configured cell rebuilds its SwiftUI tree instead of
    /// updating in place, which on a page whose rows live for one query is not a cost.
    var content: (SearchPageRow) -> AnyView
    var onSelect: (SearchPageRow) -> Void
    /// A heading's control was tapped (or, for Clear, confirmed): its section's `action` id.
    var onAction: (String) -> Void
    /// The list came within 160 pt of its end.
    var onNearBottom: () -> Void = {}
    /// The top people row above Recent (owner 2026-10-25), scrolling with the list. Nil: none.
    var header: AnyView? = nil
    /// Bumped by Show More / Show Less: the next change of rows is animated. Any other change
    /// (the server's rows landing, the message index) just appears, as in the reference app.
    var animateSeq: Int = 0
    /// What the chat rows draw (`PageModel.look`): a change with the same rows redraws those on screen.
    var look: Int = 0
    /// A chat result's conversation (nil for every other row), and the chat list's own menu and
    /// peek for it: the reference app gives every chat result the inbox's long press.
    var chatFor: (SearchPageRow) -> Conversation? = { _ in nil }
    var chatMenu: (Conversation) -> [UIMenuElement] = { _ in [] }
    var chatPeek: ((Conversation) -> UIViewController)? = nil

    func makeUIViewController(context: Context) -> SearchResultsTableController {
        let vc = SearchResultsTableController()
        vc.host = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: SearchResultsTableController, context: Context) {
        context.coordinator.parent = self
        vc.apply(sections: sections, query: query, animateSeq: animateSeq, look: look)
        vc.apply(header: header)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator {
        var parent: SearchResultsTable
        init(_ parent: SearchResultsTable) { self.parent = parent }
    }
}

final class SearchResultsTableController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var host: SearchResultsTable.Coordinator?

    private var sections: [SearchPageSection] = []
    /// What the table was last drawn for. See `apply`.
    private var signature = ""
    private var shownQuery = ""
    /// The last `animateSeq` an update was drawn for.
    private var animatedSeq = 0
    /// The last `look` the rows on screen were drawn for.
    private var shownLook = 0

    /// One header view per section TITLE, kept rather than rebuilt (`ChatListTable`'s rule:
    /// `viewForHeaderInSection` is asked on every scroll). By title, not index, because sections
    /// now come and go with animation and an index can name another section after one.
    private var headerViews: [String: SearchSectionHeader] = [:]

    /// Distance from the end at which the Messages section asks for more.
    private static let nearBottom: CGFloat = 160
    private var askedNearBottom = false

    private lazy var tableView: UITableView = {
        // ⛔ PLAIN, NOT GROUPED (2026-12-01, the reference app's search list): the headings stay
        // pinned at the top while their section scrolls under them, on an opaque band.
        let t = UITableView(frame: .zero, style: .plain)
        t.separatorStyle = .none
        t.backgroundColor = .clear
        t.backgroundView = nil
        t.sectionHeaderTopPadding = 0
        // ⚠️ SELF-SIZING ROWS, WHICH IS A DELIBERATE DIFFERENCE FROM THE CHAT LIST. That table
        // computes an exact height because a self-sized row inside a `beginUpdates`/`endUpdates`
        // block corrects itself against offsets the same transaction is moving. The rows here are
        // one size (`SearchRowMetrics.minHeight`, 76) so the estimate is close and the
        // short fades below do not travel far.
        t.rowHeight = UITableView.automaticDimension
        t.estimatedRowHeight = SearchRowMetrics.minHeight
        // ⛔ HIS 28pt OF CLEARANCE, the same number the chat list carries: the floating tab bar's
        // margins are transparent, so without it the last row shows through and takes the tap.
        t.contentInset.bottom = 28
        t.verticalScrollIndicatorInsets.bottom = 28
        // Their `conversationSearchViewWillBeginDragging`, which resigns the search bar the moment a
        // drag starts. UIKit does the same thing in one property and does it for whichever view is
        // actually first responder.
        t.keyboardDismissMode = .onDrag
        t.dataSource = self
        t.delegate = self
        for kind in SearchPageRow.Kind.allCases {
            t.register(SearchResultCell.self, forCellReuseIdentifier: kind.rawValue)
        }
        return t
    }()

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.addSubview(tableView)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    /// ⚠️ THE ARRAYS ARE TAKEN EVERY PASS; THE REDRAW IS NOT. `updateUIViewController` runs on every
    /// SwiftUI pass of the chat list — a typing indicator on some other chat is enough — and
    /// reloading a table the finger is scrolling is how a list fights back. The signature is the
    /// section titles and the row ids, so the table changes exactly when the RESULTS changed.
    ///
    /// ⛔ HOW IT CHANGES (2026-12-01, the reference app's rule): a NEW query is a new list, swapped
    /// in one go. The same query changing animates ONLY for Show More / Show Less (`animateSeq`
    /// moved); the server's people landing or the message index arriving just appear.
    func apply(sections new: [SearchPageSection], query: String, animateSeq: Int = 0, look: Int = 0) {
        let sig = Self.signature(of: new)
        let lookMoved = look != shownLook
        shownLook = look
        guard sig != signature else {
            // Same rows. The headings' words may still have moved (a spinner, Show More).
            sections = new
            refreshHeaders()
            // And what a chat row draws may have (an unread count, a mute, a new name). The query
            // too: the same message rows under "hel" then "hello" bold and cut in on the new word.
            let queryMoved = query != shownQuery
            shownQuery = query
            if lookMoved || queryMoved, isViewLoaded, let visible = tableView.indexPathsForVisibleRows, !visible.isEmpty {
                tableView.reconfigureRows(at: visible)
            }
            return
        }
        let old = sections
        let sameQuery = query == shownQuery
        let asked = animateSeq != animatedSeq
        signature = sig
        shownQuery = query
        animatedSeq = animateSeq
        askedNearBottom = false
        guard sameQuery, asked, isViewLoaded, tableView.window != nil, let plan = Self.plan(from: old, to: new) else {
            sections = new
            tableView.reloadData()
            refreshHeaders()
            return
        }
        let table = tableView
        table.performBatchUpdates({
            self.sections = new
            if !plan.deleteSections.isEmpty { table.deleteSections(plan.deleteSections, with: .fade) }
            if !plan.insertSections.isEmpty { table.insertSections(plan.insertSections, with: .fade) }
            if !plan.deleteRows.isEmpty { table.deleteRows(at: plan.deleteRows, with: .fade) }
            if !plan.insertRows.isEmpty { table.insertRows(at: plan.insertRows, with: .fade) }
        }, completion: { [weak self] _ in
            self?.refreshSeparators()
            // Rows the update kept were not redrawn: when a chat row's look moved too, now.
            if lookMoved, let self, let visible = self.tableView.indexPathsForVisibleRows, !visible.isEmpty {
                self.tableView.reconfigureRows(at: visible)
            }
        })
        refreshHeaders()
        refreshSeparators()
    }

    /// What one batch update has to do to turn `old` into `new`, or nil when it is not a plain
    /// add-and-remove (a section or a row changed places): those get a reload.
    private struct UpdatePlan {
        var deleteSections = IndexSet()
        var insertSections = IndexSet()
        var deleteRows: [IndexPath] = []
        var insertRows: [IndexPath] = []
    }

    private static func plan(from old: [SearchPageSection], to new: [SearchPageSection]) -> UpdatePlan? {
        let oldTitles = old.map { $0.title ?? "" }
        let newTitles = new.map { $0.title ?? "" }
        guard Set(oldTitles).count == oldTitles.count, Set(newTitles).count == newTitles.count else { return nil }
        // Sections both lists have must keep their order.
        let keptOld = oldTitles.filter { newTitles.contains($0) }
        let keptNew = newTitles.filter { oldTitles.contains($0) }
        guard keptOld == keptNew else { return nil }
        var p = UpdatePlan()
        for (i, t) in oldTitles.enumerated() where !newTitles.contains(t) { p.deleteSections.insert(i) }
        for (j, t) in newTitles.enumerated() where !oldTitles.contains(t) { p.insertSections.insert(j) }
        for (j, t) in newTitles.enumerated() {
            guard let i = oldTitles.firstIndex(of: t) else { continue }
            let a = old[i].rows.map(\.id), b = new[j].rows.map(\.id)
            guard Set(a).count == a.count, Set(b).count == b.count else { return nil }
            let setA = Set(a), setB = Set(b)
            // Rows both have must keep their order too.
            guard a.filter({ setB.contains($0) }) == b.filter({ setA.contains($0) }) else { return nil }
            for (r, id) in a.enumerated() where !setB.contains(id) { p.deleteRows.append(IndexPath(row: r, section: i)) }
            for (r, id) in b.enumerated() where !setA.contains(id) { p.insertRows.append(IndexPath(row: r, section: j)) }
        }
        return p
    }

    private var headerHost: UIHostingController<AnyView>?

    /// The table's header view: added, updated in place, or taken away.
    func apply(header: AnyView?) {
        guard let header else {
            if tableView.tableHeaderView != nil { tableView.tableHeaderView = nil }
            return
        }
        if let host = headerHost {
            host.rootView = header
        } else {
            let host = UIHostingController(rootView: header)
            host.view.backgroundColor = .clear
            if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
            addChild(host)
            host.didMove(toParent: self)
            headerHost = host
        }
        guard let v = headerHost?.view, tableView.tableHeaderView !== v else { return }
        v.frame = CGRect(x: 0, y: 0, width: tableView.bounds.width, height: TopPeersRow.height)
        tableView.tableHeaderView = v
    }

    private static func signature(of sections: [SearchPageSection]) -> String {
        sections.map { s in
            (s.title ?? "") + "|" + s.rows.map(\.id).joined(separator: ",")
        }.joined(separator: ";")
    }

    private func row(at ip: IndexPath) -> SearchPageRow? {
        sections[safe: ip.section]?.rows[safe: ip.row]
    }

    // MARK: Data source

    func numberOfSections(in tableView: UITableView) -> Int { sections.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        sections[safe: section]?.rows.count ?? 0
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        guard let r = row(at: indexPath), let host else { return UITableViewCell() }
        // ⚠️ A REUSE IDENTIFIER PER KIND. A cell that has held a chat row's view tree and is then
        // handed a person's is the case `ChatListTable`'s two identifiers exist for.
        let cell = tableView.dequeueReusableCell(withIdentifier: r.kind.rawValue, for: indexPath)
        guard let c = cell as? SearchResultCell else { return cell }
        c.backgroundColor = .clear
        c.contentConfiguration = UIHostingConfiguration { host.parent.content(r) }.margins(.all, 0)
        c.selectionStyle = (r.kind == .messageLoading || r.kind == .messagesCapped || r.kind == .joinedChannels) ? .none : .default
        configureSeparator(c, at: indexPath)
        return c
    }

    // MARK: Separators

    /// ⛔ A HAIRLINE UNDER EVERY ROW BUT A SECTION'S LAST (2026-12-01, the reference app's search):
    /// from the text's start (86) to 16 short of the right edge, under every kind of row alike
    /// (`SearchRowMetrics`, owner 2026-12-02).
    private func configureSeparator(_ c: SearchResultCell, at ip: IndexPath) {
        guard let r = row(at: ip), let count = sections[safe: ip.section]?.rows.count else { return }
        let last = ip.row == count - 1
        switch r.kind {
        case .message:
            c.setSeparator(hidden: last, leading: SearchRowMetrics.textInset, trailing: SearchRowMetrics.trailing)
        case .messageLoading, .findChannels, .messagesCapped, .joinedChannels:
            c.setSeparator(hidden: true, leading: 0, trailing: 0)
        default:
            c.setSeparator(hidden: last, leading: SearchRowMetrics.textInset, trailing: SearchRowMetrics.trailing)
        }
    }

    /// After rows came or went, the row that is now (or no longer) a section's last.
    private func refreshSeparators() {
        for ip in tableView.indexPathsForVisibleRows ?? [] {
            if let c = tableView.cellForRow(at: ip) as? SearchResultCell { configureSeparator(c, at: ip) }
        }
    }

    // MARK: Headers

    /// ⛔ 28 PT HEADINGS (2026-12-01, the reference app's search): the title in 13 pt regular grey
    /// capitals 16 from the left, the control (Clear, Show More, Show Less) in 13 pt at 16 from the
    /// right, on the page's own colour so pinned rows pass under it unseen.
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let model = sections[safe: section], let title = model.title else { return UIView() }
        let header: SearchSectionHeader
        if let existing = headerViews[title] {
            header = existing
        } else {
            header = SearchSectionHeader()
            headerViews[title] = header
        }
        configure(header, model)
        return header
    }

    private func configure(_ header: SearchSectionHeader, _ model: SearchPageSection) {
        header.title = model.title
        header.loading = model.loading
        // Written out rather than as a ternary: a closure and `nil` in the same conditional is the
        // shape Swift most often calls ambiguous, and this is not worth a CI round to find out.
        if let id = model.action, let words = model.actionTitle {
            header.setAction(title: words, confirmsClear: id == "clear") { [weak self] in
                self?.host?.parent.onAction(id)
            }
        } else {
            header.setAction(title: nil, confirmsClear: false, nil)
        }
    }

    /// The headings on screen, re-told what they say (a same-query update does not re-ask for them).
    private func refreshHeaders() {
        for model in sections {
            guard let title = model.title, let header = headerViews[title] else { continue }
            configure(header, model)
        }
    }

    /// A fixed height: arithmetic, not a measurement that can go stale behind you.
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        guard sections[safe: section]?.title != nil else { return .leastNormalMagnitude }
        return SearchSectionHeader.height
    }

    func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? { nil }

    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        .leastNormalMagnitude
    }

    // MARK: Selection

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        // Faded out (0.3 s), as the reference app lets go of a pressed row.
        tableView.deselectRow(at: indexPath, animated: true)
        guard let r = row(at: indexPath) else { return }
        host?.parent.onSelect(r)
    }

    func tableView(_ tableView: UITableView, shouldHighlightRowAt indexPath: IndexPath) -> Bool {
        let kind = row(at: indexPath)?.kind
        return kind != .messageLoading && kind != .messagesCapped && kind != .joinedChannels
    }

    /// No swipe actions on this page. The reference offers its chat and group results the same
    /// swipes as the inbox; ours are the chat list's handlers and he asked for a search page, not
    /// for a second place to archive from.
    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool { false }

    // MARK: Paging

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        let left = scrollView.contentSize.height + scrollView.adjustedContentInset.bottom
            - scrollView.contentOffset.y - scrollView.bounds.height
        if left < Self.nearBottom {
            guard !askedNearBottom, scrollView.contentSize.height > scrollView.bounds.height else { return }
            askedNearBottom = true
            host?.parent.onNearBottom()
        } else {
            askedNearBottom = false
        }
    }

    // MARK: Long press

    /// A result's long press. A chat (or group, or channel) gets the chat list's own menu with
    /// the chat's peek above it, as the reference app gives every chat result. A row in a Recent
    /// section gets the red Remove from Recent first (owner 2026-11-19), then a line, then the
    /// chat's menu when it is a chat. Other rows keep no menu.
    func tableView(_ tableView: UITableView, contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        guard let r = row(at: indexPath), let parent = host?.parent else { return nil }
        let inRecent = sections[safe: indexPath.section]?.isRecent == true
            && (r.kind == .recentChat || r.kind == .recentPerson || r.kind == .publicGroup)
        let chat = parent.chatFor(r)
        guard inRecent || chat != nil else { return nil }
        // A Recent chat row is keyed by its chat; a person recorded before the chat existed is
        // keyed by their uid, so both go.
        var keys: Set<String> = [r.key]
        if r.kind == .recentChat, let me = AuthService.shared.uid {
            let parts = r.key.split(separator: "_").map(String.init)
            if parts.count == 2, parts.contains(me), let other = parts.first(where: { $0 != me }) { keys.insert(other) }
        }
        var preview: UIContextMenuContentPreviewProvider? = nil
        if let chat, let peek = parent.chatPeek {
            preview = { peek(chat) }
        }
        let menu = parent.chatMenu
        // The row's id, so a tap on the peek can find the row again (`willPerformPreviewAction`).
        return UIContextMenuConfiguration(identifier: r.id as NSString, previewProvider: preview) { _ in
            var children: [UIMenuElement] = []
            if inRecent {
                let remove = UIAction(title: "Remove from Recent", image: UIImage(systemName: "xmark.circle"),
                                      attributes: .destructive) { _ in
                    for k in keys { RecentSearches.shared.remove(key: k) }
                }
                children.append(UIMenu(options: .displayInline, children: [remove]))
            }
            if let chat {
                let items = menu(chat)
                if !items.isEmpty { children.append(UIMenu(options: .displayInline, children: items)) }
            }
            return UIMenu(children: children)
        }
    }

    /// A tap on a chat's peek opens that chat, as the chat list does (the menu closes first).
    func tableView(_ tableView: UITableView,
                   willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                   animator: UIContextMenuInteractionCommitAnimating) {
        guard let id = configuration.identifier as? String, let parent = host?.parent else { return }
        var found: SearchPageRow? = nil
        for s in sections {
            if let r = s.rows.first(where: { $0.id == id }) { found = r; break }
        }
        guard let r = found, parent.chatFor(r) != nil else { return }
        animator.preferredCommitStyle = .dismiss
        animator.addAnimations {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { parent.onSelect(r) }
        }
    }
}

/// A cell that is nothing but a host for the SwiftUI row, plus the hairline under it.
private final class SearchResultCell: UITableViewCell {
    private let separator = UIView()
    private var separatorLeading: NSLayoutConstraint?
    private var separatorTrailing: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        separator.backgroundColor = .separator
        separator.isUserInteractionEnabled = false
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        let leading = separator.leadingAnchor.constraint(equalTo: leadingAnchor)
        let trailing = separator.trailingAnchor.constraint(equalTo: trailingAnchor)
        NSLayoutConstraint.activate([
            leading, trailing,
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
        ])
        separatorLeading = leading
        separatorTrailing = trailing
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setSeparator(hidden: Bool, leading: CGFloat, trailing: CGFloat) {
        separator.isHidden = hidden
        separatorLeading?.constant = leading
        separatorTrailing?.constant = -trailing
        bringSubviewToFront(separator)
    }

    /// The chat list's fix, carried over rather than rediscovered: a cell holding a content
    /// configuration re-resolves its BACKGROUND configuration against its state, so the clear colour
    /// assigned once at dequeue is not the last word. Deciding it here is UIKit asking the cell what
    /// it looks like in the state it is actually in.
    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        var background = UIBackgroundConfiguration.clear()
        if state.isHighlighted {
            // The system's own press fill, resolved for this state rather than picked by eye.
            background.backgroundColor = UIBackgroundConfiguration.listPlainCell()
                .updated(for: state).backgroundColor ?? .systemFill
        }
        backgroundConfiguration = background
    }
}

/// A search section's heading: 28 tall, the title in 13 pt grey capitals, and on the right either
/// a control (Clear, Show More, Show Less) or a small spinner while the server still answers.
final class SearchSectionHeader: UIView {
    static let height: CGFloat = 28

    var title: String? {
        didSet {
            guard title != oldValue else { return }
            label.text = title?.uppercased()
            // Read as words, not spelt out in capitals, and as a heading VoiceOver's rotor finds.
            label.accessibilityLabel = title
            label.isHidden = title == nil
        }
    }

    /// The server is still answering: a small spinner beside the title.
    var loading = false {
        didSet {
            guard loading != oldValue else { return }
            if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
        }
    }

    private var onAction: (() -> Void)?
    private var actionTitle: String?
    private var confirmsClear = false
    private let label = UILabel()
    private let actionButton = UIButton(type: .system)
    private let spinner = UIActivityIndicatorView(style: .medium)

    override init(frame: CGRect) {
        super.init(frame: frame)
        // Opaque: pinned at the top, rows scroll under it.
        backgroundColor = .systemBackground

        label.font = .systemFont(ofSize: 13)
        label.textColor = .secondaryLabel
        label.accessibilityTraits = .header
        // ⚠️ THE HEADING YIELDS, THE CONTROL DOES NOT: at the largest widths the title truncates
        // rather than pushing the control off.
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        spinner.hidesWhenStopped = true
        spinner.transform = CGAffineTransform(scaleX: 0.7, y: 0.7)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)

        actionButton.setTitleColor(UIColor.fariinAction, for: .normal)
        actionButton.titleLabel?.font = .systemFont(ofSize: 13)
        actionButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        actionButton.setContentHuggingPriority(.required, for: .horizontal)
        actionButton.isHidden = true
        actionButton.addTarget(self, action: #selector(actionTapped), for: .touchUpInside)
        // The keyboard goes down first, so the Clear question is not opened under it.
        actionButton.addTarget(self, action: #selector(menuOpening), for: .menuActionTriggered)
        actionButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(actionButton)

        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 4),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionButton.leadingAnchor.constraint(greaterThanOrEqualTo: spinner.trailingAnchor, constant: 8),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The control at the right. `confirmsClear`: Recent's Clear asks first, in a menu on the
    /// button itself (2026-12-01); the clearing runs once that menu has closed.
    func setAction(title: String?, confirmsClear: Bool, _ action: (() -> Void)?) {
        onAction = action
        actionButton.isHidden = title == nil || action == nil
        if title != actionTitle {
            actionTitle = title
            UIView.performWithoutAnimation {
                actionButton.setTitle(title, for: .normal)
                actionButton.layoutIfNeeded()
            }
        }
        if confirmsClear != self.confirmsClear || (confirmsClear && actionButton.menu == nil) {
            self.confirmsClear = confirmsClear
            if confirmsClear {
                let clear = UIAction(title: "Clear", attributes: .destructive) { [weak self] _ in
                    // After the menu has gone, not under it.
                    DispatchQueue.main.async { self?.onAction?() }
                }
                actionButton.menu = UIMenu(title: "Clear your search history?", children: [clear])
                actionButton.showsMenuAsPrimaryAction = true
            } else {
                actionButton.menu = nil
                actionButton.showsMenuAsPrimaryAction = false
            }
        }
    }

    @objc private func actionTapped() {
        guard !confirmsClear else { return }
        onAction?()
    }

    @objc private func menuOpening() {
        window?.endEditing(true)
    }
}


/// "Did you mean â€¦?" (owner 2026-10-31): the known name a mistyped search was most likely aiming at.
/// Edit distance on the folded text, against the whole name and each of its words, one slip allowed
/// for a short word and two for a longer one. Nothing when the search already appears in a name.
enum SearchSuggest {
    static func closest(to query: String, in names: [String]) -> String? {
        let q = fold(query)
        guard q.count >= 3 else { return nil }
        let limit = q.count <= 4 ? 1 : 2
        var best: (name: String, d: Int)?
        for name in Set(names) where !name.isEmpty {
            let n = fold(name)
            if n.contains(q) { return nil }
            let parts = [n] + n.split(separator: " ").map(String.init)
            let d = parts.map { distance(q, String($0.prefix(q.count + limit))) }.min() ?? 99
            if d <= limit, d < (best?.d ?? 99) { best = (name, d) }
        }
        return best?.name
    }

    private static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }
}
