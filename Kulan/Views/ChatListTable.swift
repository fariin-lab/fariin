import SwiftUI
import UIKit
import Combine

/// THE CHAT LIST AS A `UITableView`, because a row has to physically travel between sections.
///
/// ⛔ HIS INSTRUCTION, 2026-09-02, after three reports on the pin animation: "go start now, chat
/// list → UITableView". The last of those reports is what makes it necessary rather than tidy.
///
/// ⚠️ WHY SwiftUI COULD NOT FINISH THE JOB, stated once so nobody reverses this later. A row leaving
/// one `ForEach` for another is a DELETE and an INSERT to SwiftUI's diff — there is no spelling of
/// "this row moved to that section". So pinning crossfaded a row out of Chats and into Pinned, where
/// the reference app calls `moveRow(at:to:)` and the row flies. Everything else about their chat
/// list we matched in SwiftUI; this one thing has no SwiftUI equivalent at all.
///
/// ⚠️ THEIR STRUCTURE, READ FROM SOURCE (`CLVTableDataSource`, `ChatListViewController+Loading`) and
/// not from memory, which is what he asked for:
///   • `UITableView(frame: .zero, style: .grouped)` — grouped so headers scroll instead of floating.
///   • `separatorStyle = .none`.
///   • A header is a plain `UIView` with layout margins 14/16/8/16 and a `dynamicTypeHeadline`
///     label in `.label`; a titleless section returns `.leastNormalMagnitude`, and so does every
///     footer, "because we do not want that spacing".
///   • Changes are applied inside `beginUpdates()` / `endUpdates()`; sections are inserted and
///     deleted as sections, and a row that changes section is a `moveRow`, explicitly NOT a
///     delete-plus-insert, because that "results in a weird animation".
///   • `rowHeight = .automaticDimension`, `estimatedRowHeight = 60` (ours is 80 — our row is taller).
///   • They set no `estimatedSectionHeaderHeight` and no `sectionHeaderTopPadding`. Do not add
///     either "to make the header size properly"; a grouped table self-sizes a header from its own
///     constraints, and an estimate here changes the spacing they do not have.
///
/// ⛔ THE PIN ANIMATION IS NOT AN ANIMATION ANYBODY WROTE — owner's question, 2026-09-05, asking for
/// their pin/unpin movement to the frame. Read out of `applyRowChanges`: there is no spring, no
/// duration, no curve, no `UIView.animate`, no `CATransaction`. They pass
/// `UITableView.RowAnimation.automatic` and let UIKit run its stock row animation. What makes it
/// feel like theirs is three decisions, all of them in `apply(state:animated:)` and
/// `ChatListRowChanges.between`, and all three were wrong here before that date:
///   1. cross-section move = `moveRow`; same-section move = delete + insert.
///   2. the transaction is opened only when something needs it.
///   3. nothing runs after the transaction. The `reloadSections` that used to follow it fired on
///      every pin and cut the flight in half.
/// Do not "improve" this with a custom animator. The reference's answer is that there isn't one.
///
/// ⚠️ BUILT BESIDE THE SwiftUI LIST, NOT IN PLACE OF IT YET. This file is the table, its data
/// source, the swipe set, the context menu and the headings; multi-select, the search section, the
/// empty and skeleton states and the story-ring tap still live on the SwiftUI screen and have to be
/// carried over one at a time, each verified on his phone. Swapping the whole screen in one commit
/// is how this file's own history says the chat list gets broken.
enum ChatListSection: Int, CaseIterable {
    case pinned, unpinned, people

    /// Nil means the header draws nothing and collapses — their rule for a section with no title,
    /// which is what a list with nothing pinned needs.
    ///
    /// ⛔ THEIR RULE, READ FROM `CLVRenderState.makeSection`, AND IT IS NOT SYMMETRICAL. One test
    /// turns the headings on for the whole list — `hasSectionTitles` is `!pinnedThreadUniqueIds
    /// .isEmpty`, nothing else — and each section then has to be non-empty on its own account:
    ///
    ///     pinned title    = hasSectionTitles && !pinned.isEmpty     → pinned.isEmpty == false
    ///     unpinned title  = hasSectionTitles && !unpinned.isEmpty   → both non-empty
    ///
    /// ⚠️ OURS REQUIRED BOTH HALVES FILLED FOR BOTH HEADINGS, which is the same answer everywhere
    /// except one case: a list where EVERY chat is pinned. Theirs says "Pinned" over it; ours said
    /// nothing, so the act of pinning the last unpinned chat silently removed a heading that had
    /// just appeared. Pinning is what turns the headings on, and it does not turn them back off.
    func title(pinnedCount: Int, unpinnedCount: Int, peopleCount: Int) -> String? {
        switch self {
        // ⛔ "OTHER PEOPLE" IS NOT PART OF THEIR RULE AND MUST NOT BE FOLDED INTO IT. It is ours,
        // from his 2026-09-02 order: people you have never chatted with, under the chats, only while
        // searching. Its heading depends on nothing but its own emptiness — a search that finds a
        // stranger and no pinned chat still has to say what the stranger is.
        case .people:
            return peopleCount > 0 ? "Other people" : nil
        case .pinned:
            return pinnedCount > 0 ? "Pinned" : nil
        case .unpinned:
            return pinnedCount > 0 && unpinnedCount > 0 ? "Chats" : nil
        }
    }
}

/// One frozen answer to "what does the list look like right now".
///
/// ⚠️ A VALUE, AND THAT IS THE POINT. The diff below compares the previous render state with the new
/// one; if either could change under it the index paths it produces would describe a list that no
/// longer exists, which is the classic "attempt to delete row that no longer exists" crash.
/// THE DOORS AT THE TOP OF THE LIST (owner 2026-11-24, both apps): Archive and Message Requests
/// left the "..." menu, and each has its own row at the very top of the chat list whenever it holds
/// something. Synthetic rows like Activity: no swipe, no Select circle, no long-press menu; a tap
/// opens the page. Their ids never count as pinned chats for the headings.
struct ChatListDoor: Equatable {
    enum Kind: String { case archive, requests }
    let kind: Kind
    /// Chats behind the door.
    let count: Int
    /// The second line: the requests' senders, or the archived chats' names (newest first), ", "-joined.
    var names: String = ""
    /// Archive only: how many archived chats have unread messages (its grey badge; 0 = no badge).
    var unreadChats: Int = 0
    var id: String { "door.\(kind.rawValue)" }
    static func isDoor(_ id: String) -> Bool { id.hasPrefix("door.") }
    static let archiveId = "door.archive"
}

struct ChatListRenderState: Equatable {
    /// Pinned rows that are really pinned, for the headings: the doors sit at the top of this
    /// section but are not pins, so they never turn the "Pinned" heading on.
    var titlePinnedCount: Int { pinned.reduce(0) { $0 + (ChatListDoor.isDoor($1) ? 0 : 1) } }
    var pinned: [String] = []
    var unpinned: [String] = []
    /// Uids of people found by the search who are not already a chat above — his "Other people".
    ///
    /// ⚠️ THEY GO THROUGH THE SAME DIFF AS THE CHATS, deliberately, rather than being reloaded as a
    /// block whenever the query changes. A uid and a conversation id can never collide (a conv id is
    /// built from BOTH uids), so one id space covers all three sections and a stranger appearing or
    /// leaving the results animates like any other row instead of the section blinking.
    var people: [String] = []

    /// ⛔ THE ONLY WAY THIS VALUE SHOULD BE BUILT, BECAUSE A REPEATED ID IS A GUARANTEED CRASH.
    ///
    /// `indexPath(of:)` returns the FIRST place it finds an id, and the diff collapses ids through a
    /// `Set` — but `numberOfRowsInSection` counts the raw array. So one id appearing twice makes the
    /// diff issue one operation for a row the data source counts twice, and `endUpdates` traps with
    /// "the number of rows contained in an existing section after the update must be equal to the
    /// number of rows contained in that section before the update, plus or minus the number
    /// inserted or deleted".
    ///
    /// ⚠️ IT IS NOT A THEORETICAL INPUT. Two reach it: the search can merge people out of a prefix
    /// query and a handle lookup and hand the same uid twice, and the screen classifies a chat as
    /// pinned or unpinned from a document that can say both across two snapshots. The old comment
    /// here reasoned that "a uid and a conversation id can never collide", which is true and is not
    /// the case that bites — the collision is an id with ITSELF.
    ///
    /// Deduping in the order the sections are searched keeps the first occurrence, which is the one
    /// `indexPath(of:)` would have returned anyway.
    static func make(pinned: [String], unpinned: [String], people: [String]) -> ChatListRenderState {
        var seen = Set<String>()
        func unique(_ ids: [String]) -> [String] { ids.filter { seen.insert($0).inserted } }
        return ChatListRenderState(pinned: unique(pinned),
                                   unpinned: unique(unpinned),
                                   people: unique(people))
    }

    func ids(in section: ChatListSection) -> [String] {
        switch section {
        case .pinned:   return pinned
        case .unpinned: return unpinned
        case .people:   return people
        }
    }

    var isEmpty: Bool { pinned.isEmpty && unpinned.isEmpty && people.isEmpty }

    func indexPath(of id: String) -> IndexPath? {
        if let r = pinned.firstIndex(of: id) {
            return IndexPath(row: r, section: ChatListSection.pinned.rawValue)
        }
        if let r = unpinned.firstIndex(of: id) {
            return IndexPath(row: r, section: ChatListSection.unpinned.rawValue)
        }
        if let r = people.firstIndex(of: id) {
            return IndexPath(row: r, section: ChatListSection.people.rawValue)
        }
        return nil
    }

    /// 2026-09-24 audit: every id's index path, built once. `indexPath(of:)` is a linear scan, and
    /// the diff and the content refresh called it once per id, which is quadratic on the main thread
    /// on every snapshot for a long chat list. Same answer as `indexPath(of:)`: the first place an
    /// id appears, searched pinned, unpinned, people.
    func pathIndex() -> [String: IndexPath] {
        var out: [String: IndexPath] = [:]
        out.reserveCapacity(pinned.count + unpinned.count + people.count)
        for section in ChatListSection.allCases {
            for (row, id) in ids(in: section).enumerated() where out[id] == nil {
                out[id] = IndexPath(row: row, section: section.rawValue)
            }
        }
        return out
    }

    /// Which sections currently carry a heading. Used to decide whether the headers have to be
    /// re-synced when the pinned set empties or fills.
    func titledSections() -> Set<Int> {
        var out: Set<Int> = []
        for s in ChatListSection.allCases where s.title(pinnedCount: titlePinnedCount,
                                                        unpinnedCount: unpinned.count,
                                                        peopleCount: people.count) != nil {
            out.insert(s.rawValue)
        }
        return out
    }
}

/// The one operation the whole rewrite exists for.
///
/// Their `applyRowChanges` walks a diff and emits deletes, inserts and moves. This is the same shape
/// reduced to what our list can produce: our two sections always both exist as far as the table is
/// concerned (an empty one draws no header and no rows), so there are no section inserts or deletes
/// to make — only row deletes, inserts and, crucially, moves ACROSS sections.
struct ChatListRowChanges {
    var deletes: [IndexPath] = []
    var inserts: [IndexPath] = []
    var moves: [(from: IndexPath, to: IndexPath)] = []
    /// ⚠️ A ROW THAT IS LEAVING THE LIST, AS OPPOSED TO ONE THAT IS ONLY BEING RE-ORDERED, and the
    /// two are not distinguishable from `deletes` — audit, 2026-09-11. A same-section re-sort is
    /// expressed as a delete plus an insert (see the long note in `between`), so `deletes` is
    /// non-empty on EVERY incoming message, and code that read it as "something is being removed"
    /// was firing on the most ordinary event this list has.
    var removesRows: Bool = false

    var isEmpty: Bool { deletes.isEmpty && inserts.isEmpty && moves.isEmpty }

    /// ⚠️ MOVES ARE EXPRESSED AGAINST THE OLD LIST FOR `from` AND THE NEW LIST FOR `to`, which is
    /// exactly what `moveRow(at:to:)` wants and is the single easiest thing to get wrong here. A
    /// delete's index path is the OLD list's; an insert's is the NEW list's. UIKit applies deletes
    /// first, then inserts, then moves, all against that split — so nothing here may be renumbered.
    static func between(_ old: ChatListRenderState, _ new: ChatListRenderState) -> ChatListRowChanges {
        var out = ChatListRowChanges()
        let oldIds = Set(old.pinned + old.unpinned + old.people)
        let newIds = Set(new.pinned + new.unpinned + new.people)
        // 2026-09-24 audit: looked up once, not scanned per id. See `pathIndex`.
        let oldAt = old.pathIndex(), newAt = new.pathIndex()

        for id in oldIds.subtracting(newIds) {
            if let p = oldAt[id] { out.deletes.append(p); out.removesRows = true }
        }
        for id in newIds.subtracting(oldIds) {
            if let p = newAt[id] { out.inserts.append(p) }
        }
        // Survivors: a move is reported only when the row actually lands somewhere else. Reporting
        // a move to the same place is legal and wasteful, and on a list that re-sorts on every
        // message it would be most of the list every time.
        //
        // ⛔ AND THEN THE SPLIT THIS FILE GOT WRONG. Their own words, from `applyRowChanges`:
        //
        //     if we're moving within the same section, we perform moves using a "delete" and
        //     "insert" rather than a "move". This ensures that moved items are also reloaded. This
        //     is how UICollectionView performs reloads internally. We can't do this when changing
        //     sections, because it results in a weird animation. This should generally be safe,
        //     because you'll only move between sections when pinning / unpinning which doesn't
        //     require the moved item to be reloaded.
        //
        // So the two kinds of movement this list produces are not one operation:
        //
        //   • ACROSS sections — pin and unpin, and nothing else. `moveRow`, because a delete plus an
        //     insert across a section boundary is the "weird animation" their comment names, and
        //     the flight between the two lists is the whole reason this file exists.
        //   • WITHIN a section — a new message re-sorting the inbox. Delete plus insert, because
        //     that REDRAWS the row as it travels. A `moveRow` carries the cell it already has, so
        //     the row that just moved to the top because of a new message would arrive still
        //     showing the old preview, the old timestamp and the old unread count, and would only
        //     correct itself on the next unrelated reload.
        //
        // Ours emitted `moveRow` for both, which is why the pin flight was right and every ordinary
        // re-sort landed stale.
        // ⛔ A ROW THAT ONLY SHIFTED INDEX IS NOT A CHANGE, AND THIS IS THE PIN BUG — his fifth
        // report, 2026-09-09, and the first one diagnosed by reading their diff rather than their
        // table calls.
        //
        // ⚠️ WHAT THIS USED TO DO. Every surviving id whose index path was not identical became an
        // operation. Pin the third of eight chats and the five rows BELOW it each shift up one, so
        // each one was deleted and re-inserted — five fades out and five fades back in, playing
        // over the top of the one row that is actually flying. Pin something near the bottom of a
        // long list and nearly everything on screen flickers. That is "several bugs, especially the
        // animation and transition"; it is not a timing problem and no animation constant would
        // have touched it.
        //
        // ⛔ THEIRS EMITS NOTHING FOR THOSE ROWS. Their diff computes the MINIMAL set of moves over
        // the ids present in both lists: it filters both sides down to the survivors and then only
        // names a row that genuinely changed its ORDER relative to the others. On a pin the
        // unpinned survivors are already in the same relative order, so their whole transaction is
        // one delete and one insert, which their pin special case then collapses into a single
        // cross-section `moveRow`. One operation, not eleven.
        //
        // The minimal set is the complement of the longest run of survivors that is already in the
        // right order. Walk the new order, look each id up in the old order, and take the longest
        // increasing run of those old positions: everything in that run is already sorted with
        // respect to everything else in it and needs no operation. Every survivor outside it moved.
        for id in oldIds.intersection(newIds) {
            guard let from = oldAt[id], let to = newAt[id] else { continue }
            // A pin or unpin, and nothing else. Always a `moveRow` — see the note above.
            if from.section != to.section { out.moves.append((from: from, to: to)) }
        }
        // Same-section reordering, section by section, over the survivors alone.
        for section in ChatListSection.allCases {
            let survivors = new.ids(in: section).filter {
                oldIds.contains($0) && oldAt[$0]?.section == section.rawValue
            }
            guard survivors.count > 1 else { continue }
            let oldPos = Dictionary(uniqueKeysWithValues:
                old.ids(in: section).enumerated().map { ($0.element, $0.offset) })
            let positions = survivors.compactMap { oldPos[$0] }
            guard positions.count == survivors.count else { continue }
            let stay = Set(Self.longestIncreasingRun(positions))
            for (i, p) in positions.enumerated() where !stay.contains(p) {
                let id = survivors[i]
                guard let from = oldAt[id], let to = newAt[id] else { continue }
                out.deletes.append(from)
                out.inserts.append(to)
            }
        }
        return out
    }

    /// The longest subsequence of `values` that is already increasing — the rows that may stay put.
    ///
    /// Patience sorting, so it is n log n rather than the quadratic table a longest-common-
    /// subsequence would build. A chat list is small, but this runs on every message that re-sorts
    /// it, which is the one place in this file that is genuinely hot.
    static func longestIncreasingRun(_ values: [Int]) -> [Int] {
        guard !values.isEmpty else { return [] }
        var tailIndex: [Int] = []          // index into `values` of each pile's smallest tail
        var previous = [Int](repeating: -1, count: values.count)
        for i in 0..<values.count {
            var lo = 0, hi = tailIndex.count
            while lo < hi {
                let mid = (lo + hi) / 2
                if values[tailIndex[mid]] < values[i] { lo = mid + 1 } else { hi = mid }
            }
            if lo > 0 { previous[i] = tailIndex[lo - 1] }
            if lo == tailIndex.count { tailIndex.append(i) } else { tailIndex[lo] = i }
        }
        var out: [Int] = []
        var k = tailIndex.last ?? -1
        while k >= 0 { out.append(values[k]); k = previous[k] }
        return out.reversed()
    }
}

/// Everything one chat row draws from, as a single comparable value.
///
/// ⛔ THIS EXISTS BECAUSE THE TABLE HAD NO `.update` PATH AT ALL, and that was the largest defect in
/// the port. `ChatListRowChanges` can only see ORDER: it compares id sets and index paths, so a
/// conversation whose CONTENT changed while its POSITION did not produced an empty diff and `apply`
/// returned without issuing a single UIKit call. The cell's `UIHostingConfiguration` holds a
/// `ChatRow` VALUE captured at `cellForRowAt` time and nothing observes it, so the row simply froze.
///
/// ⚠️ WHAT THAT ACTUALLY BROKE, none of which involves moving a row:
///   • a new message in the chat that is ALREADY at the top of its section — old preview, old time,
///     old unread count, because a row at index 0 never travels;
///   • "typing…" never appearing, and worse, never clearing once shown;
///   • the unread badge not clearing when you read a chat and came back (reading does not re-sort);
///   • "Draft: …" never appearing;
///   • the delivery tick never going from one to two.
/// The row only ever repaired itself by being scrolled off and back, or by some unrelated re-sort.
///
/// Theirs solves this with a fourth row-change kind whose handler is `updateCellContent(at:for:)`:
/// take the LIVE cell and re-configure it in place, deliberately not `reloadRows`, "to avoid what
/// can be a disruptive re-layout of the chat list". `refreshVisibleContent` is that, and this value
/// is how it knows which rows actually changed — the same fields `ChatRow.==` compares, so the test
/// here and the row's own skip-rebuild test can never disagree.
struct ChatRowContent: Equatable {
    var conv: Conversation
    var onCall: Bool
    var storySeen: [Bool]
    var draft: String
    var voiceDraftSecs: Double
    var voiceUnplayed: Bool
}

/// The table itself.
///
/// ⚠️ `UIViewControllerRepresentable`, not `UIViewRepresentable`. A bare view has nowhere to put the
/// swipe actions' owning controller or the context-menu previews that still have to be carried over,
/// and a controller is also what lets the table participate in the navigation stack's safe area the
/// way the SwiftUI list does.
struct ChatListTable: UIViewControllerRepresentable {
    /// Rows to draw, already filtered and sorted by the caller — this view decides nothing about
    /// which chats are here or in what order, only how the change from the last set is animated.
    var pinned: [Conversation]
    var unpinned: [Conversation]
    /// Strangers the search turned up. Empty whenever the search field is, which is what makes the
    /// third section disappear without anybody deciding it should.
    var people: [UserProfile]
    var me: String
    var dark: Bool
    var onOpen: (Conversation) -> Void
    var onOpenPerson: (UserProfile) -> Void
    /// The stranger row itself, still built by the screen. It is one `AnyView` per visible search
    /// result and no more — this section is only ever a handful of rows and only while typing — and
    /// it keeps `newPersonRow` as the single place that row is described, privacy rules included.
    var personRow: (UserProfile) -> AnyView
    var onStoryTap: (Conversation) -> Void
    var storySeen: (Conversation) -> [Bool]

    /// ⛔ THE ROW'S LOCAL CONTEXT, AND IT IS NOT OPTIONAL DECORATION. `ChatRow` takes four values
    /// that live nowhere near the conversation document — a call running right now, an unsent text
    /// draft, a parked voice recording, and whether the newest incoming note has been heard. The
    /// screen reads them from four different singletons per row.
    ///
    /// ⚠️ THE FIRST VERSION OF THIS FILE BUILT `ChatRow` WITHOUT THEM, which would have shipped a
    /// list with no "Draft:" line, no green "Active call" row and no accent mic — three things he
    /// asked for by name — while looking, in a screenshot of a quiet list, completely correct.
    var onCall: (Conversation) -> Bool
    var draft: (Conversation) -> String
    var voiceDraftSecs: (Conversation) -> Double
    var voiceUnplayed: (Conversation) -> Bool

    /// Select mode. `selecting` drives the table's own editing state; `selection` is the same set
    /// the SwiftUI toolbar reads, so the two cannot disagree about what is ticked.
    ///
    /// ⚠️ THE CIRCLES ARE UIKit'S OWN. `allowsMultipleSelectionDuringEditing` plus `setEditing` is
    /// what the SwiftUI `List(selection:)` was asking the same UIKit for underneath — the difference
    /// is that the indent and the circle slide in on UIKit's clock now instead of on a SwiftUI
    /// animation wrapped around a state flag.
    var selecting: Bool
    @Binding var selection: Set<String>

    /// ⛔ THEIR SWIPE SET, IN THEIR ORDER — `ThreadContextualActionProvider`, read from source:
    /// leading is read-state then pin-state, trailing is archive, delete, mute. Ours had pin alone
    /// on the leading edge and archive/mute/delete trailing, so two of the three were in a different
    /// place and one was missing entirely.
    var onToggleRead: (Conversation) -> Void
    var onTogglePin: (Conversation) -> Void
    var onArchive: (Conversation) -> Void
    var onDelete: (Conversation) -> Void
    var onMute: (Conversation) -> Void
    /// The long-press menu's rows, as the SwiftUI screen already builds them, plus the peek it shows
    /// above them. Handed over as makers rather than as views so the table can build a real
    /// `UIContextMenuConfiguration` — which is what gives the peek its lift and its own dismissal.
    /// ⚠️ `UIMenuElement`, NOT `UIAction`. The mute entry is a SUBMENU — his five timed choices —
    /// and a `UIMenu` is not a `UIAction`, so an array of actions cannot express the menu the screen
    /// already has. Typing it as the element protocol is what lets the nested one through.
    var menuActions: (Conversation) -> [UIMenuElement]
    var peek: (Conversation) -> UIViewController
    /// 2026-09-24 fix-all #6: the last chat row came on screen, so the screen can ask the repository
    /// for the next page of older chats. Fires per display of that row; the repository ignores
    /// repeats while a page is on its way.
    var onReachEnd: () -> Void = {}
    /// 2026-09-24 feature-audit: older chats are on their way; the end of the list shows a spinner.
    var loadingMore: Bool = false
    /// Is a chat pushed over this list? Its true → false edge clears any grey row (2026-10-06).
    var chatOpen: Bool = false
    /// The Activity row (owner 2026-11-09, fariin-activity/SPEC.md): nil hides it. A synthetic row
    /// in the unpinned section, placed among the chats by the time of its latest event.
    var activity: ActivitySummary? = nil
    var onOpenActivity: () -> Void = {}
    /// Archive and Message Requests at the very top (owner 2026-11-24); only the ones holding something.
    var doors: [ChatListDoor] = []
    var onOpenDoor: (ChatListDoor.Kind) -> Void = { _ in }
    /// Archived Chats row hidden on this phone (owner 2026-11-29): swipe left on it hides it, a
    /// pull down past the top of the list brings it back.
    var archiveDoorHidden: Bool = false
    /// Could the Archived Chats row show on this list at all (All Chats, no tab, no menu filter, no
    /// search, something archived)? A pull anywhere else would clear the hidden flag with nothing
    /// to see, and the row would turn up later on All Chats unasked (deep check 2026-11-29).
    var archiveDoorCanShow: Bool = true
    var onHideArchiveDoor: () -> Void = {}
    var onShowArchiveDoor: () -> Void = {}
    /// Pinned on this phone (owner 2026-11-09): the row then heads the Pinned section.
    var activityPinned: Bool = false
    var onToggleActivityPin: () -> Void = {}
    /// The card at the top of the list (owner 2026-11-13, `ChatListCards.swift`); nil = none.
    var topCard: ChatCard? = nil
    /// ⛔ THE PLUS FOLDER TABS' ROOM, GIVEN THE SAME WAY AS THE VOICE BAR'S (owner 2026-11-20: the
    /// tabs drawn over "Pinned" at rest, and rows readable between the pills when scrolled). The
    /// tabs are a SwiftUI `safeAreaInset` above this table, and the table ignores the container's
    /// top safe area, so it never made room for them. Their slot height goes in as
    /// `additionalSafeAreaInsets.top`; 0 when there are no tabs.
    var folderBarHeight: CGFloat = 0
    /// What the list is narrowed to (the folder tab and the menu filter). When it changes, the rows
    /// cross-fade to the new list instead of flying (owner 2026-11-20, tabs redesign).
    var listKey: String = ""
    /// ⛔ THE VOICE BAR'S ROOM IS GIVEN HERE, EXPLICITLY — owner, 2026-09-29, the THIRD report of the
    /// playing-note bar over "Pinned". The page mounts this table with
    /// `.ignoresSafeArea(.container, edges: [.top, .bottom])` (rows run under the header's soft
    /// blur), and ignoring the container safe area ignores the bar's `safeAreaInset` too: the table
    /// was never told the bar exists, so it made no room at all. The two earlier fixes (803's 1s
    /// window, then `efd560c9`'s offset pin) both reacted to an inset change that never arrived.
    /// ⛔ NOT OBSERVED HERE ANY MORE (perf audit 2026-11-11, M3). This used to be an `@ObservedObject`
    /// of the whole player, only to read `barVisible`; the player publishes `progress` twenty times
    /// a second, so a playing note ran this table's full update (diff, nav chrome, every visible
    /// row's content) twenty times a second. The controller now listens to the player itself and
    /// moves the inset only when `barVisible` actually flips (`watchVoiceBar`); each update below
    /// re-checks it as well, which covers the bar's other input, the chat on screen.
    func makeUIViewController(context: Context) -> ChatListTableController {
        let vc = ChatListTableController()
        vc.host = context.coordinator
        return vc
    }

    func updateUIViewController(_ vc: ChatListTableController, context: Context) {
        context.coordinator.parent = self
        // ⚠️ SELECT MODE IS SET BEFORE THE ROWS, and the order is not arbitrary. Entering Select
        // changes every row's indent; doing that in the same pass as an insert or a delete, but
        // after it, means UIKit animates the indent from a layout that the row change has already
        // invalidated. The editing state settles first, then the diff runs against it.
        vc.setTint(UIColor(Theme.defaultBubble(dark)))
        vc.setLoadingMore(loadingMore)   // 2026-09-24 feature-audit
        vc.syncVoiceBarInset()   // M3: read, not observed; see the note on the removed `voiceBar`
        vc.setFolderBarInset(folderBarHeight)
        vc.setSelecting(selecting)
        // The search bar's cancel button is re-checked on every render as well as every layout
        // pass: SwiftUI re-installs its search controller freely (cancelling a search is enough),
        // and a guarded comparison costs nothing. See `reassertNavChrome`.
        vc.reassertNavChrome()
        vc.setSearching(context.environment.isSearching)   // the footer hold while search opens/closes
        let refilter = vc.noteListKey(listKey)
        vc.apply(state: .make(pinned: pinnedIds(),
                              unpinned: unpinnedIds(),
                              people: people.map(\.id)),
                 animated: !refilter)
        // ⛔ THE TICKS ARE PUT BACK **AFTER** THE DIFF, AND THE ORDER IS A BUG FIX. A same-section
        // move is a delete plus an insert (their rule — see `ChatListRowChanges.between`), and a
        // table does NOT carry a row's selection through one: the row that comes back is a new row
        // at a new index path with no tick. So a chat you had ticked in Select mode lost its tick
        // the moment a message arrived and re-sorted the list, while `selection` still counted it —
        // the toolbar would say "2 Selected" over one visible tick. Syncing after the transaction
        // restores it from the id, which is the only thing that survives a re-sort.
        vc.syncTicks(selected: selection)
        vc.setChatOpen(chatOpen)
        // Not in Select mode or while searching (owner 2026-11-13).
        vc.setTopCard(selecting || context.environment.isSearching ? nil : topCard, dark: dark)
        // A folder switch: the new folder goes to its own scroll place, after its rows and its card.
        vc.settleListSwitch()
        // ⛔ THE `.update` CASE MOVED INSIDE `apply`, AND THE CALL THAT USED TO BE HERE IS GONE.
        //
        // ⚠️ THIS LINE WAS THE LAST PIECE OF HIS PIN REPORT. It ran after EVERY apply, including
        // the ones carrying a pin, so on every pin the app reached into the live cells and assigned
        // each one a fresh `UIHostingConfiguration` while the rows were still in flight — a SwiftUI
        // layout pass landing on top of a UIKit animation. The same shape as the `reloadSections`
        // that was removed on 2026-09-05, quiet enough to survive that pass.
        //
        // Theirs never does this when the transaction moved anything: `useFallBackUpdateMechanism`
        // sends updated rows to `reloadRows` INSIDE the block and the in-place path is taken only
        // when nothing structural happened. `apply` now makes that choice, which is also the only
        // place that knows whether the diff was structural.
    }

    /// The pinned ids, with a pinned Activity row at the top (below a call that is running, which
    /// outranks everything).
    private func pinnedIds() -> [String] {
        var ids = pinned.map(\.id)
        if activity != nil, activityPinned {
            let i = pinned.firstIndex { !onCall($0) } ?? pinned.count
            ids.insert(ActivityStore.rowId, at: i)
        }
        return doors.map(\.id) + ids   // the doors head the whole list
    }

    /// The unpinned ids, with the Activity row slotted in before the first chat older than it
    /// (never above a call that is running, which outranks everything).
    private func unpinnedIds() -> [String] {
        var ids = unpinned.map(\.id)
        guard let a = activity, !activityPinned else { return ids }
        let i = unpinned.firstIndex { !onCall($0) && $0.listSortDate(me) < a.lastAtMillis } ?? unpinned.count
        ids.insert(ActivityStore.rowId, at: i)
        return ids
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator {
        /// Replaced on every SwiftUI pass; the id lookup below is rebuilt from it on first use.
        var parent: ChatListTable { didSet { byId = nil } }
        init(_ parent: ChatListTable) { self.parent = parent }

        /// S9 (perf audit 2026-11-11): rows by id, built once per `parent`. `conversation(_:)` used
        /// to scan pinned then unpinned for every dequeued cell and every visible row on every
        /// update, so a cell deep in a long list cost a walk of the whole list.
        private var byId: [String: Conversation]?
        func rowsById() -> [String: Conversation] {
            if let m = byId { return m }
            var m = [String: Conversation](minimumCapacity: parent.pinned.count + parent.unpinned.count)
            // Pinned wins a duplicate, the order the old scan gave.
            for conv in parent.pinned where m[conv.id] == nil { m[conv.id] = conv }
            for conv in parent.unpinned where m[conv.id] == nil { m[conv.id] = conv }
            byId = m
            return m
        }

        /// Rows by id, so the data source can hand a cell its conversation without searching two
        /// arrays for every visible row on every pass.
        func conversation(_ id: String) -> Conversation? { rowsById()[id] }

        func person(_ id: String) -> UserProfile? {
            parent.people.first { $0.id == id }
        }

        /// Everything the row draws from, read fresh off the screen's stores. The four closures are
        /// the only way this table can see a draft, a live call, an unheard note or a story ring.
        func content(for conv: Conversation) -> ChatRowContent {
            // D5 (owner 2026-11-12): a private chat's preview, time and unread from the phone's own
            // database when it has the newest message (`ConversationsRepository.shown`).
            var shown = ConversationsRepository.shared.shown(conv, me: parent.me)
            // A group or channel photo still uploading from this phone is drawn at once (the row
            // would show the old picture until the write landed). Read here, once per row build,
            // so no row observes the store itself; the controller refreshes on its change.
            if shown.isGroup {
                let id = shown.id, fallback = shown.avatarUrl
                shown.avatarUrl = MainActor.assumeIsolated {
                    PendingGroupPhoto.shared.url(for: id, fallback: fallback)
                }
            }
            return ChatRowContent(conv: shown,
                           onCall: parent.onCall(conv),
                           storySeen: parent.storySeen(conv),
                           draft: parent.draft(conv),
                           voiceDraftSecs: parent.voiceDraftSecs(conv),
                           voiceUnplayed: parent.voiceUnplayed(conv))
        }

        /// The one writer of the SwiftUI-side selection set. The table reports a tick, this puts it
        /// where the toolbar can count it.
        func setSelected(_ id: String, _ on: Bool) {
            if on { parent.selection.insert(id) } else { parent.selection.remove(id) }
        }
    }
}

/// The controller that owns the table. Deliberately thin: it holds the render state, applies a diff
/// to it, and vends cells.
/// ⛔ A FOOTER THAT GROWS TO KEEP THE CONTENT ONE PIXEL TALLER THAN THE SCREEN — owner, 2026-09-11,
/// fifth and sixth reports of the same jump, the last one as "this time no guess, deep research and
/// compare [the reference app]". This is theirs, and their own comment on it names his symptom:
///
///     A `tableFooterView` that always expands to fill available contentSize when the table view
///     contents otherwise wouldn't fill the space. … What this does in practice is to prevent a
///     glitch where the search bar would momentarily disappear and then animate back in with the
///     adjusted content insets. It also allows the user to swipe up to dismiss the search bar (if
///     the content height is too small, the search bar otherwise becomes un-hideable).
///
/// ⚠️ ONE PIXEL, NOT ONE POINT, AND THE SIZE IS THE WHOLE TRICK. `1 / displayScale` is the smallest
/// amount that makes the table scrollable at all, and — their words — it is far smaller than the
/// amount the adjusted inset can change by, so it cannot make a scroll indicator appear that should
/// not be there. A round point would be visible slack at the bottom of a short list.
///
/// ⚠️ RECOMPUTED ON BOTH EVENTS, because either one alone leaves a stale height: `layoutSubviews`
/// catches rows arriving and leaving, `adjustedContentInsetDidChange` catches the safe area and the
/// search field moving.
///
/// ⚠️ NOTHING ELSE MAY ASSIGN `tableFooterView`. Their own data source does, a few hundred lines
/// from this code, which leaves this view resizing an object no longer attached to the table — the
/// one bug in the mechanism, and it is free to avoid.
final class ChatListSelfSizingTable: UITableView {
    private let footer = UIView()

    /// ⛔ SET WHILE A PUSH OR POP IS IN FLIGHT — audit, 2026-09-11, and it is half of his "the list
    /// jumps when I come back from a chat".
    ///
    /// ⚠️ THIS VIEW RECOMPUTES FROM `frame` AND `adjustedContentInset`, AND BOTH MOVE EVERY FRAME OF
    /// A TRANSITION — the navigation bar changes height as the search row comes and goes, the tab
    /// bar slides back in, and the controller writes `contentInset.bottom` from
    /// `viewSafeAreaInsetsDidChange` as it does. So the footer was being reassigned, and
    /// `contentSize` moved with it, once per frame for the whole animation.
    ///
    /// A shrinking `contentSize` makes UIKit CLAMP `contentOffset`. That clamp is unanimated, it is
    /// not undone by anything, and nothing in this file saves an offset to restore — so the list
    /// simply arrives somewhere else. Holding the footer still for the length of the transition
    /// costs one recompute at the end and removes the whole class of jump.
    var suspendFooterUpdates = false {
        didSet {
            guard !suspendFooterUpdates, oldValue else { return }
            updateFooterHeight()
        }
    }

    /// 2026-09-24 feature-audit: THE LOADING-OLDER ROW. Older chats are on their way (a page asked
    /// for at the end of the list, or a search or filter fetching the whole list), so the end of the
    /// list says so instead of looking like it stopped. It lives INSIDE the footer this view already
    /// owns, because nothing else may assign `tableFooterView` (see above), and it is not a row, so
    /// it never enters the row diff or the pin transaction.
    static let loadingRowHeight: CGFloat = 56
    private let spinner = UIActivityIndicatorView(style: .medium)
    var showsLoadingRow = false {
        didSet {
            guard showsLoadingRow != oldValue else { return }
            if showsLoadingRow { spinner.startAnimating() } else { spinner.stopAnimating() }
            setNeedsLayout()   // `layoutSubviews` resizes the footer; nothing runs here directly
        }
    }

    override init(frame: CGRect, style: UITableView.Style) {
        super.init(frame: frame, style: style)
        spinner.hidesWhenStopped = true
        footer.addSubview(spinner)
        tableFooterView = footer
    }
    required init?(coder: NSCoder) { fatalError("ChatListSelfSizingTable is never built from a nib") }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateFooterHeight()
    }

    override func adjustedContentInsetDidChange() {
        let oldTop = lastInsetTop
        lastInsetTop = adjustedContentInset.top
        super.adjustedContentInsetDidChange()
        // ⛔ A LIST RESTING AT ITS TOP STAYS AT ITS TOP — owner, 2026-09-29, twice: the playing-note
        // bar drawn over the "Pinned" heading. The bar is a top inset; this view answered it by
        // moving the inset and leaving the offset, so the first rows slid under the bar.
        // ⚠️ NOT A TIME WINDOW ANY MORE. Build 803 corrected only within 1s of the bar changing, and
        // the bar usually appears when you LEAVE a chat: this list is off screen then and takes the
        // new inset when it comes back, later than that, so 803 still showed his screenshot. Any
        // inset change now keeps a list that was resting at its old top at its new top — except
        // while search opens or closes (`searchInFlight`), which UIKit corrects itself (correcting
        // it twice was build 736, see the warning on `ChatListCell`), and never under a finger.
        // ⛔ owner 2026-10-19, tap search -> list jumps under the bar: `searchInFlight` arrives with
        // SwiftUI's `isSearching`, one update AFTER the bar starts shrinking, so the first inset
        // change was pinned here AND corrected by UIKit (the build 736 double move). `searchLive`
        // asks the search controller itself, which is active from the first frame.
        if !searchInFlight, !(searchLive?() ?? false), abs(adjustedContentInset.top - oldTop) > 0.5,
           abs(contentOffset.y + oldTop) < 1, !isTracking, !isDecelerating {
            contentOffset.y = -adjustedContentInset.top
        }
        updateFooterHeight()
    }
    private var lastInsetTop: CGFloat = 0
    /// Search is opening or closing (the controller's `searchHold`): leave the offset to UIKit.
    var searchInFlight = false
    /// The search controller is active or its field has the keyboard, read live from UIKit.
    var searchLive: (() -> Bool)?

    private func updateFooterHeight() {
        // See `suspendFooterUpdates`: during a transition this would move `contentSize` on every
        // frame, and a shrinking content size clamps the scroll position.
        guard !suspendFooterUpdates else { return }
        // What the rows actually have to fill, once the bars and the bottom clearance are removed.
        var available = frame.inset(by: adjustedContentInset).height
            - (tableHeaderView?.frame.height ?? 0)
        for section in 0..<numberOfSections where available > 0 {
            available = max(0, available - rect(forSection: section).height)
        }
        let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : 2
        // 2026-09-24 feature-audit: room for the loading row under the last chat, and the spinner
        // centred in it. Placed before the guard below so a width change still re-centres it.
        spinner.center = CGPoint(x: bounds.width / 2, y: Self.loadingRowHeight / 2)
        let target = max(available, showsLoadingRow ? Self.loadingRowHeight : 0) + 1 / scale
        guard abs(footer.frame.height - target) > 0.01 else { return }
        footer.frame.size.height = target
        // Re-assigned rather than only resized: the table caches the footer's height and will not
        // re-read it otherwise. The guard above is what stops this re-entering `layoutSubviews`
        // for ever — the second pass computes the same target and returns.
        tableFooterView = footer
    }
}

final class ChatListTableController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    var host: ChatListTable.Coordinator?
    private(set) var state = ChatListRenderState()

    /// Their `hasEverAppeared`. The first apply has nothing to animate from; every apply after it
    /// animates, including one that finds the list empty. See `apply(state:animated:)`.
    private var hasEverApplied = false

    /// ⛔ RE-ENTRANCY GUARD. `apply` assigns `state` and then opens a transaction; entering it again
    /// from inside that transaction would advance the state twice and nest `beginUpdates`, whose
    /// inner index paths would be read against the OUTER transaction's pre-state — an inconsistent
    /// update, which is a crash. Nothing reaches it synchronously today: the only inward path is
    /// `cellForRowAt`, which reads four closures on the screen, and SwiftUI coalesces any
    /// invalidation those cause to the next runloop. This costs one Bool and removes the whole
    /// class, including the day somebody puts a publisher that fires on read behind one of them.
    private var isApplying = false

    /// What each row's cell was last configured with, by id. The input to the in-place refresh —
    /// see `refreshVisibleContent`. Pruned to the live id set on every apply so it cannot grow with
    /// every chat that has ever been on screen.
    private var configured: [String: ChatRowContent] = [:]
    /// Same idea, for the search's "other people" rows. See `refreshVisibleContent`. Pruned the
    /// same way as `configured`, against the live people ids.
    private var configuredPeople: [String: UserProfile] = [:]
    /// The theme the visible cells were built in. Not part of a row's content, and it changes all of
    /// them at once.
    private var configuredDark: Bool?
    /// What the Activity row's cell was last given (see `configureActivityCell`).
    private var configuredActivity: ActivitySummary?
    private var configuredDoors: [String: ChatListDoor] = [:]

    private func configureDoorCell(_ cell: ChatListCell, _ door: ChatListDoor) {
        let dark = host?.parent.dark ?? false
        configuredDoors[door.id] = door
        cell.contentConfiguration = UIHostingConfiguration { ChatListDoorRow(door: door, dark: dark) }
            .margins(.all, 0)
        cell.selectionStyle = .default
    }

    /// ⛔ ONE HEADER VIEW PER SECTION, KEPT, NOT REBUILT. Two reasons, and the second is the one that
    /// matters for the pin animation.
    ///
    /// A `viewForHeaderInSection` that returns a freshly allocated `UIView` allocates two labels and
    /// a container every time the table asks — which is on every update pass, not only on scroll.
    /// That is the cheap reason.
    ///
    /// The real reason is that a heading which appears when you pin your first chat has to change
    /// WITHOUT `reloadSections`, because a section reload lands on top of the row's flight and kills
    /// it. Holding the view means the text can simply be set on it inside the same transaction,
    /// which is the header's version of their `updateCellContent`: change what is on screen in
    /// place, never ask the table to rebuild the thing that is currently animating.
    private lazy var headerViews: [ChatListSection: ChatListSectionHeader] = [
        .pinned: ChatListSectionHeader(),
        .unpinned: ChatListSectionHeader(),
        .people: ChatListSectionHeader(),
    ]

    /// Their table, their style. See the file header for why `.grouped` rather than `.plain`.
    private lazy var tableView: UITableView = {
        // See `ChatListSelfSizingTable` — the footer is the reference app's own cure for the
        // search-field jump, and it only works from inside the table.
        let t = ChatListSelfSizingTable(frame: .zero, style: .grouped)
        t.separatorStyle = .none
        t.backgroundColor = .clear
        // ⚠️ THESE TWO NOW SPEAK ONLY FOR THE STRANGER ROWS. A chat row's height is answered
        // outright by `heightForRowAt` / `estimatedHeightForRowAt` (see "Row height" below, and his
        // 2026-09-05 report of cells overlapping while swiping through the list) — a delegate answer
        // wins over `rowHeight` in every case, so what is left here is the fallback the `.people`
        // section still self-sizes against.
        t.rowHeight = UITableView.automaticDimension
        t.estimatedRowHeight = 80          // our row: 56pt avatar + 12 above and below
        // ⛔ THE GREY UNDER EVERY ROW IS THE GROUPED STYLE'S, AND IT HAS TO BE TURNED OFF HERE TOO —
        // owner, 2026-09-02: "why is the chat list Chats card using grey, remove that". The SwiftUI
        // list needed `listRowBackground(.clear)` on every row for the same reason; a grouped table
        // paints each cell on `secondarySystemGroupedBackground` because that is the raised-card look
        // the style exists for. Cleared on the cell in `cellForRowAt`, and the table's own fill is
        // cleared here so the screen's background shows through both.
        t.backgroundView = nil
        // ⛔ 28pt OF CLEARANCE AT THE BOTTOM, HIS NUMBER, CARRIED OVER FROM THE LIST. Without it the
        // last rows sit UNDER the floating tab bar: its margins are transparent, so the row shows
        // through and the tap goes to the row rather than the pill.
        // The starting value; `viewSafeAreaInsetsDidChange` adds the home indicator to it once the
        // view has one, now that the table runs to the screen's edge.
        t.contentInset.bottom = Self.bottomClearance
        t.verticalScrollIndicatorInsets.bottom = Self.bottomClearance
        // ⛔ THE TICK IS THE CHAT COLOUR, NOT THE APP TINT — the same note the calls list carries.
        // The app's `.primary` tint draws a white check on a white disc, which is a tick you cannot
        // see. Set from `dark` in `updateUIViewController`, because the theme can change under it.
        // Select mode. UIKit draws the circles and the indent; see `setSelecting`.
        t.allowsMultipleSelectionDuringEditing = true
        t.allowsSelectionDuringEditing = true
        t.dataSource = self
        t.delegate = self
        t.register(ChatListCell.self, forCellReuseIdentifier: ChatListCell.reuseId)
        t.register(ChatListCell.self, forCellReuseIdentifier: ChatListCell.personReuseId)
        t.searchLive = { [weak self] in
            guard let sc = self?.searchHostItem()?.searchController else { return false }
            return sc.isActive || sc.searchBar.searchTextField.isFirstResponder
        }
        return t
    }()

    /// Enter or leave Select mode, and put the ticks where the SwiftUI side says they are.
    ///
    /// ⚠️ ANIMATED ONLY WHEN THE MODE ACTUALLY CHANGES. `updateUIViewController` runs on every
    /// SwiftUI pass — a keystroke in the search field, a new message on another chat — and calling
    /// `setEditing(_:animated: true)` with the value it already has restarts the indent animation
    /// from the start each time, which reads as the whole list twitching while you type.
    ///
    /// ⚠️ AND THE TICKS ARE PUSHED, NOT ONLY READ. A row that was selected before the list re-sorted
    /// keeps its tick because the selection set is by id; the table's own `indexPathsForSelectedRows`
    /// is by position and means nothing after a move.
    /// The Select-mode tick colour. Cheap to call on every pass — assigning the same `UIColor` is a
    /// comparison, and a changed one has to reach the table anyway when the theme flips.
    func setTint(_ color: UIColor) {
        guard tableView.tintColor != color else { return }
        tableView.tintColor = color
    }

    /// 2026-09-24 feature-audit: the loading-older row at the end of the list. See
    /// `ChatListSelfSizingTable.showsLoadingRow`.
    func setLoadingMore(_ on: Bool) {
        (tableView as? ChatListSelfSizingTable)?.showsLoadingRow = on
    }

    /// ⛔ SEARCH OPENING AND CLOSING IS A TRANSITION TOO — owner, 2026-09-25: "I tap search, then
    /// Cancel, and the chat list jumps down." Focusing the field hides the title and shrinks the
    /// bar; Cancel grows it back, animated. That moves `adjustedContentInset` every frame exactly
    /// as a pop does, and the footer was resizing (and so moving `contentSize`, and so clamping the
    /// offset) through all of it. Held for the whole search and for the bar's settle after Cancel,
    /// then replayed once. Not an offset correction: see the note above `ChatListCell`.
    private var searchHold = false {
        didSet { if searchHold != oldValue { holdFooterIfNeeded() } }
    }
    private var searchReleaseWork: DispatchWorkItem?

    /// The playing-note bar's slot, on top of whatever the bars already give (see
    /// `syncVoiceBarInset`). `additionalSafeAreaInsets` reaches the table's automatic
    /// `adjustedContentInset`, so the first row sits under the bar, not beneath it.
    func setVoiceBarInset(_ h: CGFloat) {
        // BOTTOM since 2026-11-15: the bar sits above the tab bar now (`voiceNoteBarSlot`), so the
        // last rows scroll clear of it.
        guard abs(additionalSafeAreaInsets.bottom - h) > 0.5 else { return }
        // On screen, the list makes room on the bar's own spring (`VoiceNoteBar.body`, 0.34 / 0.86)
        // instead of jumping, as `setFolderBarInset` does for the top; before it is on screen, at
        // once. Reduce Motion: at once too, the bar itself only fades then.
        guard view.window != nil, !UIAccessibility.isReduceMotionEnabled else {
            additionalSafeAreaInsets.bottom = h
            return
        }
        UIView.animate(withDuration: 0.34, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.additionalSafeAreaInsets.bottom = h
            self.view.layoutIfNeeded()
        }
    }

    /// The Plus folder tabs' slot (see `ChatListTable.folderBarHeight`). TOP, and nothing else
    /// writes `additionalSafeAreaInsets.top`. A list resting at its top stays at its new top
    /// through `ChatListSelfSizingTable.adjustedContentInsetDidChange`, as for any inset change.
    func setFolderBarInset(_ h: CGFloat) {
        guard abs(additionalSafeAreaInsets.top - h) > 0.5 else { return }
        // The tabs came or went: the page may write its own content scroll view again while SwiftUI
        // puts the bar in or takes it out. Checked again once that pass is done (`keepBarOnTable`).
        barReasserts = 0
        DispatchQueue.main.async { [weak self] in self?.keepBarOnTable() }
        // The tabs' room is part of the top inset, so the open-field top moves by the same amount.
        let delta = h - additionalSafeAreaInsets.top
        if let rest = restingTopInset { restingTopInset = rest + delta }
        // ⛔ A FOLDER JUST PUT BACK AT ITS OWN PLACE KEEPS IT (owner 2026-11-21, `scrollMemory`).
        // The tabs' panel holds the card on All Chats only, so it changes height one pass after a
        // switch; a scrolled list keeps its distance from the top by moving with the panel. A list
        // at its top is kept there by `ChatListSelfSizingTable.adjustedContentInsetDidChange`.
        let follow = CACurrentMediaTime() - listSettledAt < 0.6
            && tableView.contentOffset.y + tableView.adjustedContentInset.top > 0.5
            && !tableView.isTracking && !tableView.isDecelerating
        // On screen, the list moves with the tab bar's slide (Show/Hide Folder Tabs) instead of
        // jumping; before it is on screen, set at once.
        guard view.window != nil else {
            additionalSafeAreaInsets.top = h
            if follow { tableView.contentOffset.y -= delta }
            return
        }
        UIView.animate(withDuration: 0.32, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.additionalSafeAreaInsets.top = h
            if follow { self.tableView.contentOffset.y -= delta }
            self.view.layoutIfNeeded()
        }
    }

    /// How far past the open top a pull has to go to bring a hidden Archived Chats row back.
    private static let archivePullDistance: CGFloat = 70

    /// The last `ChatListTable.listKey`, nil before the first update.
    private var lastListKey: String?

    // ⛔ EVERY FOLDER KEEPS ITS OWN PLACE IN THE LIST — owner 2026-11-21: "I scroll down All Chats,
    // switch to another tab, and the new tab shows the All Chats scroll position." One table shows
    // every folder; a switch used to re-diff the new folder's rows INTO the old list as if it were
    // an edit, and nothing touched `contentOffset`, so the new folder opened wherever All Chats had
    // been left (clamped to its length). Now a switch is a new list: the outgoing folder's place is
    // written down by its key, the new rows are loaded plainly (`reloadData`, no cross-folder row
    // animation), and the incoming folder goes back to its own place, or its top if it was never
    // scrolled, all under the cross-fade's snapshot. Session only; a folder at its top keeps nothing.
    /// Distance below the resting top (see `restingTopInset`) per list key, for folders NOT on screen.
    private var scrollMemory: [String: CGFloat] = [:]
    /// A switch is waiting for `apply` to load the new folder's rows.
    private var listSwitchOwed = false
    /// When `settleListSwitch` last put a folder at its place (`CACurrentMediaTime`).
    private var listSettledAt: CFTimeInterval = 0
    /// The new rows are in; `settleListSwitch` still has to put the folder at its own place.
    private var listOffsetOwed = false
    /// The table's top inset with the search field open, as last seen with the list at its top. A
    /// scrolled list has folded the field away, so its current inset is smaller; "the top" of a
    /// folder is the open one. Nil until seen, and forgotten when the folder tabs come or go.
    private var restingTopInset: CGFloat?
    /// More than this between the open and the current inset is not the search field folding: the
    /// remembered value is stale and the current inset is used.
    private static let searchDrawerMax: CGFloat = 90

    /// The resting top as an inset: the open-field inset when it is believable, else the current one.
    private func restingTop() -> CGFloat {
        let top = tableView.adjustedContentInset.top
        guard let rest = restingTopInset, rest > top, rest - top <= Self.searchDrawerMax else { return top }
        return rest
    }

    /// Writes down the open-field inset while the list rests at its top. Cheap; called per scroll.
    private func noteRestingTop() {
        guard tableView.window != nil, !searchCoversList, !searchHold, !isInTransition,
              tableView.alpha >= 1 else { return }
        let top = tableView.adjustedContentInset.top
        guard abs(tableView.contentOffset.y + top) < 1 else { return }
        restingTopInset = max(restingTopInset ?? top, top)
    }

    /// A new folder or filter: lays a snapshot of the old rows over the table and fades it out while
    /// the new rows go in without row animation. True when the caller should apply unanimated.
    /// Not before the table is on screen. A flick still running is stopped first, so the place
    /// written down for the old folder is where it really is and the new rows are not deferred.
    func noteListKey(_ key: String) -> Bool {
        defer { lastListKey = key }
        guard let last = lastListKey, last != key else { return false }
        // A finger on the list: let go of it (the pan is cancelled), then stop any throw.
        if tableView.isDragging {
            tableView.panGestureRecognizer.isEnabled = false
            tableView.panGestureRecognizer.isEnabled = true
        }
        if tableView.isDecelerating || tableView.isDragging {
            tableView.setContentOffset(tableView.contentOffset, animated: false)
            ListAvatarVideos.shared.noteScrollEnded()
        }
        // ⛔ EVERY FOLDER OPENS AT ITS TOP NOW (owner 2026-11-29: "leave tab 2 scrolled down, go to
        // tab 1, come back: tab 2 must start fresh from the first chat"). Nothing is written down
        // for the folder being left, so `settleListSwitch` always finds no place and goes to the top.
        // (The 2026-11-21 per-folder memory is retired; the clean switch itself stays.)
        scrollMemory.removeAll()
        // ⛔ A FOLDED SEARCH FIELD STAYS FOLDED (owner 2026-11-29, two screen recordings: "scroll
        // down, tap tab 2: the header blur disappears and the Search bar appears"). The reference app
        // opens the new filter at its first chat with the field still away. The header band then
        // follows the new folder's own place, off at its top (owner 2026-11-30, `bandScrolled`).
        // So "its top" here is the folded top when the field was folded at the switch, and the
        // open top only when the list was resting open.
        listSwitchKeepsFieldFolded = restingTop() - tableView.adjustedContentInset.top > 0.5
        listSwitchOwed = true
        listOffsetOwed = false
        // ⛔ A SWITCH SEEN AT THE TOP IS A DIFF, NOT A CROSS-FADE (owner 2026-11-29: "switching tabs
        // must move like the reference app's filter switch"). Chats in both folders slide to their
        // new places, the others fade out and in, the headings ride the same transaction (`apply`).
        // Only when the list already rests at its top: a diff keeps `contentOffset`, and "every
        // folder opens at its top" means a scrolled list still takes the snapshot path below, which
        // jumps to the top under the fade. Reduce Motion keeps the cross-fade as well.
        listSwitchDiffs = listSwitchCanDiff()
        if listSwitchDiffs { return false }
        guard tableView.window != nil, !tableView.isDragging, !tableView.isDecelerating,
              let shot = tableView.snapshotView(afterScreenUpdates: false) else { return true }
        shot.frame = tableView.frame
        shot.isUserInteractionEnabled = false
        view.insertSubview(shot, aboveSubview: tableView)   // under the header band
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
                       animations: { shot.alpha = 0 },
                       completion: { _ in shot.removeFromSuperview() })
        return true
    }

    /// The switch now on its way to `apply` animates as a row diff (see `noteListKey`).
    private var listSwitchDiffs = false
    /// The search field was folded away when the switch began: the new folder opens at the folded
    /// top, field still away, header band off at that top (see `noteListKey`).
    private var listSwitchKeepsFieldFolded = false

    /// A switch may run as a row diff: on screen, nothing moving, at the open top, in front of him,
    /// no search over the list, and Reduce Motion off. Anything else takes the cross-fade.
    private func listSwitchCanDiff() -> Bool {
        guard hasEverApplied, tableView.window != nil, !UIAccessibility.isReduceMotionEnabled,
              !tableView.isDragging, !tableView.isDecelerating, !isInTransition,
              !searchCoversList, !searchHold,
              !ConversationsRepository.shared.catchingUp,
              UIApplication.shared.applicationState == .active else { return false }
        let top = tableView.adjustedContentInset.top
        return abs(tableView.contentOffset.y + top) < 1 && abs(restingTop() - top) < 0.5
    }

    /// The second half of a switch, once `apply` has loaded the new rows and the card has been
    /// set for them (`updateUIViewController` calls it last; a deferred apply's replay calls it
    /// too). The folder goes to its own place, clamped to its length, or its top; unanimated, the
    /// snapshot over the table is the motion.
    func settleListSwitch() {
        guard listOffsetOwed, !listSwitchOwed, let key = lastListKey else { return }
        listOffsetOwed = false
        let saved = scrollMemory.removeValue(forKey: key) ?? 0
        tableView.layoutIfNeeded()   // `contentSize` for the new rows
        let top = tableView.adjustedContentInset.top
        let keepFolded = listSwitchKeepsFieldFolded
        listSwitchKeepsFieldFolded = false
        // Folded at the switch: the folded top (the current, smaller inset) so the field stays away.
        let rest = keepFolded ? top : restingTop()
        let maxY = max(-top, tableView.contentSize.height + tableView.adjustedContentInset.bottom
                                - tableView.bounds.height)
        let y = saved > 0.5 ? max(-rest, min(-rest + saved, maxY)) : -rest
        tableView.setContentOffset(CGPoint(x: tableView.contentOffset.x, y: y), animated: false)
        listSettledAt = CACurrentMediaTime()
        topCardHeader.pin(tableView)
        updateHeaderBand()
        // The open-field top is reached by asking for it: the bar opens the field as the offset
        // comes into its range, the same as a pull. Should it not, the list would rest below a
        // gap; once the cross-fade is over, a list left beyond its top is put at its top.
        guard abs(rest - top) > 0.5 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.lastListKey == key, !self.listSwitchOwed, !self.listOffsetOwed,
                  !self.tableView.isTracking, !self.tableView.isDecelerating else { return }
            let now = self.tableView.adjustedContentInset.top
            if self.tableView.contentOffset.y + now < -0.5 {
                self.restingTopInset = nil
                self.tableView.setContentOffset(CGPoint(x: self.tableView.contentOffset.x, y: -now),
                                                animated: false)
            }
        }
    }

    /// M3: the bar's slot from the player's current answer. Cheap (a few comparisons), and a no-op
    /// unless the answer changed, so it is fine to run on every player tick.
    func syncVoiceBarInset() {
        // iOS 26.2+: the player is the tab bar's accessory and the system makes its own room.
        let floating = VoiceNotePlayer.shared.barVisible && !VoiceNoteBar.usesTabAccessory
        setVoiceBarInset(floating ? VoiceNoteBar.slotHeight : 0)
    }

    /// M3: the player's own change signal, heard by this controller and not by SwiftUI. It fires
    /// BEFORE the value moves (`objectWillChange`), so the read waits one main-queue turn. The main
    /// QUEUE, not the run loop: a run-loop hop waits for a scroll to end, and the bar would then
    /// arrive late over the first row.
    private var voiceBarWatch: AnyCancellable?
    private func watchVoiceBar() {
        voiceBarWatch = VoiceNotePlayer.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncVoiceBarInset() }
    }

    /// A group photo picked on this phone (or its stand-in leaving): heard once here, not by each
    /// row. `objectWillChange` fires before the value moves, so the refresh waits one main turn;
    /// `refreshVisibleContent` then redraws only the rows whose photo link changed.
    private var pendingPhotoWatch: AnyCancellable?
    private func watchPendingPhotos() {
        pendingPhotoWatch = PendingGroupPhoto.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshVisibleContent() }
    }

    func setSearching(_ on: Bool) {
        // A status-bar tap scrolls only when ONE visible scroll view has `scrollsToTop`: while the
        // search page is over this list, that one is the results table (2026-12-01).
        if tableView.scrollsToTop == on { tableView.scrollsToTop = !on }
        searchReleaseWork?.cancel()
        if on {
            searchHold = true
            if !searchCoversList { searchCoversList = true; setHeaderBandShown(false, animated: false) }
            return
        }
        guard searchHold || tableView.alpha < 1 else { return }
        // The band comes back with the list (only if the list is scrolled).
        if searchCoversList { searchCoversList = false; updateHeaderBand() }
        // The list comes back AT ONCE, fading in as the search page fades out (owner 2026-10-19:
        // "after X the chats appear late"; it waited the whole 0.5s hold first).
        revealAfterSearch()
        // The bar animates back after Cancel; let it land before the footer measures again, and
        // put a list that was at its top back there once the bar has settled.
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.searchHold = false
            if self.wasAtTopForSearch, !self.tableView.isTracking, !self.tableView.isDecelerating {
                self.tableView.contentOffset.y = -self.tableView.adjustedContentInset.top
            }
        }
        searchReleaseWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: w)
    }

    // ⛔ THE LIST IS COVERED IN THE SAME INSTANT THE FIELD TAKES FOCUS — owner 2026-10-19, fourth
    // report of "the chats jump up under the header and the keyboard comes before the search page".
    // The reference app's SearchDisplayController.activate puts its opaque page over the list in
    // the same pass that asks for the keyboard, before the bar collapses; the list's offset is never
    // touched. Ours waited for SwiftUI's `isSearching`, one update late, so the bar's collapse moved
    // the rows in plain sight first. Here, at `.editingDidBegin`, the table goes invisible at once
    // (the page underneath and the search page's own cover stand in for it), and it comes back
    // after the bar has settled on close, put back at its top if it was resting there.
    private var wasAtTopForSearch = false

    @objc private func searchFieldBegan() {
        wasAtTopForSearch = abs(tableView.contentOffset.y + tableView.adjustedContentInset.top) < 1
        DiagLog.add("SEARCH# begin atTop=\(wasAtTopForSearch) y=\(Int(tableView.contentOffset.y)) top=\(Int(tableView.adjustedContentInset.top))")
        tableView.alpha = 0
        searchCoversList = true
        setHeaderBandShown(false, animated: false)
    }

    private func revealAfterSearch() {
        guard tableView.alpha < 1 else { return }
        // No offset change here: the bar is still growing back. The settle step in `setSearching`
        // puts a list that was at its top back there once it has landed.
        DiagLog.add("SEARCH# end y=\(Int(tableView.contentOffset.y)) top=\(Int(tableView.adjustedContentInset.top))")
        UIView.animate(withDuration: 0.25) { self.tableView.alpha = 1 }
    }

    /// ⛔ THE MODE IS TRACKED HERE, NOT READ BACK OFF THE TABLE — audit, 2026-09-11. `isEditing` is
    /// true for a revealed SWIPE PLATTER as well as for Select mode (this file says so itself, where
    /// `apply` closes a stranded platter), so `guard tableView.isEditing != on` read a platter as
    /// "already in Select mode" and returned without doing anything: swipe a row open, long-press
    /// another, choose Select, and no circles and no indent ever appeared while the SwiftUI side
    /// believed the mode was on — taps then fell into the editing branch of `didSelectRowAt` and
    /// silently ticked rows nobody could see.
    private var isSelectMode = false

    func setSelecting(_ on: Bool) {
        guard isSelectMode != on else { selectingWasDeferred = nil; return }
        // 2026-09-24 audit: not while a row transaction is flying. `setEditing` animates every
        // row's indent, and starting it over a pin in flight is the same interruption `apply`
        // already refuses. Owed, and replayed by that transaction's completion block.
        guard !isAnimatingRows else { selectingWasDeferred = on; return }
        isSelectMode = on
        // An open platter has to go first, for the same reason: it holds the table in editing state,
        // and asking for Select on top of it is asking UIKit for two editing modes at once.
        if on, tableView.isEditing { tableView.setEditing(false, animated: false) }
        tableView.setEditing(on, animated: true)
    }

    /// Put the ticks where the SwiftUI side says they are.
    ///
    /// ⚠️ BY ID, NEVER BY POSITION. `indexPathsForSelectedRows` is a set of positions, and a
    /// position means nothing across a re-sort; the selection set is the truth and this is the one
    /// place it is written onto the table. Called after every diff — see `updateUIViewController`.
    func syncTicks(selected: Set<String>) {
        guard tableView.isEditing else { return }
        // ⚠️ AND NOT WHILE ROWS ARE MOVING. This is the one thing left that reaches the table after
        // the transaction closes — theirs touches nothing after `endUpdates` and restores selection
        // by id only on a full reload. It fires in Select mode alone, but there it issues
        // `selectRow`/`deselectRow` against rows UIKit is still animating. Owed and replayed, the
        // same way the content update is.
        guard !isAnimatingRows else { ticksWereDeferred = selected; return }
        for section in ChatListSection.allCases {
            for (row, id) in state.ids(in: section).enumerated() {
                let ip = IndexPath(row: row, section: section.rawValue)
                let isSelected = selected.contains(id)
                let isMarked = tableView.indexPathsForSelectedRows?.contains(ip) ?? false
                guard isSelected != isMarked else { continue }
                if isSelected {
                    tableView.selectRow(at: ip, animated: false, scrollPosition: .none)
                } else {
                    tableView.deselectRow(at: ip, animated: false)
                }
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        watchVoiceBar()   // M3
        watchPendingPhotos()
        view.addSubview(tableView)
        tableView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            tableView.topAnchor.constraint(equalTo: view.topAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // ⛔ NO SYSTEM TOP EDGE ON THIS LIST — owner 2026-11-21, fourth report of the day, build 1251:
        // rows ran fully sharp under the title row and the folder tabs. Three tries at the system's
        // soft edge (607140bcd, a94afbc1f, 9cbe9b752) all failed on the phone. The list draws its own
        // band now (`headerBand`), the thread view's proven header blur, and the system edge stays
        // off so the two never stack.
        tableView.topEdgeEffect.isHidden = true
        view.addSubview(headerBand)   // above the table; the SwiftUI tabs and the bar are above both

        // The heading's height is computed from the headline font, so a change to the phone's text
        // size changes it. Nothing else asks the table to re-measure a header, and this is rare
        // enough that a full reload is the honest answer rather than an optimisation.
        //
        // ⚠️ THE ROW HEIGHT IS THE SAME KIND OF ANSWER AND HAS TO BE DROPPED HERE TOO. It is cached
        // from the same two fonts, so a text-size change is the one event that can move it — the
        // reference clears their own `conversationCellHeightCache` on a reset for exactly this
        // reason. Cleared BEFORE the reload, or the reload re-reads the stale number it just asked
        // us to forget.
        //
        // ⚠️ THE RELOAD ITSELF WAITS ON THE SAME GATES EVERY OTHER TABLE CHANGE DOES, audit
        // 2026-09-27. This used to call `reloadData()` straight through, even mid-flight of a row
        // transaction, a drag, a transition, or with the context menu up. Cutting a row animation
        // off before its completion block runs left `isAnimatingRows` stuck true, which freezes
        // every later update, the same failure `apply` already guards against. `reloadForTextSizeChange`
        // defers the same way and is replayed wherever this file already replays what one of those
        // gates held back.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (vc: ChatListTableController, _) in
            vc.chatRowHeight = nil
            vc.reloadForTextSizeChange()
        }
    }

    /// A text-size change wants `reloadData()`. Same four gates `apply` waits on, because a reload
    /// straight through here can land mid-flight of a row transaction, under a finger or
    /// mid-transition, and none of those wants the whole table pulled out from under it. Owed once
    /// when a gate is up, replayed in `flushDeferredState` and in the row transaction's completion
    /// block, the two places this file already replays what a gate held back.
    private func reloadForTextSizeChange() {
        guard isAnimatingRows || tableView.isDragging || tableView.isDecelerating
                || isInTransition else {
            tableView.reloadData()
            return
        }
        textSizeReloadWasDeferred = true
    }

    /// Replays `reloadForTextSizeChange` once none of its four gates still holds. Safe to call
    /// unconditionally: it is a no-op unless a reload is actually owed.
    private func flushTextSizeReloadIfNeeded() {
        guard textSizeReloadWasDeferred,
              !isAnimatingRows, !tableView.isDragging, !tableView.isDecelerating,
              !isInTransition
        else { return }
        textSizeReloadWasDeferred = false
        tableView.reloadData()
    }

    // ⛔ THE BARS WATCH THIS TABLE — owner, 2026-09-11, with the Calls page held beside this one:
    // "call page is working correct, top header is blur, no border, bottom bar is using the iOS 26
    // blur ... make the chat list like the call page". And, the same hour, "when I do a small
    // scroll the chat list is jumping, at the time it hides the search bar".
    //
    // Both are one missing registration. A navigation bar decides its scroll-edge look, a tab bar
    // decides its floating-pill blur, and a search field decides when to fold away by WATCHING A
    // SCROLL VIEW — the one the page registers with `setContentScrollView(_:for:)`. SwiftUI does
    // that for its own `List`, which is why the Calls page gets all three for free. This table
    // lives in a representable, so nothing registered it: the header could not turn its blur on
    // (the previous fix forced the bar opaque instead, which is the black band he photographed),
    // the pill had nothing to blur, and the search field folded on a heuristic of its own with the
    // inset snapping under the table — the jump.
    //
    // The page the navigation controller consults is the one directly beneath it: the hosting
    // controller SwiftUI made for this screen. Walk up to it and register there; the tab bar
    // controller asks the navigation controller, which asks that same page. Registered on this
    // controller too, in case the page answers by forwarding to its child. Done at both moments
    // the parent chain can complete — `didMove(toParent:)` fires before the page is in the
    // stack, `viewWillAppear` after — and it is idempotent, so twice costs nothing.
    //
    // ⚠️ THIS IS NOT AN OFFSET CORRECTION. See the note above `ChatListCell` for why that shape
    // was tried, shipped and reverted; this gives UIKit the scroll view and lets it do what it does
    // for every other list, instead of doing part of UIKit's job a second time.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        registerAsContentScrollView()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // ⛔ REGISTERED ONCE, NOT ON EVERY APPEARANCE — audit, 2026-09-11. `setContentScrollView`
        // makes the navigation bar re-decide `standard` vs `scrollEdge` and re-lay-out its content,
        // the search row included; doing that while the bar is ALREADY animating a pop is a flicker
        // for no gain. `didMove(toParent:)` has always done the real registration.
        if tableView.window == nil { registerAsContentScrollView() }
        isInTransition = true
        clearOpenedRow(animated: animated)
    }

    /// ⛔ THE OPENED ROW FADES ON THE WAY BACK, ALONGSIDE THE POP — owner, 2026-10-03, against the
    /// reference app: "the pressed state stays too long while the chat opens". The tap used to
    /// deselect at once, but that fade is an animation and it could not start until the chat had
    /// been built, so the grey froze on screen through the whole wait. The reference (and the
    /// system's own `clearsSelectionOnViewWillAppear`) leaves the row selected while the chat slides
    /// in, and clears it here, riding the back transition, so an interactive swipe that is
    /// cancelled puts the selection back.
    private func clearOpenedRow(animated: Bool) {
        guard !tableView.isEditing, let ip = tableView.indexPathForSelectedRow else { return }
        if let tc = transitionCoordinator {
            tc.animate(alongsideTransition: { [weak self] _ in
                self?.tableView.deselectRow(at: ip, animated: true)
            }, completion: { [weak self] ctx in
                guard let self, !self.tableView.isEditing else { return }
                guard ctx.isCancelled else {
                    // ⛔ THE BACK SWIPE FINISHED: NOTHING GREY MAY BE LEFT — owner, 2026-10-05: open a
                    // chat, open the keyboard, swipe back, and the row is still grey. The alongside
                    // fade is not guaranteed to run (UIKit may decline to queue it), and the press
                    // highlight is a separate state from the selection that nothing here cleared.
                    // Both are settled once the pop has really landed.
                    if let sel = self.tableView.indexPathForSelectedRow {
                        self.tableView.deselectRow(at: sel, animated: true)
                    }
                    self.clearStuckHighlights(in: self.tableView)
                    return
                }
                guard ip.section < self.tableView.numberOfSections,
                      ip.row < self.tableView.numberOfRows(inSection: ip.section) else { return }
                self.tableView.selectRow(at: ip, animated: false, scrollPosition: .none)
            })
        } else {
            tableView.deselectRow(at: ip, animated: animated)
        }
    }

    /// ⛔ REGISTERED WHERE THE PARENT CHAIN IS WHOLE — owner, 2026-09-27: after Back, the search
    /// field showed its word with no grey capsule until the swipe finished. That was the
    /// 2026-09-25 reveal trick (hide-on-scroll switched off for the arrival and on again after it),
    /// which makes the bar rebuild the field mid-transition. Stories never needs it: its list is
    /// known to the bar before the first frame. `viewIsAppearing` gives this table the same — the
    /// view is in the hierarchy under its final parents and no transition frame has drawn — so the
    /// bar sees the list at its top and keeps the field open by itself. The trick is gone.
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        tableView.bottomEdgeEffect.isHidden = false   // see `viewWillDisappear`
        // Only when the bar's page does not already know this table: re-registering the same view
        // during a pop is the flicker the 2026-09-11 audit note above warns about.
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        if page.contentScrollView(for: .top) !== tableView { registerAsContentScrollView() }
        ownsTopBar = true
        barReasserts = 0
    }

    /// True while this list is the page on top and the bar should be watching its table: from
    /// `viewIsAppearing` until something is pushed over it (`viewWillDisappear`).
    private var ownsTopBar = false
    /// Re-registrations since the last appearance or folder-bar change; capped so a page that keeps
    /// writing its own answer can never turn this into a layout loop.
    private var barReasserts = 0

    /// ⛔ THE BAR KEEPS WATCHING THIS TABLE WHILE THE FOLDER TABS COME AND GO (owner 2026-11-21,
    /// screenshot: with the folder tabs on, rows ran sharp under the title row AND the tabs, no soft
    /// edge at all; without folders it was fine). The tabs became the All Media bar that day, a
    /// UIKit strip with a scroll view of its own, inside the page's top bar. SwiftUI's hosting page
    /// writes its own content scroll view during its update passes (see `NativeMessageList`), and
    /// once it had let go of ours the bar was tied to nothing that scrolls, so it drew no edge.
    /// Re-tied here when the answer is not this table, only while the list is on top, a few times
    /// per change at most.
    private func keepBarOnTable() {
        guard ownsTopBar, isViewLoaded, tableView.window != nil, barReasserts < 6 else { return }
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        guard page.contentScrollView(for: .top) !== tableView else { return }
        barReasserts += 1
        registerAsContentScrollView()
        // The bar re-decides on its next layout, not on the setter alone (`NativeMessageList`).
        navigationController?.navigationBar.setNeedsLayout()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        keepBarOnTable()
        updateHeaderBand()
    }

    // MARK: - Header band

    /// ⛔ THE CHAT LIST'S HEADER BACKGROUND IS OURS — owner 2026-11-21 (see `viewDidLoad`). Our own
    /// band (`HeaderBlurBandView`, the chat's header blur with no wallpaper: a progressive blur
    /// under the page colour at 0.85, eased out at the bottom) laid over the table, from the top of the screen to
    /// `headerBandTail` below the rows' resting top, so it covers the title row and, when they show,
    /// the folder tabs (their room is part of the table's top inset, `setFolderBarInset`). Only
    /// while the list is scrolled; at rest at its top the header is clear. Hidden while search
    /// covers the list. Takes no touches. Per scroll it costs one comparison; it fades only when
    /// the list crosses its top.
    private let headerBand: HeaderBlurBandView = {
        let v = HeaderBlurBandView()
        v.edgeSize = ChatListTableController.headerBandEdge
        // Owner 2026-12-01 (picture, circled): "my top header blur is so hard ... and don't also
        // too soft". The page colour at the chat's 0.85 all but erased the rows under the title;
        // 0.62 keeps the blur doing the work, so rows show through softened, not wiped out.
        v.plainAlpha = 0.62
        return v
    }()
    /// How far below the header the band reaches, and the height its fade runs over. Owner
    /// 2026-11-22 ("chatlist top header blur is soo hard"): the fade was 40 pt on a steep curve and
    /// ended in a line; it now runs over about the band's lower 40% on the soft curve
    /// (`HeaderSoftFade`), reaching a little further below the header.
    static let headerBandTail: CGFloat = 36
    static let headerBandEdge: CGFloat = 64
    /// Search is up over the list (the field took focus, or SwiftUI says it is searching).
    private var searchCoversList = false

    /// The band's size from the table's resting top, then shown or hidden by the scroll position.
    /// Cheap: it writes the frame only when it changed and fades only on a crossing.
    private func updateHeaderBand() {
        guard isViewLoaded else { return }
        // The page can switch the system edge back on when it re-ties its bar; never two at once.
        if !tableView.topEdgeEffect.isHidden { tableView.topEdgeEffect.isHidden = true }
        let height = (max(0, tableView.adjustedContentInset.top) + Self.headerBandTail).rounded()
        let frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: height)
        if headerBand.frame != frame { headerBand.frame = frame }
        if let i = view.subviews.firstIndex(of: headerBand), let t = view.subviews.firstIndex(of: tableView), i < t {
            view.insertSubview(headerBand, aboveSubview: tableView)
        }
        setHeaderBandShown(bandScrolled(tableView) && !searchCoversList, animated: !searchCoversList)
    }

    /// ⛔ THE BAND FOLLOWS THE LIST ON SCREEN, NOTHING ELSE (owner 2026-11-30, screenshot: "scroll
    /// tab 1, tap tab 2: tab 2 is at its top yet its first chat sits blurred under the header").
    /// The 2026-11-29 rule measured the band from the OPEN top after a switch that kept the search
    /// field folded, so the new folder's first chat, resting right under the tabs, was drawn under
    /// the band. The field still stays folded on such a switch (`listSwitchKeepsFieldFolded`), but
    /// the band is measured from the current inset only: a folder at its top has no band.
    private func bandScrolled(_ table: UITableView) -> Bool {
        table.contentOffset.y + table.adjustedContentInset.top > 0.5
    }

    private func setHeaderBandShown(_ on: Bool, animated: Bool) {
        headerBand.setShown(on, animated: animated && viewIfLoaded?.window != nil)
    }

    /// The table's top inset moved (the search field's drawer, the folder tabs): the
    /// band follows the header's new bottom. Inside the tabs' slide this runs in the same animation.
    func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
        updateHeaderBand()
        noteRestingTop()
    }

    /// ⛔ LET GO OF THE BAR WHEN A CHAT SLIDES OVER — owner, 2026-10-03: from the Archive the chat's
    /// header blur is there for the whole push, from this list it arrives only once the chat has
    /// opened. Same stock bar and edge effect both times; the difference is which list it is tied
    /// to during the slide. Archive is a SwiftUI List that SwiftUI hands over by itself. This table
    /// ties itself to its page by hand (`registerAsContentScrollView`) and never untied, so the bar
    /// kept answering to this table until the push finished and the chat's list took over.
    ///
    /// Released only when something is pushed OVER the list (not when the list itself leaves), and
    /// `viewIsAppearing` already re-ties it on the way back, before the first frame of the pop, which
    /// is the 2026-09-27 fix for the search field and is left as it is.
    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard !isMovingFromParent, !isBeingDismissed else { return }
        ownsTopBar = false
        releaseContentScrollView()
        // ⛔ NO SOFT BOTTOM EDGE WHILE A CHAT SLIDES OVER (owner 2026-10-30, two recordings frame by
        // frame: tapping any chat drew a black soft band under the tab bar for a few frames before
        // the chat slid in). This table's own bottom edge effect turned dark for the start of the
        // push. Proven on the simulator by video: hidden, the band is gone. It is hidden only while
        // the list is covered and comes back as the list reappears, so at rest the tab bar keeps
        // its soft fade.
        tableView.bottomEdgeEffect.isHidden = true
    }

    private func releaseContentScrollView() {
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        if contentScrollView(for: .top) === tableView { setContentScrollView(nil, for: .all) }
        if page !== self, page.contentScrollView(for: .top) === tableView {
            page.setContentScrollView(nil, for: .all)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isInTransition = false
    }

    /// The cancel-button invariant (`reassertNavChrome`) is re-checked on every layout pass. A
    /// layout pass follows every change to the search controller's state, and a nil
    /// `searchHostItem()` while SwiftUI is mid-reinstall is retried a few milliseconds later by
    /// construction rather than by a scheduled retry.
    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        reassertNavChrome()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The arrival has settled: let the footer resize again and replay whatever the transition
        // held back, in one pass rather than one per frame.
        isInTransition = false
        // The safety net for `clearOpenedRow`: an arrival with no transition to ride must still
        // never leave a grey row behind.
        if !tableView.isEditing, let ip = tableView.indexPathForSelectedRow {
            tableView.deselectRow(at: ip, animated: animated)
        }
        // And the press highlight, which is not the selection (2026-10-05, keyboard-up back swipe).
        if !tableView.isEditing, tableView.isTracking == false { clearStuckHighlights(in: tableView) }
    }

    /// ⛔ THE CLEARANCE GREW BY THE INDICATOR — owner, 2026-09-11, same report as the black strip
    /// under the pill. The page now hands this table the FULL height (`ignoresSafeArea(.container,
    /// edges: .bottom)` at the call site) so its rows run under the floating tab bar and give the
    /// blur something to blur. That moved the table's bottom EDGE down by the home indicator's
    /// height, so his 28 — measured when the edge stopped at the safe area — would leave the last
    /// row 34 points lower than it used to sit, half under the pill.
    ///
    /// Read from the view rather than typed, so it is right on a phone with no indicator as well as
    /// on one with a tall one, and it re-reads whenever that changes.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        let clearance = Self.bottomClearance + view.safeAreaInsets.bottom
        guard abs(tableView.contentInset.bottom - clearance) > 0.5 else { return }
        tableView.contentInset.bottom = clearance
        tableView.verticalScrollIndicatorInsets.bottom = clearance
    }

    /// His 28, kept as the number it always was — see `viewSafeAreaInsetsDidChange` for what is now
    /// added to it and why.
    static let bottomClearance: CGFloat = 28

    // ⛔ APPLE'S SEARCH FIELD IS BACK IN THE NAVIGATION BAR — owner, 2026-09-26: "make it exactly
    // like the Stories search". For one day (2026-09-25) the field was the list's own placeholder,
    // the reference app's design, because the bar's field had folded on Back and moved the list on
    // Cancel. He then saw that a field inside the list cannot fold away on scroll the way Stories'
    // does, and asked for the native one. `.searchable` at its defaults, as Stories and Calls have
    // it; the two helpers below and the reveal in `viewWillAppear` are what a hosted table needs
    // that a SwiftUI list gets for free. No pin (`hidesSearchBarWhenScrolling` stays default), no
    // appearance object, no offset correction.

    /// The item `.searchable` installed its controller on, wherever SwiftUI put it.
    private func searchHostItem() -> UINavigationItem? {
        var page: UIViewController? = self
        while let p = page, p.navigationItem.searchController == nil, !(p is UINavigationController) {
            page = p.parent
        }
        guard let item = page?.navigationItem, item.searchController != nil else { return nil }
        return item
    }

    /// The search field's grey (`SearchFieldFill`), the one thing this page sets on Apple's bar. Until
    /// 2026-10-16 it also hid the cancel button; see the note inside.
    func reassertNavChrome() {
        guard let item = searchHostItem(), let bar = item.searchController?.searchBar else { return }
        // The grey survives the back swipe — see `SearchFieldFill`. Once per field.
        SearchFieldFill.own(bar.searchTextField)
        // The list hides the moment the field takes focus (`searchFieldBegan`). UIControl drops a
        // repeat of the same target and action, so this is once per field however often it runs.
        bar.searchTextField.addTarget(self, action: #selector(searchFieldBegan), for: .editingDidBegin)
        // ⛔ THE X IS APPLE'S AND NOTHING HERE TOUCHES IT — owner 2026-10-16: "the X still sometimes
        // does not appear; why custom? use the native search bar." The bar always was `.searchable`;
        // what was ours was this function hiding the cancel button whenever it judged it a
        // leftover (09-16), then two patches for the times that judgement was wrong (10-13, 10-16).
        // Each patch found another way for our hide to fight the controller. All of it is gone: the
        // search controller shows and hides its own X. If a leftover X beside an idle field is ever
        // reported again, fix the presentation that leaves it, not by hiding the button here.
    }

    // ⛔ NO `UINavigationBarAppearance` ON THIS PAGE — 2026-09-24. `scrolledAppearance` and
    // `configureNavBar` (one default-background appearance with the shadow cleared, written to
    // standard, compact and scrollEdge on every pass) are deleted, not fenced: the deployment
    // target is iOS 26, and the reference app creates no appearance object for this bar on 26.
    // `standardAppearance`, `compactAppearance` and `scrollEdgeAppearance` stay nil on the item, so
    // the system's own glass, hairline and scroll-edge transition draw. If a band or a line is
    // reported up here again, an override is not the answer; the five-report history of that band
    // (09-11 to 09-23) is in the memory notes.

    private func registerAsContentScrollView() {
        setContentScrollView(tableView, for: .all)
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        if page !== self { page.setContentScrollView(tableView, for: .all) }
    }

    /// ⛔ THEIR TRANSACTION, AND THE REASON THIS FILE EXISTS. One `beginUpdates`/`endUpdates` block
    /// holding deletes, inserts and — the whole point — `moveRow` for a row that changed section.
    ///
    /// ⛔ THERE IS NO CUSTOM ANIMATION HERE AND THERE MUST NOT BE ONE. This was the owner's question
    /// on 2026-09-05 — make the pin movement feel exactly like the reference app's — and the answer
    /// read out of their source is that they do not animate it themselves at all. No spring, no
    /// duration, no curve, no `UIView.animate` wrapper, no `CATransaction`. `applyRowChanges` picks
    /// `UITableView.RowAnimation.automatic` and lets UIKit run its own row animation inside one
    /// begin/end block. Everything that makes their pin FEEL right is a decision about which
    /// operations are issued and what is refused around them:
    ///
    ///   1. cross-section move stays a `moveRow`, same-section move becomes delete+insert
    ///      (see `ChatListRowChanges.between`);
    ///   2. the block is opened only if something actually needs it — their comment: "only perform a
    ///      beginUpdates/endUpdates block if really necessary, otherwise strange scroll animations
    ///      may occur";
    ///   3. NOTHING follows the block. No `reloadSections`, no second pass.
    ///
    /// ⚠️ POINT 3 IS THE ONE THAT WAS BREAKING IT. This function used to reload BOTH sections
    /// immediately after `endUpdates()` whenever a heading appeared or disappeared — which is
    /// exactly when a chat is pinned or unpinned, so it fired on every single pin. `reloadSections`
    /// starts a second animation over the top of the first one, and the row that was mid-flight
    /// between the two lists is destroyed and rebuilt in place. Wrapping it in
    /// `performWithoutAnimation` did not save it; that only meant the interruption was instant.
    /// The heading is updated IN PLACE on the header view instead (`syncHeaderTitles`), the way
    /// their `updateCellContent` updates a cell in place rather than reloading its row.
    ///
    /// ⚠️ THE FIRST APPLY IS NOT ANIMATED, and after it every apply is. `hasEverApplied` is their
    /// `hasEverAppeared`: an explicit flag, not `old.isEmpty`, because a list that legitimately
    /// empties and refills — switching to the Unread filter and back — is not a first load and must
    /// not throw its cells away.
    func apply(state new: ChatListRenderState, animated: Bool) {
        // See `isApplying`. A nested call would advance the state twice and nest the transaction.
        guard !isApplying else { return }
        isApplying = true
        defer { isApplying = false }

        let old = state
        state = new

        guard hasEverApplied else {
            hasEverApplied = true
            tableView.reloadData()
            syncHeaderTitles()
            return
        }

        // ⛔ NOTHING MUTATES THE TABLE WHILE HIS FINGER IS ON IT — owner, 2026-09-11, fifth report,
        // and this time with instructions: "still chat list has scroll bug, this time no guess, deep
        // research and compare [the reference app]."
        //
        // ⚠️ THE PREVIOUS FOUR FIXES ALL AIMED AT THE SEARCH FIELD'S INSET AND THIS IS A DIFFERENT
        // CAUSE ENTIRELY. `updateUIViewController` runs on EVERY SwiftUI re-render of the page — a
        // message arriving in another chat, a tick going from one to two, a typing flag, a theme
        // read — and this file's own note two hundred lines down says so. Each of those reaches
        // `apply`, and `apply` opens a `beginUpdates`/`endUpdates` block holding deletes, inserts
        // and a `moveRow`, or calls `setEditing(false)`, or hands every visible cell a fresh
        // configuration. A table doing any of that mid-drag moves content under the finger: that is
        // exactly "it is not following my finger, it is doing small jumping", and unlike an inset
        // change it happens on any scroll in any direction, which is why hiding the search field
        // could never have been the whole answer.
        //
        // Nothing in this file guarded on the finger — `isDragging`, `isTracking` and
        // `isDecelerating` appeared nowhere in it before this line.
        //
        // The newest state is KEPT, not dropped, and replayed the moment scrolling stops. Only the
        // last one matters: the states are whole snapshots rather than deltas, so a burst of six
        // renders during a flick collapses into one transaction at the end.
        //
        // ⛔ `isTracking` WAS IN THIS CONDITION AND HAD TO COME OUT — audit, same day, and it is the
        // more dangerous bug of the two. `isTracking` is true from the instant a finger LANDS, before
        // any drag, and the three places that replay the state are all scroll-END delegates. A touch
        // that never becomes a scroll — a tap that opens a chat, a long press waiting for the context
        // menu — therefore parks a snapshot that nothing ever comes back for, and the list silently
        // stops updating: no new message, no re-sort, no badge clearing, until some unrelated render
        // happens to land with no finger on the glass.
        //
        // A stationary finger was never the problem anyway. The jump he reported is content moving
        // under a finger that is SCROLLING, and `isDragging` is exactly that. The reference app gates
        // on neither: it defers only while the view is off screen or the app is not active.
        //
        // 2026-09-24 audit: `isAnimatingRows` joins the condition. A second snapshot (unpin right
        // after pin, or any re-sort) landing inside a transaction's flight opened its own
        // `beginUpdates` and repainted cells that were still moving. It waits for the landing the
        // same way it waits for a finger; the transaction's completion block replays it.
        // A folder switch does not wait for a row flight: it replaces every row anyway, and the
        // cross-fade is already running over it (`noteListKey`). The block is closed by then, so
        // `reloadData` only ends the old rows' animation.
        if tableView.isDragging || tableView.isDecelerating || isInTransition
            || (isAnimatingRows && !listSwitchOwed) {
            deferredState = (new, animated)
            // A folder switch that `noteListKey` chose to diff is no longer at the moment it was
            // judged on; the replay takes the reload-and-top path instead.
            listSwitchDiffs = false
            // `state` has already advanced to `new` above, and the replay needs the diff against
            // what is actually ON SCREEN — so it is rewound here and the replay does the comparing.
            state = old
            return
        }

        // The content cache is keyed by id and would otherwise keep every chat that has ever been on
        // screen. Pruned here rather than in the refresh, because this is the one place that knows
        // which ids still exist.
        //
        // ⚠️ BELOW THE GUARD ABOVE, NOT ABOVE IT. It used to run before the rewind, so a deferred
        // apply dropped the cached content of rows that were still on screen while putting `state`
        // back — and on the replay those rows looked uncached, which makes `contentChangedOldPaths`
        // skip them outright and makes the refresh rebuild hosting configurations that did not need
        // it, resetting each row's own `@State` (the typing self-expire, the relative-time tick).
        //
        // ⚠️ BY SET DIFFERENCE, NOT BY COUNT, audit 2026-09-27. One chat leaving and a different
        // one arriving in the same pass leaves the total count unchanged, so the old entry never
        // met a prune that only fired when the cache had grown past the live count.
        let live = Set(new.pinned + new.unpinned)
        configured = configured.filter { live.contains($0.key) }
        let livePeople = Set(new.people)
        configuredPeople = configuredPeople.filter { livePeople.contains($0.key) }

        // ⛔ A FOLDER SWITCH IS A NEW LIST, NOT AN EDIT (owner 2026-11-21, see `scrollMemory`). The
        // rows are loaded plainly under the cross-fade's snapshot; a diff between two folders would
        // move and keep rows that only happen to be in both, at the old folder's scroll place.
        // `settleListSwitch` then puts the folder at its own place. A state held back for a scroll
        // or a flight is older than this one and is dropped, so it can never replay the old folder.
        // A switch that `noteListKey` cleared for a diff (list at its top, on screen) goes on to the
        // ordinary transaction below with its own fades and timing (`switching`); one that arrives
        // unanimated (a replay after a transition) is loaded plainly, as before.
        var switchDiff = false
        if listSwitchOwed, listSwitchDiffs, animated, tableView.window != nil {
            listSwitchOwed = false
            listSwitchDiffs = false
            listOffsetOwed = false   // already at its top, and nothing may scroll under the flight
            deferredState = nil
            switchDiff = true
            // A swipe platter left open. ⚠️ UNANIMATED WHEN THE SWITCH REMOVES ROWS (deep check
            // 2026-11-29): the transaction below may fade out the swiped row itself, and an animated
            // close plus a delete of the same cell is the 2026-09-11 ghost row (see `work`). When no
            // row leaves, the platter may slide shut; an empty diff returns before `work` and still
            // needs this close.
            if tableView.isEditing, !(host?.parent.selecting ?? false) {
                let removes = ChatListRowChanges.between(old, new).removesRows
                tableView.setEditing(false, animated: !removes)
            }
        }
        let switching = switchDiff   // a constant, for the transaction's closures
        if listSwitchOwed {
            listSwitchOwed = false
            listSwitchDiffs = false
            listOffsetOwed = true
            deferredState = nil
            if tableView.isEditing, !(host?.parent.selecting ?? false) {
                tableView.setEditing(false, animated: false)   // a swipe platter left open
            }
            tableView.reloadData()
            syncHeaderTitles()
            return
        }

        let changes = ChatListRowChanges.between(old, new)
        // A heading appears or disappears when the pinned section fills or empties. It is not a row
        // change, and it is not a section reload either — see `syncHeaderTitles`.
        let headerChanged = old.titledSections() != new.titledSections()

        // ⚠️ THE IN-PLACE UPDATE STILL HAPPENS ON THE WAY OUT. Most passes through here are not row
        // changes at all — a theme flip, a new preview on a chat that is already at the top, a tick
        // going from one to two — and all of them reach this line with an empty diff. Returning
        // without the refresh is how the list would freeze; that defect is on the record.
        guard !changes.isEmpty || headerChanged else { refreshVisibleContent(); return }

        // ⛔ NO ROW TRANSACTION ON A TABLE THAT IS NOT ON SCREEN — build 1007 crashed in this function
        // while the app was launching (uncaught UIKit exception out of the row transaction). Off the
        // window the table may not yet have read the counts from the reload above, so `endUpdates`
        // compares against counts that already include the change. Nothing is visible to animate,
        // so the whole state is loaded plainly, as the first apply does.
        if tableView.window == nil {
            tableView.reloadData()
            syncHeaderTitles()
            return
        }

        // ⛔ `.automatic` WHEN ANIMATING, `.none` WHEN NOT — `defaultRowAnimation` in their source is
        // literally `animated ? .automatic : .none`. The old code passed `.automatic` unconditionally
        // and simply never reached here on a non-animated apply, so the constant was never wrong;
        // it is spelled out now because the non-animated path below does reach here.
        // ⛔ ONLY A CHANGE THAT HAPPENS WHILE HE IS LOOKING MOVES ON SCREEN (owner 2026-10-27:
        // "I open the app and the chats move, for things that happened earlier"). While the list is
        // catching up after a launch or a return to the front, or the app is not active, the rows go
        // straight to their places. A send or a new message in front of him still animates.
        let liveChange = !ConversationsRepository.shared.catchingUp
            && UIApplication.shared.applicationState == .active
        let rowAnimation: UITableView.RowAnimation = animated && (liveChange || switching) ? .automatic : .none

        let work = {
            // ⛔ A SWIPED ROW THAT IS ABOUT TO BE DELETED LOSES ITS PLATTER FIRST, AND NOT INSIDE THE
            // TRANSACTION — owner, 2026-09-11, with the ghost photographed: swipe a chat, tap
            // Archive, and for a moment the row is drawn AGAIN over the top of the list before it
            // goes. "first time chat is appearing under to chats, after that is going archive."
            //
            // ⚠️ THE LEFT SHIFT IN HIS SCREENSHOT IS THE TELL. The ghost's avatar hangs off the
            // leading edge and its name sits on top of the first row's, which is the swiped cell's
            // own offset — the platter pushes the content left, and this cell still had it. So the
            // thing flying to the wrong place is the row that was under the finger.
            //
            // UIKit was asked to do two things to that one cell in a single transaction: un-swipe it
            // (its content animating back to the right) and delete it (the cell animating out of the
            // list). It composited the two into a cell that travels somewhere neither asked for.
            //
            // ⚠️ THE ANIMATED CLOSE BELOW STAYS, AND IS NOT WHAT WAS WRONG. It was written for the
            // MOVE case — a platter left stranded on the wrong chat when the list re-sorts under it
            // — and it is still right for that. A row that is LEAVING is the one case that does not
            // want its platter animated shut: it wants it gone before the delete begins. After this
            // runs `isEditing` is false, so the clause below simply finds nothing to do.
            //
            // ⛔ `removesRows`, NOT `deletes` — audit, 2026-09-11. `deletes` is also how a
            // same-section re-sort is expressed, so this read as "a row is being removed" on every
            // incoming message: swipe a chat open, let a message land in a different chat, and the
            // platter vanished instantly with no close animation. The animated close below was dead
            // code in that case, because `isEditing` was already false by the time it ran.
            if changes.removesRows, self.tableView.isEditing,
               !(self.host?.parent.selecting ?? false) {
                self.tableView.setEditing(false, animated: false)
            }
            self.tableView.beginUpdates()
            // ⛔ THEIRS, VERBATIM IN INTENT: "animate all UI changes within the same transaction",
            // and the change is dropping OUT of editing state when the list rearranges under an open
            // swipe. Their condition is `tableView.isEditing && !multiSelectState.isActive` — a
            // revealed swipe platter puts the table in editing state, and leaving it revealed over a
            // row that is being deleted or moved is how a platter ends up stranded on the wrong
            // chat. Select mode is the exception, because there editing IS the mode.
            if self.tableView.isEditing, !(self.host?.parent.selecting ?? false) {
                self.tableView.setEditing(false, animated: true)
            }
            // The heading rides INSIDE the transaction so its appearance is part of the same
            // animation as the row that caused it, and so the header's new height is measured in the
            // same pass. `heightForHeaderInSection` already reads the new state — it was assigned at
            // the top of this function, before any of this — so UIKit re-measures both sections here
            // without being told to reload either of them.
            if headerChanged { self.syncHeaderTitles(animated: rowAnimation != .none) }
            // ⛔ A CHAT THAT LEAVES THE LIST FADES WHERE IT IS — owner, 2026-09-27, a screenshot of
            // "Pinned" drawn across a chat he had just archived. `.automatic` resolves to a slide UP
            // for a section's first row in this grouped table, so the leaving row travelled into the
            // space of the section header above it, and that header is clear and drawn over cells.
            // A re-sort (delete + insert of the same chat) keeps `.automatic`; a real removal —
            // archive, delete, hide — fades in place and never enters the header's space.
            // A folder switch fades both ways: a row coming in from another folder has no "from"
            // to slide out of, and `.automatic` would drop it in from the section's edge.
            let deleteAnimation: UITableView.RowAnimation =
                rowAnimation == .none ? .none : (changes.removesRows || switching ? .fade : rowAnimation)
            let insertAnimation: UITableView.RowAnimation =
                rowAnimation == .none ? .none : (switching ? .fade : rowAnimation)
            if !changes.deletes.isEmpty { self.tableView.deleteRows(at: changes.deletes, with: deleteAnimation) }
            if !changes.inserts.isEmpty { self.tableView.insertRows(at: changes.inserts, with: insertAnimation) }
            // ⚠️ NO ANIMATION CONSTANT ON A MOVE, because `moveRow` does not take one. Its timing is
            // the block's, which is the other half of why the pin flight and the rows closing behind
            // it are one movement rather than two that happen to overlap.
            for m in changes.moves { self.tableView.moveRow(at: m.from, to: m.to) }
            // ⛔ THEIR `.update` CASE, AND IT BELONGS INSIDE THE TRANSACTION WHENEVER THE
            // TRANSACTION MOVED ANYTHING — their `useFallBackUpdateMechanism`. See the note above
            // `apply` for why this is the last piece of his pin report.
            //
            // Old index paths, because everything in this block is applied against the model as it
            // stood before it opened, and rows that MOVED are excluded: a same-section move is
            // already a delete plus an insert, which rebuilds the row, and the cross-section pin
            // move is the one row their comment says must NOT be reloaded.
            // ⚠️ A row the re-sort deletes and re-inserts at the SAME index (it is outside the longest
            // run that stays) is also `from == to` there. Deleting and reloading one index path in a
            // single transaction is an exception, and the re-insert rebuilds that row anyway.
            let deleted = Set(changes.deletes)
            let stale = self.contentChangedOldPaths(old: old, new: new).filter { !deleted.contains($0) }
            if !stale.isEmpty { self.tableView.reloadRows(at: stale, with: .none) }
            self.tableView.endUpdates()
        }

        // Their suppression, and it is not a branch around the work — it is the same work inside a
        // zero-length animation. `reloadData()` here would be the easy version and it is wrong: it
        // drops every cell, which costs a full rebuild and loses the swipe or the menu the user may
        // have open on one of them.
        //
        // ⚠️ THE WRAPPER IS NOT IN `applyRowChanges`, IT IS IN THEIR CALLER, and a reviewer looking
        // only at `applyRowChanges` will correctly report it as an addition of ours. It is theirs:
        // `ChatListViewController+Loading.swift`, the load path — `shouldAnimate = !suppressAnimations
        // && hasEverAppeared`, and when that is false the same `applyLoadResult` is called inside
        // `UIView.animate(withDuration: 0)`.
        // ⛔ THE FLIGHT IS FENCED, AND THIS IS THE PIN REPORT'S LAST PIECE — his fifth, 2026-09-09,
        // off a build that already had the four fidelity decisions AND the in-place update moved out
        // of the caller: "several bugs when I pin or unpin, especially the animation and transition".
        //
        // ⚠️ THE INTERRUPTION HAD MORE THAN ONE DOOR AND ONLY ONE WAS CLOSED. Moving
        // `refreshVisibleContent` off the caller stopped THIS apply from touching cells mid-flight.
        // It did nothing about the NEXT one. `updateUIViewController` runs on every SwiftUI
        // re-render of the parent — a new message on another chat, the theme, the selection, the
        // search field, a repaint we do not control — and the pin's animation lasts about a third of
        // a second, which is a long time for none of that to happen. Each of those arrives with an
        // empty diff, takes the early return, and reaches the in-place update, which hands every
        // visible cell a fresh hosting configuration. A SwiftUI layout pass on rows UIKit is still
        // moving.
        //
        // So the fence is a flag with a real end, not a guess at one: `CATransaction`'s completion
        // runs when the row animation has actually finished. Anything that wanted to refresh while
        // it was up is remembered and done once, afterwards.
        //
        // ⚠️ THIS DOES NOT BREAK THEIR "NOTHING RUNS AFTER THE BLOCK" RULE. That rule is about the
        // instant after `endUpdates()`, where a second table operation lands on top of a flight in
        // progress. This runs after the flight is over, which is the only safe moment there is.
        // ⛔ THE ROWS THAT ARE ABOUT TO TRAVEL ARE REPAINTED FIRST, WHILE NOTHING IS MOVING.
        //
        // ⚠️ HIS "the pin icon appears after the row lands". A `moveRow` carries the cell it already
        // has, so a row crossing between Pinned and Chats arrives still drawn as it was — and the
        // pin glyph then fades in by itself a third of a second later, because the in-place update
        // is fenced until the flight ends. Two motions where theirs has one.
        //
        // Theirs solves it upstream: `applyRowChanges` drops that thread's view-model and cell
        // content from its caches BEFORE issuing the operation, so the cell is rebuilt correct and
        // travels correct. We cannot drop a cache and get a rebuild — our content is assigned to the
        // cell — so the equivalent is to assign it now, in the moment before the transaction opens,
        // when no animation is running and touching a cell is free.
        for m in changes.moves {
            guard let s = ChatListSection(rawValue: m.from.section),
                  let id = old.ids(in: s)[safe: m.from.row],
                  let conv = host?.conversation(id),
                  let cell = tableView.cellForRow(at: m.from) as? ChatListCell,
                  let fresh = host.map({ $0.content(for: conv) })
            else { continue }
            configureChatCell(cell, id: id, content: fresh)
        }

        // Counted, not a plain flag: a folder switch may open its transaction while the last one is
        // still landing (a second tab tapped mid-flight), and the first landing must not lower the
        // fence while the second flight is still moving cells.
        rowFlights += 1
        isAnimatingRows = true
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            guard let self else { return }
            self.rowFlights -= 1
            guard self.rowFlights <= 0 else { return }
            self.rowFlights = 0
            self.isAnimatingRows = false
            // 2026-09-24 audit: Select mode asked for while the rows were flying goes on first, so
            // the ticks below and any replayed snapshot land on the editing state they expect.
            if let owed = self.selectingWasDeferred {
                self.selectingWasDeferred = nil
                self.setSelecting(owed)
            }
            // ⛔ ALWAYS, NOT ONLY WHEN A REFRESH WAS TURNED AWAY MID-FLIGHT — audit, 2026-09-11.
            // `contentChangedOldPaths` deliberately skips any survivor whose index moved (`from ==
            // to`), because reloading a travelling row inside its own transaction is the flicker
            // this file spent a week removing. Nothing then picked those rows up afterwards: the
            // refresh at the foot of `apply` runs only when the diff was empty. So a snapshot where
            // chat B jumps to the top on a new message and chat C also got a new preview left C
            // showing its old preview, timestamp and unread count until some unrelated render.
            //
            // Here is the right moment for it — the rows have landed, nothing is in flight, and
            // `refreshVisibleContent` compares each visible row against its cached content, so rows
            // that did not change cost a comparison and no redraw.
            self.refreshVisibleContent()
            if let owed = self.ticksWereDeferred {
                self.ticksWereDeferred = nil
                self.syncTicks(selected: owed)
            }
            // A text-size change asked for its reload while the rows were flying is owed the same
            // way. This is the one gate whose clearing is not itself a scroll or transition event,
            // so nothing else would otherwise call `flushTextSizeReloadIfNeeded` for it.
            self.flushTextSizeReloadIfNeeded()
            // 2026-09-24 audit: a snapshot that arrived mid-flight (see the guard in `apply`) is
            // replayed now the rows have landed. On the next turn of the run loop, not in here, so
            // it can never meet `isApplying` still set and be dropped.
            if self.deferredState != nil {
                DispatchQueue.main.async { [weak self] in self?.flushDeferredState(afterFlight: true) }
            }
        }
        // `live` too (2026-10-27): a moveRow takes the block's timing, so a catch-up must be in the
        // zero-length wrapper or its moves still fly even with `.none` row animations.
        if switching {
            // ⛔ THE ONE PLACE THIS FILE SETS ITS OWN ROW TIMING, and only for a folder switch (the
            // pin flight above stays UIKit's stock animation). Owner 2026-11-29: about 0.3 s and
            // springy, like the reference app's filter switch. Critically damped, so no bounce;
            // `.beginFromCurrentState` lets the next tab's switch take over rows mid-flight.
            UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: 0,
                           options: [.beginFromCurrentState, .allowUserInteraction]) { work() }
        } else if animated && liveChange {
            work()
        } else {
            UIView.animate(withDuration: 0) { work() }
        }
        CATransaction.commit()
    }

    /// True from the moment a row transaction opens until its animation has actually finished.
    /// Everything that would reach into a live cell asks this first.
    private var isAnimatingRows = false
    /// Row transactions opened and not yet landed; `isAnimatingRows` drops only when it reaches 0.
    private var rowFlights = 0
    /// A text-size change that arrived while a gate was up, owed until every gate clears. See
    /// `reloadForTextSizeChange`.
    private var textSizeReloadWasDeferred = false
    /// The selection a `syncTicks` wanted to apply mid-flight, owed until the flight ends.
    private var ticksWereDeferred: Set<String>?
    /// 2026-09-24 audit: the Select-mode switch asked for mid-flight, owed until the flight ends.
    private var selectingWasDeferred: Bool?

    /// The rows whose CONTENT changed while their POSITION did not, addressed in the old model.
    ///
    /// A row that moved is deliberately absent: within a section it travels as a delete plus an
    /// insert and is rebuilt on arrival, and across sections it is the pinned row in flight, which
    /// their own comment says does not require reloading. Reloading either would be asking UIKit to
    /// redraw a row it is in the middle of animating.
    private func contentChangedOldPaths(old: ChatListRenderState,
                                        new: ChatListRenderState) -> [IndexPath] {
        guard let host else { return [] }
        var out: [IndexPath] = []
        // 2026-09-24 audit: looked up once, not scanned per id. See `pathIndex`.
        let oldAt = old.pathIndex(), newAt = new.pathIndex()
        // 2026-09-27 audit: `host.conversation(id)` scans pinned then unpinned per call, and this
        // loop called it once per id on every incoming message, squaring the cost of a big account
        // on the main thread. Built once here instead, same priority (pinned wins) as
        // `conversation(_:)` gives a duplicate.
        // S9: now the coordinator's own lookup, shared with the data source.
        let byId = host.rowsById()
        // A theme flip is not part of `ChatRowContent` (see `refreshVisibleContent`), so a row whose
        // content is otherwise unchanged needs its own check here or it keeps the old colours until
        // the transaction's completion block runs the theme check on its own.
        let themeChanged = configuredDark != host.parent.dark
        for s in ChatListSection.allCases where s != .people {
            for id in new.ids(in: s) {
                // ⚠️ `configured[id]` IS NIL FOR EVERY ROW THAT HAS NEVER BEEN DEQUEUED, and
                // without this guard the comparison below is always true for them — so a pin in a
                // long list handed `reloadRows` most of the off-screen index paths above it, inside
                // the same transaction as the flight. Theirs takes its update set from the ids the
                // database reported changed, which can never include a row it has not seen.
                // A row with no cell has nothing to repaint; it will be built correctly when it is
                // first dequeued.
                guard let from = oldAt[id], let to = newAt[id],
                      from == to,
                      let known = configured[id],
                      let conv = byId[id] else { continue }
                if themeChanged || known != host.content(for: conv) { out.append(from) }
            }
        }
        return out
    }

    // MARK: - Data source

    func numberOfSections(in tableView: UITableView) -> Int { ChatListSection.allCases.count }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        guard let s = ChatListSection(rawValue: section) else { return 0 }
        return state.ids(in: s).count
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let s = ChatListSection(rawValue: indexPath.section)
        let reuseId = s == .people ? ChatListCell.personReuseId : ChatListCell.reuseId
        let cell = tableView.dequeueReusableCell(withIdentifier: reuseId, for: indexPath)
        guard let c = cell as? ChatListCell, let s,
              let id = state.ids(in: s)[safe: indexPath.row],
              let host
        else { return cell }

        let p = host.parent
        c.backgroundColor = .clear

        // ⛔ A STRANGER FROM THE SEARCH, NOT A CHAT. Its own reuse identifier, because a cell that
        // has held a `ChatRow` hosting configuration and is then handed a person's is a different
        // view tree in the same cell — which is exactly the case their own comment warns about when
        // it refuses to `reconfigureRows` across a section whose cell type may have changed.
        if s == .people {
            guard let u = host.person(id) else { return cell }
            configuredPeople[id] = u
            c.contentConfiguration = UIHostingConfiguration { p.personRow(u) }.margins(.all, 0)
            // He set `selectionDisabled(true)` on this row in SwiftUI: a stranger is not something
            // you can tick and then archive.
            c.selectionStyle = .default
            return c
        }

        if id == ActivityStore.rowId {
            configureActivityCell(c)
            if !tableView.isEditing { tableView.deselectRow(at: indexPath, animated: false) }
            return c
        }
        if ChatListDoor.isDoor(id), let door = p.doors.first(where: { $0.id == id }) {
            configureDoorCell(c, door)
            tableView.deselectRow(at: indexPath, animated: false)
            return c
        }

        guard let conv = host.conversation(id) else { return cell }
        configureChatCell(c, id: id, content: host.content(for: conv))
        // Outside Select mode no row is ever built selected (nothing is held; see `didSelectRowAt`).
        if !tableView.isEditing { tableView.deselectRow(at: indexPath, animated: false) }
        return c
    }

    /// The ONE place a chat cell's content is built, so `cellForRowAt` and the in-place refresh
    /// cannot drift apart.
    ///
    /// ⚠️ `UIHostingConfiguration`, so the ROW ITSELF is still the SwiftUI `ChatRow` we already have.
    /// Nothing about how a row looks moved to UIKit here — only how rows are arranged and animated.
    ///
    /// ⚠️ THE HOSTING CONFIGURATION'S TYPE IS THE SAME ON EVERY CALL, which is what makes the
    /// in-place refresh work rather than merely not crash: UIKit hands the new configuration to the
    /// EXISTING content view, so SwiftUI updates the row in place and the row's own `@State` — the
    /// typing self-expire and the clock tick that ages "14:03" into "Yesterday" — survives. A
    /// different generic type there would rebuild the view and reset both, which is the other reason
    /// a stranger's row has its own reuse identifier.
    private func configureChatCell(_ cell: ChatListCell, id: String, content: ChatRowContent) {
        configured[id] = content
        let me = host?.parent.me ?? ""
        let dark = host?.parent.dark ?? false
        // ⛔ THE TAP READS THE COORDINATOR, NOT THE CAPTURED STRUCT. `host` is a reference and its
        // `parent` is replaced on every SwiftUI pass; the struct is a value frozen at build time. A
        // closure that captured the struct kept whatever `selecting` was true when the cell was
        // built, so a row built BEFORE Edit was tapped opened the person's story instead of ticking
        // the row — the SwiftUI list guarded that twice and neither guard survived the port.
        let coordinator = host
        let conv = content.conv
        cell.contentConfiguration = UIHostingConfiguration {
            ChatRow(conv: conv, me: me, dark: dark,
                    onCall: content.onCall,
                    storySeen: content.storySeen,
                    onStoryTap: { coordinator?.parent.onStoryTap(conv) },
                    draft: content.draft,
                    voiceDraftSecs: content.voiceDraftSecs,
                    voiceUnplayed: content.voiceUnplayed)
                .equatable()   // the row's own skip-rebuild test, kept — see `ChatRow.==`
        }
        .margins(.all, 0)
        cell.selectionStyle = .default
    }

    /// The Activity row: not a conversation, so it has its own small builder. Same height and
    /// two-line reserve as a chat row, so the in-place refresh stays safe.
    /// The Activity row painted again (its muted bell changed).
    func refreshActivityRow() {
        for ip in tableView.indexPathsForVisibleRows ?? [] where rowId(at: ip) == ActivityStore.rowId {
            if let cell = tableView.cellForRow(at: ip) as? ChatListCell { configureActivityCell(cell) }
        }
    }

    private func configureActivityCell(_ cell: ChatListCell) {
        let summary = host?.parent.activity
        let dark = host?.parent.dark ?? false
        configuredActivity = summary
        ActivityMute.shared.loadIfNeeded()   // the muted bell (a live listener per account, audit 2026-11-26)
        cell.contentConfiguration = UIHostingConfiguration {
            ActivityChatRow(summary: summary, dark: dark)
        }
        .margins(.all, 0)
        cell.selectionStyle = .default
    }

    /// ⛔ THEIR `updateCellContent`, AND THE PORT WAS BROKEN WITHOUT IT. See `ChatRowContent` for the
    /// five things that silently stopped working.
    ///
    /// Walks only the rows that are actually on screen, compares each one's content with what its
    /// cell was last given, and re-configures the ones that differ — straight onto the live cell,
    /// never through `reloadRows` or `reconfigureRows`. That is their choice and their stated reason
    /// ("to avoid what can be a disruptive re-layout of the chat list"), and here it is also what
    /// makes this safe to run immediately after a pin: assigning a cell's configuration is not a
    /// table operation, so it cannot interrupt the transaction's animation the way `reloadSections`
    /// did.
    ///
    /// ⚠️ SAFE ONLY BECAUSE THE ROW'S HEIGHT CANNOT CHANGE. Every row reserves exactly two preview
    /// lines whatever its preview is (the hidden two-line label in `ChatRow`), so new content can
    /// never want a different height, and the table is never told about a size it does not know. If
    /// that reserve is ever removed, this has to become `reconfigureRows` and the pin animation has
    /// to be re-checked.
    func refreshVisibleContent() {
        // The fence — see `apply`. A refresh asked for mid-flight is owed, not dropped: the content
        // that prompted it is real, it just may not be painted onto a row that is still moving.
        guard !isAnimatingRows else { return }
        guard let host else { return }
        let p = host.parent
        // A theme flip changes every row and is not part of any row's content value.
        let themeChanged = configuredDark != p.dark
        configuredDark = p.dark

        for ip in tableView.indexPathsForVisibleRows ?? [] {
            guard let s = ChatListSection(rawValue: ip.section),
                  let id = state.ids(in: s)[safe: ip.row],
                  let cell = tableView.cellForRow(at: ip) as? ChatListCell
            else { continue }
            // 2026-09-27 audit: a stranger's row was skipped here outright, so a name or photo that
            // finished loading while the row was on screen stayed stale until it scrolled away and
            // back. Tracked the same way a chat row is, by what the cell was last handed.
            if s == .people {
                guard let u = host.person(id), configuredPeople[id] != u else { continue }
                configuredPeople[id] = u
                cell.contentConfiguration = UIHostingConfiguration { p.personRow(u) }.margins(.all, 0)
                continue
            }
            if id == ActivityStore.rowId {
                if themeChanged || configuredActivity != p.activity { configureActivityCell(cell) }
                continue
            }
            if ChatListDoor.isDoor(id) {
                if let door = p.doors.first(where: { $0.id == id }),
                   themeChanged || configuredDoors[id] != door { configureDoorCell(cell, door) }
                continue
            }
            guard let conv = host.conversation(id) else { continue }
            let fresh = host.content(for: conv)
            guard themeChanged || configured[id] != fresh else { continue }
            configureChatCell(cell, id: id, content: fresh)
        }
    }

    // MARK: - Row height

    /// ⛔ A CHAT ROW'S HEIGHT IS ARITHMETIC, NOT A SELF-MEASUREMENT — his report, 2026-09-05, off
    /// build 733: "when swiping through the chats, the text and chat cells overlap each other".
    ///
    /// `rowHeight = .automaticDimension` plus an `estimatedRowHeight` is what caused it. A
    /// self-sizing table lays every row out at the ESTIMATE first and corrects it afterwards, and
    /// inside a `beginUpdates`/`endUpdates` block holding deletes, inserts and a `moveRow` those
    /// corrections land against offsets the same transaction is already moving. A pin re-sorts the
    /// list, so the pin is the action that shows it worst: two rows correcting toward the same y and
    /// drawing on top of each other.
    ///
    /// ⛔ THIS FILE HAS NOW CARRIED TWO WRONG CLAIMS ABOUT THEIR ROW HEIGHTS. Here is the checked
    /// one, and how it was checked, so a third is not written.
    ///
    /// ⚠️ THE FIRST WRONG CLAIM said their `heightForRowAt` measures conversation rows through a
    /// `measureConversationCell` with a one-value cache. ⚠️ THE SECOND WRONG CLAIM, written on
    /// 2026-09-09 to "correct" the first, said their data source has no `heightForRowAt` at all and
    /// that their rows self-size. **The first was right and the second was written from a TRUNCATED
    /// FETCH** — `gh api ... --raw` returned 431 lines of a 997-line file and the reader drew a
    /// conclusion from what was in front of them. Check `wc -l` against the API's own byte count
    /// before believing any fetch of their source.
    ///
    /// WHAT THEY ACTUALLY DO, from the complete file: `CLVTableDataSource.heightForRowAt` returns
    /// `automaticDimension` for their non-conversation rows only, and `measureConversationCell` for
    /// the pinned and unpinned sections. That measures ONE cell and stores the answer in a single
    /// `CGFloat?` on the view state, handing the same number to every conversation row. The
    /// `rowHeight = .automaticDimension` and `estimatedRowHeight = 60` on their view controller are
    /// the fallback their other sections use. They implement no `estimatedHeightForRowAt`.
    ///
    /// ⛔ SO OURS IS THE SAME DESIGN, ARRIVED AT DIFFERENTLY: one number for every chat row, cached,
    /// invalidated only by the thing that can move it. Theirs measures it once; ours computes it,
    /// because a measurement needs a cache that can go stale behind you and arithmetic does not.
    ///
    /// We do implement `estimatedHeightForRowAt`, and that is a real and deliberate addition: our
    /// row is a SwiftUI `ChatRow` inside a `UIHostingConfiguration`, which reports its size back
    /// asynchronously, so leaving the estimate to the table's own 80 would let a first layout land
    /// at the wrong height inside a transaction that is already moving rows. That is his overlap.
    ///
    /// ⚠️ ONE NUMBER FOR EVERY CHAT ROW IS RIGHT HERE FOR THE SAME REASON IT IS RIGHT FOR THEM: the height
    /// cannot vary with the content. `ChatRow` reserves exactly two preview lines whatever the
    /// preview turns out to be — the hidden `Text(" \n ")` in the same style — so nothing a message
    /// can contain moves it, and only the phone's text size does. So the number is computed rather
    /// than measured, exactly as `ChatListSectionHeader.height(for:)` already computes the heading's,
    /// and for the same reason: a measurement needs a cache that can go stale behind you, and
    /// arithmetic does not.
    ///
    /// The two columns, both sets of numbers taken from `ChatRow`'s own body:
    ///
    ///     avatar column = 56 + 12 + 12                     (`avatarStackConfig`, vMargin 12) = 80
    ///     text column   = 7 + headline + 1 + 2 × subheadline + 9
    ///                     ↑   ↑         ↑   ↑                 ↑
    ///                     │   the name  │   the two reserved preview lines
    ///                     │             the VStack's spacing of 1
    ///                     `vStackConfig` margins — 7 above and 9 below, asymmetrical on purpose
    ///
    /// The row is the taller of the two: 80 at the default text size, and the text column above it.
    /// Each line height is `ceil`ed before it is added, so the sum can never land a fraction of a
    /// point short of the label it has to hold.
    private static let avatarSide: CGFloat = 56
    private static let avatarVMargin: CGFloat = 12
    private static let textTopMargin: CGFloat = 7
    private static let textBottomMargin: CGFloat = 9
    private static let nameToPreviewSpacing: CGFloat = 1
    private static let reservedPreviewLines: CGFloat = 2

    /// The cached answer. Cleared on a text-size change and nowhere else, because nothing else can
    /// move it. Named after their `conversationCellHeightCache` only by analogy — see the correction
    /// above; theirs is not a data-source height.
    private var chatRowHeight: CGFloat?

    private func conversationRowHeight() -> CGFloat {
        if let h = chatRowHeight { return h }
        let headline = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traitCollection)
        let subheadline = UIFont.preferredFont(forTextStyle: .subheadline, compatibleWith: traitCollection)
        let avatarColumn = Self.avatarSide + Self.avatarVMargin * 2
        let textColumn = Self.textTopMargin
            + ceil(headline.lineHeight)
            + Self.nameToPreviewSpacing
            + Self.reservedPreviewLines * ceil(subheadline.lineHeight)
            + Self.textBottomMargin
        let h = max(avatarColumn, textColumn)
        chatRowHeight = h
        return h
    }

    func tableView(_ tableView: UITableView, heightForRowAt indexPath: IndexPath) -> CGFloat {
        // ⚠️ A STRANGER'S ROW STAYS SELF-SIZING, deliberately. It is a different cell holding a view
        // this file does not own (`personRow`, handed in from the screen), so its height is not ours
        // to compute — and it is the one section that never takes part in the pin transaction: a
        // person from the search is inserted and removed with the query and never moves between
        // sections, so the estimate-then-correct pass it costs cannot collide with anything.
        guard ChatListSection(rawValue: indexPath.section) != .people else {
            return UITableView.automaticDimension
        }
        return conversationRowHeight()
    }

    /// ⚠️ THE ESTIMATE HAS TO BE THE SAME NUMBER, or the bug comes back for the rows that are off
    /// screen. With a non-zero `estimatedRowHeight` set on the table, UIKit asks `heightForRowAt`
    /// only for the rows it is about to show and uses the estimate for everything else — so a row
    /// that scrolls or animates into view would still arrive at 80 and then correct. Answering with
    /// the real height here means there is nothing to correct for a chat row, ever.
    func tableView(_ tableView: UITableView, estimatedHeightForRowAt indexPath: IndexPath) -> CGFloat {
        guard ChatListSection(rawValue: indexPath.section) != .people else { return 80 }
        return conversationRowHeight()
    }

    // MARK: - Swipes

    /// ⛔ THEIR ORDER, READ FROM `ThreadContextualActionProvider`: leading is READ-STATE then
    /// PIN-STATE; trailing is ARCHIVE, DELETE, MUTE. Ours was pin alone on the left and
    /// archive/mute/delete on the right — so mark-unread did not exist, and delete and mute were
    /// swapped against theirs.
    ///
    /// ⚠️ A `UISwipeActionsConfiguration`'s array reads OUTWARDS FROM THE EDGE, which is why their
    /// list looks reversed on screen: the first element is the one nearest the edge you dragged
    /// from. Writing them in their order and letting UIKit place them is what keeps the two apps'
    /// muscle memory the same.
    /// ⚠️ FALSE FOR A STRANGER, AND IT BUYS TWO THINGS AT ONCE. `canEditRowAt` gates the swipe
    /// platter AND the Select-mode circle, which is exactly the pair the SwiftUI row expressed as
    /// "no `swipeActions`" plus `.selectionDisabled(true)`. There is nothing to archive, mute or
    /// delete about somebody you have never spoken to.
    func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
        // The Activity row swipes (Pin only) but has no Select circle: not editable in Select mode.
        // `parent.selecting`, not `isEditing`, which a swipe itself turns on.
        if rowId(at: indexPath) == ActivityStore.rowId { return !(host?.parent.selecting ?? false) }
        if let id = rowId(at: indexPath), ChatListDoor.isDoor(id) {
            // The archive door swipes (Hide only, owner 2026-11-29); no circle, no other door swipes.
            return id == ChatListDoor.archiveId && !(host?.parent.selecting ?? false)
        }
        return ChatListSection(rawValue: indexPath.section) != .people
    }

    func tableView(_ tableView: UITableView,
                   leadingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        // The Activity row (owner 2026-11-09): Pin / Unpin alone, drawn as the chats' pin action.
        if rowId(at: indexPath) == ActivityStore.rowId, let p = host?.parent {
            let pinned = p.activityPinned
            let pin = UIContextualAction(style: .normal, title: pinned ? "Unpin" : "Pin") { _, _, done in
                p.onToggleActivityPin(); done(true)
            }
            pin.image = pinned ? ChatListIcon.symbol("pin.slash.fill") : ChatListIcon.symbol("pin.fill")
            pin.backgroundColor = .systemOrange
            return UISwipeActionsConfiguration(actions: [pin])
        }
        if rowId(at: indexPath) == ChatListDoor.archiveId { return UISwipeActionsConfiguration(actions: []) }
        guard let c = conversation(at: indexPath), let p = host?.parent else { return nil }
        let read = UIContextualAction(style: .normal, title: c.hasUnreadMark(p.me) ? "Read" : "Unread") { _, _, done in
            p.onToggleRead(c); done(true)
        }
        // His own drawings (owner 2026-10-17), through the sizer so they keep the symbols' size.
        read.image = ChatListIcon.asset(c.hasUnreadMark(p.me) ? "ic_swipe_read" : "ic_swipe_unread")
        read.backgroundColor = .systemBlue

        let pinned = c.isPinned(p.me)
        let pin = UIContextualAction(style: .normal, title: pinned ? "Unpin" : "Pin") { _, _, done in
            p.onTogglePin(c); done(true)
        }
        // ⛔ OUR OWN DRAWING FOR PIN, NOT `pin.fill` — it is the mark he sent for this swipe, and the
        // SwiftUI list used it here (`MenuIcon("ic_pin_menu")`). The port had quietly substituted the
        // SF Symbol, which is the same idea drawn by somebody else.
        //
        // ⛔ AND IT HAS TO BE GIVEN A SIZE, WHICH IS HIS 2026-09-05 REPORT: the pin drew far bigger
        // than the envelope on the platter beside it. `ic_pin_menu.svg` is authored at 64pt and a
        // `UIContextualAction` draws the image it is handed at the size it is handed, while the
        // symbols around it arrive already sized at the body text style. `ChatListIcon` redraws the
        // asset into the symbols' own measured box and re-marks it as a template, which is also what
        // makes the platter tint it white — an asset left in its own colours is a black pin on
        // orange, and black on black in the dark.
        pin.image = pinned ? ChatListIcon.symbol("pin.slash.fill")
                           : ChatListIcon.symbol("pin.fill")
        pin.backgroundColor = .systemOrange

        return UISwipeActionsConfiguration(actions: [read, pin])
    }

    func tableView(_ tableView: UITableView,
                   trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
        // The Activity row: nothing on this side (an empty set, so UIKit adds no default Delete).
        // Swipe left on it: Mute / Unmute only (owner 2026-11-10), the same bells and colour as a chat's.
        if rowId(at: indexPath) == ActivityStore.rowId {
            let muted = ActivityMute.shared.muted
            let mute = UIContextualAction(style: .normal, title: muted ? "Unmute" : "Mute") { [weak self] _, _, done in
                ActivityMute.shared.set(!muted)
                done(true)
                DispatchQueue.main.async { self?.refreshActivityRow() }
            }
            mute.image = ChatListIcon.asset(muted ? "ic_bell" : "ic_bell_off")
            mute.backgroundColor = .systemIndigo
            let cfg = UISwipeActionsConfiguration(actions: [mute])
            cfg.performsFirstActionWithFullSwipe = false
            return cfg
        }
        // ⛔ THE ARCHIVED CHATS ROW HIDES (owner 2026-11-29, the reference app's way): swipe left,
        // the row collapses away through the normal diff (its door leaves `doors`). It comes back
        // with a pull down past the top of the list, or from the filter menu. Per phone.
        if rowId(at: indexPath) == ChatListDoor.archiveId, let p = host?.parent {
            let hide = UIContextualAction(style: .normal, title: "Hide") { _, _, done in
                done(true)
                DispatchQueue.main.async { p.onHideArchiveDoor() }
            }
            hide.image = ChatListIcon.symbol("eye.slash.fill")
            hide.backgroundColor = .systemGray
            let cfg = UISwipeActionsConfiguration(actions: [hide])
            cfg.performsFirstActionWithFullSwipe = true
            return cfg
        }
        guard let c = conversation(at: indexPath), let p = host?.parent else { return nil }
        let archive = UIContextualAction(style: .normal, title: "Archive") { _, _, done in
            p.onArchive(c); done(true)
        }
        // ⛔ THE SOLID DRAWING, `ic_archive_fill` — the SwiftUI swipe used it and its note says it is
        // "the one he sent for the swipe specifically". `ic_archive` (the outline) is the MENU's, and
        // the two are not interchangeable.
        //
        // ⚠️ THROUGH THE SAME SIZER AS THE PIN, THOUGH HE DID NOT REPORT THIS ONE. Its artwork is
        // authored at 24 rather than 64, which is near enough to a symbol that nobody has noticed it
        // — but "near enough" and "the same" are different, and now that the pin beside it is exact
        // this one would be the odd platter. Nothing else about it changes.
        archive.image = ChatListIcon.asset("ic_archive_fill")
        archive.backgroundColor = .systemGray

        // ⚠️ `.destructive` ON DELETE, AND IT IS NOT ONLY THE COLOUR. A destructive contextual
        // action is the one a FULL swipe performs, and it is the one UIKit animates the row out on.
        // Ours was destructive too; the difference is that it now sits where theirs does.
        // ⛔ `done(false)`, NOT `done(true)`, AND IT IS A CORRECTNESS BUG RATHER THAN A STYLE
        // CHOICE — audit, 2026-09-11. `onDelete` does not delete anything; it raises the app's
        // confirmation alert (`pendingDelete = $0` at the call site). Passing `true` to a
        // `.destructive` action tells UIKit the row HAS BEEN REMOVED, so it collapses the row on the
        // spot, before the alert has been answered — and on Cancel the table and the data source
        // disagree about how many rows the section has, which is the classic setup for the
        // "number of rows after the update must be equal to…" crash on the next diff.
        //
        // `false` means "I handled the tap, put the platter back": the platter closes, the row stays,
        // and the real removal arrives through the normal snapshot diff if he confirms.
        let del = UIContextualAction(style: .destructive, title: "Delete") { _, _, done in
            p.onDelete(c); done(false)
        }
        del.image = ChatListIcon.symbol("trash.fill")

        // 2026-09-24 audit: an already-muted chat said "Mute" here while its long-press menu said
        // "Unmute". It now reads the same state the menu reads.
        // Owner, 2026-09-30: the swipe button is a plain toggle. One tap mutes (Always), the next
        // unmutes; no duration list. The timed choices stay in the long-press menu.
        let muted = c.isMuted(p.me, now: Date().timeIntervalSince1970 * 1000)
        let mute = UIContextualAction(style: .normal, title: muted ? "Unmute" : "Mute") { _, _, done in
            if muted {
                Task { await ChatService.setMute(c.id, until: 0) }
            } else {
                p.onMute(c)
            }
            done(true)
        }
        // The profile's own bells (owner 2026-10-17: "use the icons you used in profile"), same size.
        mute.image = ChatListIcon.asset(muted ? "ic_bell" : "ic_bell_off")
        mute.backgroundColor = .systemIndigo

        let cfg = UISwipeActionsConfiguration(actions: [archive, del, mute])
        // ⛔ NO FULL-SWIPE DELETE. Theirs leaves `performsFirstActionWithFullSwipe` at its default,
        // where the first trailing action is ARCHIVE — a full swipe archives, which is undoable.
        // Ours must not let a long drag delete a conversation with no confirmation; `onDelete`
        // raises the app's own alert, so the guard is really in the closure, and this line says the
        // gesture is deliberate rather than inherited.
        cfg.performsFirstActionWithFullSwipe = true
        return cfg
    }

    // MARK: - Long press

    /// ⛔ A REAL `UIContextMenuConfiguration`, WITH THE PEEK AS ITS PREVIEW — the same shape theirs
    /// uses (`contextMenuConfigurationForRowAt` with a `previewProvider` and an `actionProvider`).
    ///
    /// ⚠️ THE IDENTIFIER IS THE CHAT'S ID, deliberately, and theirs is too. UIKit hands the identifier
    /// back when the menu is dismissed, and a menu whose row has moved underneath it — which this
    /// list does on every new message — can only find its way home if it can say WHICH chat it was.
    func tableView(_ tableView: UITableView,
                   contextMenuConfigurationForRowAt indexPath: IndexPath,
                   point: CGPoint) -> UIContextMenuConfiguration? {
        guard let c = conversation(at: indexPath), let p = host?.parent else { return nil }
        return UIContextMenuConfiguration(identifier: c.id as NSString,
                                          previewProvider: { p.peek(c) },
                                          actionProvider: { _ in UIMenu(children: p.menuActions(c)) })
    }

    /// ⛔ A TAP ON THE PREVIEW OPENS THE CHAT — the reference app's `willPerformPreviewActionForMenuWith`
    /// (read from its source, 2026-09-27): the menu dismisses and the chat is opened the ordinary way,
    /// without animation, so the preview becomes the chat instead of closing onto the list. Nothing
    /// here handled it before, so a tap on the preview did nothing but close the menu.
    func tableView(_ tableView: UITableView,
                   willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
                   animator: UIContextMenuInteractionCommitAnimating) {
        guard let id = configuration.identifier as? String, let host,
              let c = host.conversation(id) else { return }
        animator.preferredCommitStyle = .dismiss
        animator.addAnimations {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { host.parent.onOpen(c) }
        }
    }

    /// ⛔ THE ROW LETS GO OF ITS HIGHLIGHT WHEN THE MENU CLOSES — owner, 2026-09-11: "when I long
    /// press, the highlight is locked, never gone".
    ///
    /// ⚠️ NOTHING WAS CLEARING IT. A long press highlights the row, UIKit raises the menu, and this
    /// table implemented the configuration and neither of the two interaction callbacks — so when
    /// the menu was dismissed the cell was never told to re-resolve. `updateConfiguration` is only
    /// asked when the state MOVES, and a highlight that UIKit stops tracking without a touch-up
    /// leaves it exactly where it was: a grey row, for the rest of the visit, with no gesture that
    /// puts it back. That is the full-width grey band in his screenshot.
    ///
    /// ⚠️ IN THE ANIMATOR'S COMPLETION, NOT ON THE CALL ITSELF. The dismissal is animated and the
    /// cell is still part of it while it runs; asking for a fresh configuration mid-flight would
    /// clear the grey under the preview as it flies home, which is a second visible glitch in place
    /// of the first. `addCompletion` is the moment the menu is really gone.
    ///
    /// ⚠️ EVERY VISIBLE CELL, NOT THE ONE THE MENU CAME FROM. The identifier names a CHAT, and this
    /// list re-sorts under an open menu whenever a message arrives, so the row that was pressed may
    /// not be at that index any more — and a stuck highlight is cheap to clear everywhere and
    /// expensive to miss.
    ///
    /// ⛔ CLEAR THE STATE, DO NOT RE-ASK FOR IT. THIS IS THE SECOND ATTEMPT AND THE FIRST ONE'S
    /// MISTAKE IS THE WHOLE LESSON — he reported the same grey band again on 2026-09-11.
    ///
    /// That attempt called `setNeedsUpdateConfiguration()` here, on the reasoning that the cell had
    /// never been asked to re-resolve. It HAD been asked, by this very line, and it answered with
    /// the same grey — because `setNeedsUpdateConfiguration` only makes UIKit ask the cell what it
    /// looks like in the state it is in, and the stuck state IS `isHighlighted == true`. Asking a
    /// question again does not change its answer. `updateConfiguration(using:)` faithfully painted
    /// the highlight it was told the row still had.
    ///
    /// `setHighlighted(false, …)` changes the fact instead of re-reading it, and the configuration
    /// update follows on its own because the state actually moved. `setSelected` goes with it for
    /// the dismissal that leaves a row selected rather than highlighted; that one paints nothing
    /// today, but it is the same stuck-state family and free to clear here.
    func tableView(_ tableView: UITableView,
                   willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
                   animator: (any UIContextMenuInteractionAnimating)?) {
        // ⚠️ THE TYPE IS STATED AND THE OPTIONAL IS UNWRAPPED BY A `guard`, NOT BY CHAINING.
        // `tableView?.visibleCells.forEach { … }` makes the closure's result `()?` — an OPTIONAL
        // Void — so the whole thing infers as `() -> ()?` and will not convert to the `() -> Void`
        // that `addCompletion` wants. It reads as a Void body and is not one.
        let clear: () -> Void = { [weak tableView] in
            guard let tableView else { return }
            for cell in tableView.visibleCells {
                cell.setHighlighted(false, animated: false)
                // ⛔ NOT IN SELECT MODE — audit, 2026-09-11. In Select mode the selection is the
                // TICK, and `UITableViewCell.setSelected` moves only the cell: it does not touch
                // `tableView.indexPathsForSelectedRows`. So `syncTicks` still saw every row's table
                // state matching the app's set, found nothing to do, and never repainted them — the
                // circles went empty on every visible row while the toolbar still said "3 Selected",
                // and Archive or Delete then acted on chats that looked unticked.
                if !tableView.isEditing { cell.setSelected(false, animated: false) }
            }
        }
        // The timing above was never the problem and is kept: in the completion when there is an
        // animator, because clearing mid-flight would take the grey out from under the preview as it
        // flies home, and immediately when there is none to wait for.
        if let animator { animator.addCompletion(clear) } else { clear() }
    }

    /// ⛔ THE PREVIEW FLIES HOME TO WHERE THE CHAT IS NOW — the reference app's own answer, read from
    /// its chat list source (`previewForDismissingContextMenuWithConfiguration`), 2026-09-27. Owner:
    /// "when I pin or unpin from the menu it happens late".
    ///
    /// ⚠️ WHAT THIS REPLACES. A pin moves the pressed row to another section while the menu is still
    /// closing. The first build of the menu drew that as an empty row under "Pinned"; the next one
    /// held every list update until the preview had landed, which is the lateness he timed: the pin
    /// only started after the menu had finished closing. The reference does neither. It lets the
    /// list update at once and hands the menu a dismissal target at the row's CURRENT index path,
    /// found by the configuration's identifier (the chat id), with a CLEAR background so no opaque
    /// empty row is left behind if the row moves under the flight.
    func tableView(_ tableView: UITableView,
                   previewForDismissingContextMenuWithConfiguration configuration: UIContextMenuConfiguration
    ) -> UITargetedPreview? {
        guard let id = configuration.identifier as? String,
              let ip = state.indexPath(of: id),
              let cell = tableView.cellForRow(at: ip) else { return nil }
        let frame = tableView.rectForRow(at: ip)
        let target = UIPreviewTarget(container: tableView, center: CGPoint(x: frame.midX, y: frame.midY))
        let params = UIPreviewParameters()
        params.backgroundColor = .clear
        return UITargetedPreview(view: cell, parameters: params, target: target)
    }

    /// ⛔ A SWIPE LEAVES THE SAME STUCK GREY, AND IT IS THE THIRD REPORT OF ONE — owner, 2026-09-11:
    /// "still sometime highlight is not hidden, is locked", photographed on a row with no swipe open
    /// and no menu up.
    ///
    /// ⚠️ THE MENU WAS ONLY ONE OF THE WAYS A TOUCH CAN END WITHOUT A TOUCH-UP. `UITableView`
    /// highlights a row the instant a finger lands and clears it when the finger lifts — but a
    /// finger that turns into a SWIPE never lifts on the row: the pan takes the touch, the platter
    /// opens and closes, and the cell is left holding `isHighlighted == true`. Nothing re-asked it
    /// afterwards, and `updateConfiguration(using:)` then faithfully paints the highlight the state
    /// still claims, which is the whole lesson written above the menu's version of this.
    ///
    /// `didEndEditingRowAt` is UIKit's own "the swipe is finished, however it finished" — it fires
    /// for a completed action, a cancelled drag and a platter closed by scrolling away, which is
    /// exactly the set of paths a one-off reset in a completion handler would have missed.
    ///
    /// Every visible cell rather than the one index: this list re-sorts under an open swipe whenever
    /// a message arrives, so the row that was swiped may not be at that index by now. `indexPath` is
    /// optional here for the same reason and is deliberately not consulted.
    func tableView(_ tableView: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
        // ⚠️ NOT WHILE A FINGER IS STILL DOWN. This fires on every path that closes a platter,
        // including `apply`'s own `setEditing(false, …)` on an ordinary re-sort — so with a row
        // swiped open, pressing a DIFFERENT row closes the first platter, lands here, and used to
        // wipe the press fill out from under the finger that was still holding the second row. A
        // highlight is only "stuck" when nothing is touching the table; while it is tracking, UIKit
        // owns that state and clears it itself on lift.
        guard !tableView.isTracking else { return }
        clearStuckHighlights(in: tableView)
    }

    /// The other way a touch dies without a lift: it becomes a scroll. Same fact-changing fix, same
    /// reasoning as the swipe above — and free, because a drag that started from no highlight clears
    /// nothing.
    /// The state that arrived while a finger was down — see the guard in `apply`. Whole snapshots,
    /// so a later one simply replaces an earlier one and the list never replays a backlog.
    private var deferredState: (ChatListRenderState, Bool)?

    /// ⛔ TRUE FROM `viewWillAppear` UNTIL THE ARRIVAL HAS SETTLED — audit, 2026-09-11. Two separate
    /// things read it, and both were causing his "looks like the UI is rebuilding":
    ///
    ///   • `apply` defers, because `updateUIViewController` fires TWICE across a pop (once when the
    ///     path changes, once when the header icons flip back) and each pass hands every visible
    ///     cell a fresh hosting configuration while UIKit is animating the transition snapshot;
    ///   • the table's self-sizing footer stops recomputing, because the safe area moves every frame
    ///     of a pop and the footer was reassigning `tableFooterView` — and therefore `contentSize` —
    ///     once per frame. A shrinking content size makes UIKit CLAMP `contentOffset`, which is an
    ///     unanimated jump nothing here ever restores.
    ///
    /// The drag guard could not cover either: during a pop the table is neither dragging nor
    /// decelerating, so both went straight through.
    private var isInTransition = false {
        didSet {
            guard isInTransition != oldValue else { return }
            holdFooterIfNeeded()
            if !isInTransition { flushDeferredState() }
        }
    }

    private func holdFooterIfNeeded() {
        (tableView as? ChatListSelfSizingTable)?.suspendFooterUpdates = isInTransition || searchHold
        (tableView as? ChatListSelfSizingTable)?.searchInFlight = searchHold
    }

    /// Scrolling has genuinely stopped: put the newest state on screen.
    ///
    /// ⚠️ ALL THREE END POINTS, because a scroll can finish three ways and only covering one leaves
    /// the list stale until the next unrelated render. A drag released with no throw ends at
    /// `didEndDragging(decelerate: false)`; a flick ends at `didEndDecelerating`; a programmatic
    /// scroll ends at `didEndScrollingAnimation`.
    /// `afterFlight` (2026-09-24 audit): the replay of a snapshot that waited for a row transaction
    /// to land, not for a scroll to stop. That change happened in front of him, so it keeps the
    /// animation it arrived with; the "never animate" rule below is for the scroll catch-up only.
    private func flushDeferredState(afterFlight: Bool = false) {
        // Called on every gate this file tracks clearing (drag, decelerate, transition, menu), so
        // it is also the right place to pay off a text-size reload one of those gates deferred. See
        // `reloadForTextSizeChange`.
        flushTextSizeReloadIfNeeded()
        guard let (pending, wantsAnimation) = deferredState else { return }
        deferredState = nil
        if afterFlight {
            apply(state: pending, animated: wantsAnimation)
            settleListSwitch()   // a folder switch that waited for the flight
            if let selected = host?.parent.selection { syncTicks(selected: selected) }
            return
        }
        // Never animate the catch-up. The rows moved while he was scrolling and the reason for the
        // move is already off screen; a spring here would draw attention to a rearrangement he did
        // not ask to watch.
        //
        // ⚠️ FLATLY `false`, WHICH IS WHAT THE LINE ABOVE ALWAYS MEANT. It used to read
        // `animated && !tableView.isDecelerating`, and both halves were already decided: every
        // caller of `apply` hard-codes `animated: true`, and all three flush points are scroll-END
        // delegates where `isDecelerating` is false by definition. So the comment said "never" and
        // the code said "always", and he watched the list reshuffle after every flick.
        apply(state: pending, animated: false)
        settleListSwitch()   // a folder switch that waited for the scroll or the transition
        // 2026-09-24 audit: `updateUIViewController` put the ticks back after the diff it ran, but
        // that diff was the deferred one, so a re-sort replayed here left a ticked chat unticked
        // while the toolbar still counted it. `syncTicks` defers itself if rows are moving.
        if let selected = host?.parent.selection { syncTicks(selected: selected) }
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        // A pull down well past the top brings a hidden Archived Chats row back (owner 2026-11-29).
        if let p = host?.parent, p.archiveDoorHidden, p.archiveDoorCanShow, !p.selecting, !searchCoversList,
           scrollView.contentOffset.y + restingTop() < -Self.archivePullDistance {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            DispatchQueue.main.async { p.onShowArchiveDoor() }
        }
        guard !decelerate else { return }   // the flick is still running; wait for it
        ListAvatarVideos.shared.noteScrollEnded()
        flushDeferredState()
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        ListAvatarVideos.shared.noteScrollEnded()
        flushDeferredState()
    }
    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        ListAvatarVideos.shared.noteScrollEnded()
        flushDeferredState()
    }
    /// The status-bar tap. It ends in `didEndScrollingAnimation` on its own, but only when the list
    /// was not already at the top — so it needs its own flush for the case where nothing moves.
    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        ListAvatarVideos.shared.noteScrollEnded()
        flushDeferredState()
    }

    /// The chat list card holds still on top while the rows scroll (`ChatListCardHeader.pin`).
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let table = scrollView as? UITableView else { return }
        topCardHeader.pin(table)
        // The header band: one comparison, a fade only when the list crosses its top. The same rule
        // as `updateHeaderBand` (`bandScrolled`).
        setHeaderBandShown(bandScrolled(table) && !searchCoversList, animated: true)
        trackPlayerFold(table)
        noteRestingTop()   // the open-field top, for a folder switch (`restingTopInset`)
        ListAvatarVideos.shared.noteScroll(table)   // video pictures: nothing new while moving fast
    }

    /// ⛔ THE PLAYER FOLDS ON SCROLL, NOT THE TAB BAR — owner 2026-11-21. Down folds the player bar
    /// into its round button (`PlayerFoldView`), up or the top opens it (`PlayerBarGate`).
    /// Direction counts only under a finger or its flick, so a programmatic move does nothing; the
    /// rubber band at the end is ignored. Hysteresis (owner 2026-11-22, the change flapped): it
    /// folds after 40 pt of travel down and opens after 20 pt up, so a small back and forth does
    /// nothing. Nothing moves while the list is being reloaded. Cheap per frame: the gate acts
    /// only when the answer changes.
    private var playerFoldLastY: CGFloat = 0
    private var playerFoldTravel: CGFloat = 0
    static let playerFoldDown: CGFloat = 40
    static let playerFoldUp: CGFloat = 20
    private func trackPlayerFold(_ table: UITableView) {
        let y = table.contentOffset.y
        let top = -table.adjustedContentInset.top
        defer { playerFoldLastY = y }
        guard !isApplying else { playerFoldTravel = 0; return }
        if y <= top + 1 {
            playerFoldTravel = 0
            PlayerBarGate.shared.listScrolled(collapse: false)
            return
        }
        guard table.isTracking || table.isDecelerating else { return }
        let end = max(top, table.contentSize.height + table.adjustedContentInset.bottom - table.bounds.height)
        guard y < end else { return }
        let dy = y - playerFoldLastY
        guard dy != 0 else { return }
        if (dy > 0) != (playerFoldTravel > 0) { playerFoldTravel = 0 }
        playerFoldTravel += dy
        if playerFoldTravel > Self.playerFoldDown {
            PlayerBarGate.shared.listScrolled(collapse: true)
        } else if playerFoldTravel < -Self.playerFoldUp {
            PlayerBarGate.shared.listScrolled(collapse: false)
        }
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        guard let table = scrollView as? UITableView else { return }
        clearStuckHighlights(in: table)
    }

    // ⛔ NO PULL-DOWN UNREAD FILTER — owner, 2026-09-25: "when I scroll, the chat list goes to
    // Unread chats, remove that feature". Added 2026-09-24 (a pull past the search bar flipped
    // All <-> Unread); removed whole. Unread stays in the filter menu. Do not bring it back.

    /// 2026-09-24 fix-all #6: the last row of the chats section is about to show, so ask for the
    /// next page of older chats. The repository drops the call when there is none or one is coming.
    /// 2026-09-24 feature-audit: the last CHAT row, whichever section holds it. With every chat on
    /// screen pinned the unpinned section is empty, its "last row" was -1, and nothing could ever
    /// ask for the older chats behind them.
    /// A row off screen: its video picture's player goes at once (`ListAvatarVideos`).
    func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        ListAvatarVideos.shared.release(inside: cell)
    }

    func tableView(_ tableView: UITableView, willDisplay cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        // A channel's posts are on the first frame of its open (owner video 2026-11-30): its store
        // is read into memory, off the main thread, as soon as its row shows. Deduped there.
        // Throttled: not during a fast fling, and at most 3 reads queued, so a tap's own read never
        // waits behind a stack of them.
        if let c = conversation(at: indexPath), c.isChannel, let uid = AuthService.shared.uid,
           !(tableView.isDecelerating && ListAvatarVideos.shared.isMovingFast) {
            ChannelHistoryStore.shared.prewarm(uid: uid, cid: c.id, maxInFlight: 3)
        }
        let last: (section: Int, row: Int)
        if !state.unpinned.isEmpty {
            last = (ChatListSection.unpinned.rawValue, state.unpinned.count - 1)
        } else if !state.pinned.isEmpty {
            last = (ChatListSection.pinned.rawValue, state.pinned.count - 1)
        } else {
            return
        }
        guard indexPath.section == last.section, indexPath.row == last.row else { return }
        host?.parent.onReachEnd()
    }

    /// ⛔ THE GREY ROW, THIRD PASS — owner, 2026-10-06, on 826: open a chat, open the keyboard,
    /// swipe back, the row is still grey. The 826 fix hung on `viewWillAppear`/`viewDidAppear` of
    /// this child controller, and on this path UIKit does not reliably send them to a controller
    /// hosted inside SwiftUI's stack. This one does not ask UIKit: the chat list's own navigation
    /// path going empty is the fact that no chat is open, and with no chat open and no Select mode
    /// nothing in this list may be grey. Acts only on the open → closed edge, so the row still
    /// stays pressed while a chat slides IN.
    private var chatWasOpen = false

    /// Safety net only (2026-10-08): no row is held selected any more (see `didSelectRowAt`), so with
    /// no chat open anything grey that is not under a finger is a leftover and goes.
    /// The chat list card lives in the table header (owner 2026-11-13); see `ChatListCardHeader`.
    private let topCardHeader = ChatListCardHeader()
    func setTopCard(_ card: ChatCard?, dark: Bool) {
        topCardHeader.update(card, table: tableView, presenter: self, dark: dark)
    }

    func setChatOpen(_ open: Bool) {
        defer { chatWasOpen = open }
        guard !open else { return }
        let grey = !(tableView.indexPathsForSelectedRows ?? []).isEmpty
            || tableView.visibleCells.contains { $0.isSelected || $0.isHighlighted }
        if grey, !tableView.isTracking {
            DispatchQueue.main.async { [weak self] in self?.clearGreyRows() }
        }
    }

    private func clearGreyRows() {
        guard !tableView.isEditing else { return }
        for ip in tableView.indexPathsForSelectedRows ?? [] {
            tableView.deselectRow(at: ip, animated: true)
        }
        for cell in tableView.visibleCells where cell.isSelected {
            cell.setSelected(false, animated: true)
        }
        clearStuckHighlights(in: tableView)
    }

    private func clearStuckHighlights(in tableView: UITableView) {
        for cell in tableView.visibleCells where cell.isHighlighted {
            cell.setHighlighted(false, animated: false)
        }
    }

    // MARK: - Headers

    /// Their numbers, read from `CLVTableDataSource.viewForHeaderInSection`: a plain container with
    /// layout margins of 14 above, 16 leading, 8 below and 16 trailing, holding a headline label in
    /// the label colour.
    func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
        guard let s = ChatListSection(rawValue: section), let header = headerViews[s] else {
            return UIView()
        }
        header.title = s.title(pinnedCount: state.titlePinnedCount, unpinnedCount: state.unpinned.count,
                               peopleCount: state.people.count)
        return header
    }

    /// Push the current state's headings onto the two header views without touching the table.
    ///
    /// ⛔ THIS IS WHAT REPLACED `reloadSections`. Called from inside the update transaction, so the
    /// heading that appears because a chat was just pinned appears as part of that chat's flight
    /// rather than as a second animation that interrupts it. The header's HEIGHT still comes from
    /// `heightForHeaderInSection` — UIKit re-asks for it during the block, and the state it reads
    /// was assigned before the block opened — so the section grows and shrinks in the same pass.
    /// `animated`: from an animated row transaction, so the words fade with the rows' flight.
    private func syncHeaderTitles(animated: Bool = false) {
        for s in ChatListSection.allCases {
            headerViews[s]?.setTitle(s.title(pinnedCount: state.titlePinnedCount,
                                             unpinnedCount: state.unpinned.count,
                                             peopleCount: state.people.count),
                                     animated: animated)
        }
    }

    /// "Without returning a header with a non-zero height, a grouped table view will use a default
    /// spacing between sections. We do not want that spacing so we use the smallest possible
    /// height." — their comment, and their rule, applied to both headers and footers.
    func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
        guard let s = ChatListSection(rawValue: section),
              s.title(pinnedCount: state.titlePinnedCount, unpinnedCount: state.unpinned.count,
                      peopleCount: state.people.count) != nil
        else { return .leastNormalMagnitude }
        // ⛔ AN EXPLICIT HEIGHT, NOT `automaticDimension` — see `ChatListSectionHeader.height`. The
        // automatic answer is a CACHED measurement of the header view, and setting the label's text
        // does not invalidate that cache; the heading would then appear late, at whatever moment
        // something unrelated forced a re-measure.
        return ChatListSectionHeader.height(for: traitCollection)
    }

    func tableView(_ tableView: UITableView, viewForFooterInSection section: Int) -> UIView? { UIView() }

    func tableView(_ tableView: UITableView, heightForFooterInSection section: Int) -> CGFloat {
        .leastNormalMagnitude
    }

    // MARK: - Selection

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        // ⛔ IN SELECT MODE A TAP IS A TICK, AND THE ROW STAYS SELECTED. Calling `deselectRow` here
        // unconditionally — which is what the open-a-chat path below wants — would untick the row
        // the finger just ticked, on the same frame, and the list would look like it refuses to
        // select anything. The whole row is the target, which is his rule and theirs: a tick that
        // can only be hit on the circle is a smaller target for no reason.
        if tableView.isEditing {
            // ⛔ A STRANGER MUST NEVER ENTER THE SELECTION SET. `canEditRowAt` being false takes the
            // CIRCLE away but not the selection: with `allowsSelectionDuringEditing` a tap still
            // lands here, and this used to put the person's UID into `selection`. The toolbar then
            // counted it, and Archive or Delete handed that uid to `ChatService` as if it were a
            // conversation id. The SwiftUI row said this with `selectionDisabled(true)` and the
            // meaning has to be restored explicitly, not inferred from the missing circle.
            guard ChatListSection(rawValue: indexPath.section) != .people else {
                tableView.deselectRow(at: indexPath, animated: false)
                return
            }
            // Nor the Activity row: it is not a chat to archive or delete.
            guard let id = rowId(at: indexPath), id != ActivityStore.rowId, !ChatListDoor.isDoor(id) else {
                tableView.deselectRow(at: indexPath, animated: false)
                return
            }
            host?.setSelected(id, true)
            return
        }

        // ⛔ THE ROW IS NEVER HELD SELECTED — owner, 2026-10-08, fifth "grey row stays locked" report:
        // "use Apple's native highlight so it does not lock". Every earlier pass kept the row selected
        // while the chat was open and tried to clear it on the way back (appear, pop, path edge, id
        // rule); each one left some path where the clear never ran. Apple's standard tap behaviour
        // (Settings, Mail lists) holds nothing: the system's own grey shows under the finger and fades
        // out by itself as the chat opens. With no selection kept there is nothing left to get stuck.
        tableView.deselectRow(at: indexPath, animated: true)
        // A chat is about to slide over: no soft bottom edge until the list is back (see
        // `viewWillDisappear`; the black band came at the tap, before the push began).
        tableView.bottomEdgeEffect.isHidden = true
        // A tap that opened nothing leaves the list on screen: the edge comes back by itself.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self, self.view.window != nil else { return }
            self.tableView.bottomEdgeEffect.isHidden = false
        }
        // A stranger from the search opens — and creates — the chat with them.
        if ChatListSection(rawValue: indexPath.section) == .people {
            guard let id = rowId(at: indexPath), let u = host?.person(id) else { return }
            host?.parent.onOpenPerson(u)
            return
        }
        if rowId(at: indexPath) == ActivityStore.rowId {
            host?.parent.onOpenActivity()
            return
        }
        if let id = rowId(at: indexPath), ChatListDoor.isDoor(id),
           let door = host?.parent.doors.first(where: { $0.id == id }) {
            host?.parent.onOpenDoor(door.kind)
            return
        }
        // ⛔ A TAP OPENS THE ROW ON SCREEN (owner 2026-11-09: "click channel, sometimes not opening").
        // `apply` can hold a new snapshot back while the list moves and keep drawing the old rows;
        // the live lookup then missed a row that had left the newest arrays and the tap returned
        // with nothing. The row's own drawn content is the same chat: it opens that.
        guard let id = rowId(at: indexPath),
              let c = conversation(at: indexPath) ?? configured[id]?.conv else {
            DiagLog.add("TAPMISS# row=\(indexPath.section).\(indexPath.row) id=\(rowId(at: indexPath).map { String($0.suffix(5)) } ?? "nil")")
            return
        }
        host?.parent.onOpen(c)
    }

    func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) {
        guard tableView.isEditing, let id = rowId(at: indexPath) else { return }
        host?.setSelected(id, false)
    }

    /// Speed item 10 (2026-12-02): the finger is down on a chat's row (the system highlight comes
    /// before the tap ends), so its chat starts loading now (`ChatHistoryPreloader.warmNow`). Only a
    /// chat row outside Select mode: not a person from the search, the Activity row or a door. The
    /// preloader's own rules decide whether anything is read (stale chats only, never a channel).
    func tableView(_ tableView: UITableView, didHighlightRowAt indexPath: IndexPath) {
        guard !tableView.isEditing, ChatListSection(rawValue: indexPath.section) != .people,
              let id = rowId(at: indexPath), id != ActivityStore.rowId, !ChatListDoor.isDoor(id),
              let c = conversation(at: indexPath) ?? configured[id]?.conv else { return }
        ChatHistoryPreloader.shared.warmNow(c, reason: "touch")
    }

    /// The id at a position, whichever section it is in. Bounds-checked for the same reason
    /// `conversation(at:)` is.
    private func rowId(at indexPath: IndexPath) -> String? {
        guard let s = ChatListSection(rawValue: indexPath.section) else { return nil }
        return state.ids(in: s)[safe: indexPath.row]
    }

    /// One lookup for every delegate method above. Bounds-checked because a swipe or a menu can
    /// outlive the row it started on — the list re-sorts on an incoming message, and an index path
    /// captured a moment ago may now be past the end.
    private func conversation(at indexPath: IndexPath) -> Conversation? {
        guard let s = ChatListSection(rawValue: indexPath.section),
              let id = state.ids(in: s)[safe: indexPath.row] else { return nil }
        return host?.conversation(id)
    }
}

/// ⛔ ONE SIZE FOR EVERY ICON IN THE CHAT LIST'S MENU AND ITS SWIPE PLATTERS — two of his reports on
/// 2026-09-05, off build 733: the long-press menu's Unread / Mute / Pin / Archive / Delete "are
/// different sizes", and the swipe-to-pin glyph is too big on the orange platter.
///
/// ⛔ THE CAUSE IS MEASURABLE AND IT IS NOT SUBTLE. The menu and the swipes draw two kinds of image:
/// an SF Symbol, and one of our own drawings from the asset catalogue (the `ic_` convention this
/// file and `ChatRow` already use). A symbol arrives ALREADY SIZED — it is a glyph rendered for a
/// point size, and `UIImage(systemName:)` with no configuration comes out at the body text style,
/// roughly a 20pt box. Our drawings arrive at whatever the artwork was authored at, and three of the
/// four are authored at 64:
///
///     ic_pin_menu.svg      width="64" height="64"     (the menu's Pin, and the swipe's)
///     ic_menu_unread.svg   width="64" height="64"     (the menu's Unread)
///     ic_archive.svg       width="64" height="64"     (the menu's Archive)
///     ic_archive_fill.svg  width="24" height="24"     (the swipe's Archive — near enough, and it is
///                                                      the one platter he did not report)
///
/// Neither `UIMenu` nor `UIContextualAction` sizes the image it is handed. So a 64pt drawing is drawn
/// at 64 beside a 20pt glyph, which is the whole of both reports.
///
/// ⚠️ THE BOX IS MEASURED OFF THE SYMBOLS, NOT CHOSEN. Picking a number here would be a fourth size
/// to keep in step with Dynamic Type by hand. Instead the symbols are asked what they came out at,
/// at the configuration they are actually built with, and the drawings are redrawn to fit that. The
/// tallest of them wins, because a menu row's icons read as matching when their HEIGHTS agree —
/// their widths differ from each other anyway (`bell.slash` is wider than `trash`).
///
/// ⚠️ AND IT IS A COMPUTED SIZE, NOT A `static let`. A stored one is resolved once and frozen for the
/// life of the process, so the icons would keep the size they had when the first menu opened after a
/// change to the phone's text size. Building four small images when a menu opens costs nothing.
enum ChatListIcon {
    /// The symbols' own size, stated rather than left implicit. `.body` is what `UIImage(systemName:)`
    /// already resolves to with no configuration — naming it is what lets the drawings below be
    /// measured against the same thing instead of against a guess.
    static var configuration: UIImage.SymbolConfiguration { .init(textStyle: .body) }

    /// The square our own drawings are redrawn into: the tallest symbol the chat list actually shows,
    /// at that configuration. The fallback is the body font's own line height, which is the same
    /// answer by a different route and only matters if a symbol name is ever mistyped away.
    static var side: CGFloat {
        let heights = ["envelope.open", "bell.slash", "pin.slash", "trash"]
            .compactMap { UIImage(systemName: $0, withConfiguration: configuration)?.size.height }
        return ceil(heights.max() ?? UIFont.preferredFont(forTextStyle: .body).lineHeight)
    }

    /// An SF Symbol at that size. Applying the configuration explicitly rather than relying on the
    /// default is what makes the yardstick above honest: the things being measured and the things
    /// being drawn are built the same way.
    static func symbol(_ name: String) -> UIImage? {
        UIImage(systemName: name, withConfiguration: configuration)
    }

    /// One of our own drawings, redrawn to fit the symbols' box and returned as a template so the
    /// menu tints it with the row's colour and the swipe platter tints it white — an asset left in
    /// its own colours comes out as a black pin on orange, and as black-on-black in dark mode.
    ///
    /// ⚠️ ASPECT-FIT, NOT A SQUARE STRETCH. Every one of these is authored square today, so the two
    /// are the same answer; fitting is what keeps it the same answer if a future drawing is not.
    ///
    /// ⚠️ `.alwaysOriginal` GOING IN, `.alwaysTemplate` COMING OUT. The catalogue already marks these
    /// as template artwork, and drawing a template image into a context is not defined to reproduce
    /// its pixels — it is defined to stencil them. Taking the original guarantees the redraw copies
    /// the drawing, and the result is re-marked so nothing downstream loses the tinting.
    ///
    /// The redraw is from the vector: all four assets carry `preserves-vector-representation`, so
    /// scaling 64 down to 20 costs no sharpness the way a resampled bitmap would.
    static func asset(_ name: String) -> UIImage? {
        guard let art = UIImage(named: name)?.withRenderingMode(.alwaysOriginal),
              art.size.width > 0, art.size.height > 0 else { return nil }
        let box = side
        let scale = min(box / art.size.width, box / art.size.height)
        let fitted = CGSize(width: art.size.width * scale, height: art.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        return UIGraphicsImageRenderer(size: fitted, format: format)
            .image { _ in art.draw(in: CGRect(origin: .zero, size: fitted)) }
            .withRenderingMode(.alwaysTemplate)
    }
}

/// A cell that is nothing but a host for the SwiftUI row.
// ⛔ DO NOT COMPENSATE `contentOffset` FROM `adjustedContentInsetDidChange` HERE. It was tried on
// 2026-09-11 for his "the chat list jumps when I open and close search", shipped in build 736, and
// it did NOT fix the jump — he reported it again, with a new symptom beside it (the search field
// left drawing as an empty grey plate while the list settled).
//
// The reasoning was sound on its own terms: `.searchable` puts its field in the navigation bar, so
// the safe area above this table grows and shrinks, and a scroll view answers that by moving
// `adjustedContentInset` while leaving `contentOffset` alone. What it missed is that UIKit ALREADY
// compensates part of that itself during the search transition — so subtracting the delta a second
// time doubles the movement instead of cancelling it, and lands mid-animation where the search bar
// is still being laid out.
//
// Whatever the real cause is, it is not a missing offset correction, and a second guess of the same
// shape is not worth another build. Reverted whole rather than tuned.

private final class ChatListCell: UITableViewCell {
    static let reuseId = "ChatListCell"
    /// A stranger's row is a different view tree in the same cell class, so it gets its own queue.
    /// Mixing them under one identifier is how a recycled cell ends up holding the wrong hosting
    /// configuration for a frame.
    static let personReuseId = "ChatListPersonCell"

    /// A reused row lets its video picture's player go before it shows somebody else.
    override func prepareForReuse() {
        super.prepareForReuse()
        ListAvatarVideos.shared.release(inside: self)
    }

    /// ⛔ THE CELL'S BACKGROUND IS DECIDED HERE, ON EVERY STATE CHANGE, AND NOWHERE ELSE — his
    /// report, 2026-09-05 off build 733: after swiping a row, the row keeps a grey or coloured
    /// remnant instead of going back to how it looked before the swipe.
    ///
    /// ⚠️ TWO THINGS WERE PAINTING THIS CELL AND NEITHER WAS ASKED AGAIN WHEN THE SWIPE CLOSED.
    /// `cellForRowAt` assigns `backgroundColor = .clear` ONCE, at dequeue — that is the line that
    /// took the grouped style's raised-card grey off the list — and `selectionStyle = .default`
    /// leaves UIKit free to lay its own selected/highlighted fill over the top. But a cell carrying a
    /// content configuration also carries a BACKGROUND configuration, and it re-resolves that one
    /// against the cell's `UICellConfigurationState` every time the state moves. Swiping IS a state:
    /// `isSwiped` is part of it. So the swipe re-resolved a background over the clear one set at
    /// dequeue, and what the row was left wearing is whatever state it was left in.
    ///
    /// ⚠️ A ONE-OFF RESET — in `prepareForReuse`, or in the swipe's completion handler — WOULD BE THE
    /// WRONG SHAPE, and it is worth saying why rather than just doing this instead. It repairs the
    /// paths somebody thought of and leaves every one they did not: a swipe cancelled half open, a
    /// platter closed by scrolling away, a row that re-sorts out from under an open swipe because a
    /// message arrived. `updateConfiguration(using:)` is UIKit asking the cell what it looks like in
    /// the state it is ACTUALLY in, which covers all of those and anything added later.
    ///
    /// The look is unchanged where he has not complained about it: clear at rest, the system's own
    /// press fill while a finger is down. `selectionStyle` stays `.default` deliberately — a
    /// background configuration replaces `selectedBackgroundView` outright, so it no longer draws
    /// anything, but leaving it is what keeps UIKit delivering the highlighted state at all.
    override func updateConfiguration(using state: UICellConfigurationState) {
        super.updateConfiguration(using: state)
        // ⛔ APPLE'S CELL BACKGROUND FOR EVERY STATE, NOTHING OF OURS — owner, 2026-09-27, the swiped
        // row's grey "sometimes rounded, sometimes not; why a custom grey, use Apple's native one".
        // This used to be three rules of ours: clear at rest, the press fill borrowed when
        // highlighted, and the swiped card resolved on its own (with the press cleared, `d9af1f1b`,
        // which did not help). Mixing them is what made the swipe look different depending on how
        // the finger started. The list cell configuration resolved for the ACTUAL state — rest,
        // pressed, selected, swiped, any combination — is the system's own answer to all of them,
        // the one every stock list uses. The history of this method (09-05 remnant, 09-11 plate and
        // press fill, 09-26 card) is in git; the remnant it once fixed cannot come back, because
        // this still re-resolves on every state change.
        // ⛔ TICKED ROWS JOIN INTO ONE BLOCK — owner, 2026-09-27, select mode with six rows ticked: "no
        // lines" between them.
        //
        // ⚠️ THE FIRST FIX (zero insets, square corners on the list background) DID NOT REMOVE IT,
        // and build 783's screenshot shows why: measured pixel by pixel, the line is one point of
        // the grouped-background grey (#F2F2F7 light, black dark) drawn directly BELOW every ticked
        // row, and below no unticked one. It is part of the system's selected-row styling, not a
        // gap. So in select mode a ticked row now wears a plain fill in the same system colour that
        // styling uses (`systemGray4`, measured 209,209,213), with nothing else: no inset, no corner,
        // no stroke, no line. Every other state keeps Apple's list background untouched.
        //
        // ⛔ AND IT REACHES ONE POINT PAST ITS OWN BOTTOM — owner, 2026-09-28, build 785, light mode,
        // five rows ticked: the line is STILL there, make it like the reference app. The plain fill proved
        // the line is not in the background's styling; it is the one point where one ticked row's
        // fill ends and the next one's has not begun, white on a white list at rest and so only
        // visible once both sides are grey. The reference app's ticked rows are one block. A negative bottom
        // inset lays this row's fill across that point, whatever puts it there (a seam on a
        // fractional pixel or a real gap), so two ticked rows meet as one surface. Below the last
        // ticked row it reaches one point into the next row, which draws its own opaque background
        // over it or is the heading's white; neither shows a step.
        let bg: UIBackgroundConfiguration
        if state.isEditing && state.isSelected {
            var plain = UIBackgroundConfiguration.clear()
            plain.backgroundColor = .systemGray4
            plain.backgroundInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: -1, trailing: 0)
            plain.edgesAddingLayoutMarginsToBackgroundInsets = []
            plain.cornerRadius = 0
            plain.strokeWidth = 0
            bg = plain
        } else {
            bg = UIBackgroundConfiguration.listPlainCell().updated(for: state)
        }
        backgroundConfiguration = bg
    }
}

/// The "Pinned" / "Chats" heading.
///
/// Their numbers, read from `CLVTableDataSource.viewForHeaderInSection`: a plain container with
/// layout margins of 14 above, 16 leading, 8 below and 16 trailing, holding a headline label in the
/// label colour. Nothing here is a background or a separator — a grouped table's own header
/// furniture is exactly what the list is avoiding, which is why the container is clear.
final class ChatListSectionHeader: UIView {
    /// Their margins, and the two numbers the height is made of. Named because the height below has
    /// to use the SAME values the layout does — two copies of 14 that can drift apart is how a
    /// heading ends up half a point clipped.
    static let topMargin: CGFloat = 14
    static let bottomMargin: CGFloat = 8

    /// ⛔ THE HEIGHT IS ARITHMETIC, NOT A MEASUREMENT, AND THAT IS THE POINT.
    ///
    /// `heightForHeaderInSection` used to return `UITableView.automaticDimension`, which reads a
    /// CACHED `systemLayoutSizeFitting` of the header view. Setting `label.text` invalidates the
    /// LABEL; it does not invalidate the table's cached section-header size, and there is no public
    /// API that does short of `reloadSections` — the one call this whole design exists to avoid. The
    /// failure that buys is the nastiest kind: the heading appears LATE, whenever some unrelated
    /// relayout happens to re-measure it, so it looks fine in the one test you run.
    ///
    /// This header is a single line of a known style between two known margins, so its height can be
    /// computed outright. Deterministic, no cache to go stale, and it still grows with the phone's
    /// text size because the font does.
    static func height(for traits: UITraitCollection) -> CGFloat {
        let font = UIFont.preferredFont(forTextStyle: .headline, compatibleWith: traits)
        return ceil(font.lineHeight) + topMargin + bottomMargin
    }

    /// Nil collapses the heading. Setting it is the whole update path: no reload, no reconfigure,
    /// and it is a no-op when the text has not actually changed, so it is safe to call on every
    /// pass. See `ChatListTableController.syncHeaderTitles`.
    var title: String? {
        get { shownTitle }
        set { setTitle(newValue, animated: false) }
    }
    private var shownTitle: String?
    /// Bumped on every change, so only the newest fade settles the label.
    private var titleChange = 0

    /// `animated`: the heading fades in or out (0.25 s) alongside the rows' own flight, instead of
    /// the words appearing at full strength on the first frame or vanishing before the space
    /// closes. Only from inside an animated row transaction (`syncHeaderTitles`).
    func setTitle(_ new: String?, animated: Bool) {
        guard new != shownTitle else { return }
        shownTitle = new
        titleChange &+= 1
        let change = titleChange
        // A fading-out heading keeps its old words until it is gone.
        if let new { label.text = new }
        guard animated, window != nil else {
            label.layer.removeAllAnimations()
            label.text = new
            label.alpha = 1
            // ⚠️ HIDDEN RATHER THAN REMOVED. The height is decided by the delegate, which returns
            // `leastNormalMagnitude` for a titleless section; this only stops the label drawing in
            // the sliver that remains, and keeps the view itself — and therefore its constraints —
            // alive across the change.
            label.isHidden = new == nil
            return
        }
        if new != nil, label.isHidden {
            label.alpha = 0
            label.isHidden = false
        }
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.label.alpha = new == nil ? 0 : 1
        } completion: { _ in
            // Settled the way the plain path leaves it, once the newest change, a fade-out, has
            // ended. An older fade ending later is not the last word on the label.
            guard self.titleChange == change, self.shownTitle == nil else { return }
            self.label.isHidden = true
            self.label.text = nil
            self.label.alpha = 1
        }
    }

    private let label = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        directionalLayoutMargins = NSDirectionalEdgeInsets(top: Self.topMargin, leading: 16,
                                                           bottom: Self.bottomMargin, trailing: 16)

        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.textColor = .label
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        let g = layoutMarginsGuide
        // ⚠️ THE BOTTOM ONE IS 999, NOT REQUIRED. A titleless section is collapsed to
        // `leastNormalMagnitude`, and UIKit enforces that with its own required
        // `UIView-Encapsulated-Layout-Height`. A required bottom constraint fights it and logs a
        // constraint conflict on every pin — noise in the console for a view that is deliberately
        // being squashed to nothing. One point below required loses that fight silently and changes
        // nothing when the header is actually visible.
        let bottom = label.bottomAnchor.constraint(equalTo: g.bottomAnchor)
        bottom.priority = .defaultHigh + 1
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: g.topAnchor),
            label.leadingAnchor.constraint(equalTo: g.leadingAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: g.trailingAnchor),
            bottom,
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}


/// One door row (owner 2026-11-24): the same height and two-line reserve as a chat row, so the
/// in-place refresh stays safe. A grey circle with the page's own glyph and the shared words.
struct ChatListDoorRow: View {
    let door: ChatListDoor
    let dark: Bool

    // Shared words with Android (2026-11-24): "Message Requests" with the senders' names under it
    // and the count in an accent badge. Owner 2026-11-28 (the reference app's archive row): "Archived
    // Chats" with the archived chats' names under it and a GREY badge with how many are unread.
    private var title: String { door.kind == .archive ? "Archived Chats" : "Message Requests" }
    private var glyph: String { door.kind == .archive ? "ic_archive" : "ic_message_request" }

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle().fill(Color(.systemGray4))
                Image(glyph).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 26, height: 26)
                    .foregroundStyle(Color.white)
            }
            .frame(width: 56, height: 56)
            .padding(.vertical, 12)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(title).font(.headline.weight(.semibold)).lineLimit(1)
                    Spacer(minLength: 8)
                }
                HStack(alignment: .center, spacing: 4) {
                    ZStack(alignment: .topLeading) {
                        // The same two-line reserve as a chat row, so the row height never moves.
                        Text(" \n ").font(.subheadline).hidden().accessibilityHidden(true)
                        Text(door.names).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    if door.kind == .archive, door.unreadChats > 0 {
                        Text(door.unreadChats > 99 ? "99+" : "\(door.unreadChats)")
                            .font(.footnote.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(Color(.systemGray3))
                            .clipShape(Capsule())
                    }
                    if door.kind == .requests {
                        Text(door.count > 99 ? "99+" : "\(door.count)")
                            .font(.footnote.bold())
                            .foregroundColor(Theme.onAccent(dark))
                            .padding(.horizontal, 5)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(Theme.accent(dark))
                            .clipShape(Capsule())
                    }
                }
            }
            .padding(.top, 7)
            .padding(.bottom, 9)
        }
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}
