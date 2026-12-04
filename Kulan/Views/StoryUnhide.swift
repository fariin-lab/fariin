import SwiftUI
import UIKit
import Observation
import StoryUI

/// WHAT REDRAWS EVERY STORY SURFACE AFTER AN UNHIDE (owner 2026-12-03: on the News page there was no
/// way back from Hide Stories). `StoryPrefs` stays a plain `UserDefaults` store read from background
/// threads (see its own note on why it must not become observable); this is a main-actor counter the
/// views read beside it, bumped only by `StoryUnhide`, so SwiftUI and the UIKit strip pick the change
/// up at once without anyone being told by hand.
@MainActor @Observable final class StoryHiddenState {
    static let shared = StoryHiddenState()
    private(set) var tick = 0
    func bump() { tick &+= 1 }
}

/// "Show Stories": the one door back from Hide Stories, used by the Hidden Stories page, the Friends
/// page's Hidden section, the long-press menus, the story viewer's ••• and the profile's •••.
/// The way large messengers do it: the person goes back to the Friends row at once and a small toast
/// says "Stories shown" with Undo, which hides them again.
@MainActor enum StoryUnhide {
    private static var installed = false

    /// Wires the viewer's menu question (`StoryHiddenSeam`) and its "Show Stories" answer once, at
    /// launch, beside the other seams. The answer is a plain observer rather than one more modifier
    /// on the viewer's chain, which is already at the type-checker's limit. The viewer stays open.
    static func installSeam() {
        guard !installed else { return }
        installed = true
        StoryHiddenSeam.isHidden = { uid in
            !uid.isEmpty && StoryPrefs.isHidden(uid)
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("storyActionUnhide"), object: nil,
                                               queue: .main) { note in
            guard let uid = note.object as? String else { return }
            MainActor.assumeIsolated { show(uid) }
        }
    }

    static func show(_ uid: String) {
        guard !uid.isEmpty, StoryPrefs.isHidden(uid) else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            StoryPrefs.setHidden(uid, false)
            StoryHiddenState.shared.bump()
        }
        guard let window = AppWindow.keyWindow else { return }
        NewsUndoToast.show(in: window, text: "Stories shown", symbol: "eye", onUndo: {
            withAnimation(.easeInOut(duration: 0.25)) {
                StoryPrefs.setHidden(uid, true)
                StoryHiddenState.shared.bump()
            }
        })
    }

    /// The menu entry, the app's own words and the open eye (the hide entry wears `ic_eye_off`).
    static func action(_ uid: String) -> CMAction {
        CMAction(title: "Show Stories", icon: "eye") { show(uid) }
    }
}

/// One row of a hidden person: their story row (tap plays their stories) and an Unhide button on the
/// trailing side. `key` namespaces the row's rects so a page pushed over the tab never answers for
/// the tab's own rows (the registry holds one view per key, see `openStoryFromRow`).
struct HiddenStoryRow: View {
    let group: StoryGroup
    let key: String
    var dimmed = false
    let onOpen: () -> Void

    var body: some View {
        let g = group
        HStack(spacing: 0) {
            Button(action: onOpen) {
                StoryListRow(thumbUrl: g.stories.last.map { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl } ?? "",
                             blurThumb: g.stories.last?.blurThumb ?? "",
                             title: g.name,
                             subtitle: StoryListRow.subtitle(g),
                             authorName: g.name,
                             authorPhoto: g.photoUrl,
                             badgeUid: g.authorUid,
                             seen: !g.hasUnseen,
                             seenFlags: StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt),
                             rectKey: key,
                             pressKey: StoryListRow.pressKey(key),
                             squircle: g.groupConvId.map(Conversation.Right.isChannel) ?? false)
                    .opacity(dimmed ? 0.45 : 1)
            }
            .buttonStyle(.plain)
            HiddenUnhideButton(uid: g.authorUid, name: g.name)
        }
    }
}

/// The row's Unhide, on liquid glass. One drawing for both kinds of hidden row.
struct HiddenUnhideButton: View {
    let uid: String
    let name: String

    var body: some View {
        Button { StoryUnhide.show(uid) } label: {
            Text("Unhide")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.trailing, StoryListRow.margin)
        .accessibilityLabel("Unhide \(name)")
    }
}

/// A hidden person with NO live story right now (owner 2026-12-03, second pass: "list every hidden
/// person"). Their face and name, no ring and no play; Unhide and the long press stay. The face is
/// as tall as a story row's picture so the list keeps one rhythm. `key` as on `HiddenStoryRow`: the
/// face is reported under it, the whole row under `StoryListRow.pressKey(key)`.
struct HiddenPersonRow: View {
    let uid: String
    let person: HiddenPeopleStore.Person
    let key: String
    var dimmed = false

    static let face: CGFloat = 56

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 18) {
                AvatarView(name: person.name, photoUrl: person.photoUrl, size: Self.face)
                    .environment(\.avatarSquircle, person.squircle)
                    .modifier(MediaRectReporter(id: key, scope: .storyRow, cornerRadius: Self.face / 2))
                    .frame(width: StoryListRow.thumbSize.width, height: StoryListRow.thumbSize.height)
                VStack(alignment: .leading, spacing: 2) {
                    Text(person.name)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("No stories right now")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
            }
            .padding(.leading, StoryListRow.margin)
            .padding(.vertical, StoryListRow.rowPad)
            .opacity(dimmed ? 0.45 : 1)
            .contentShape(Rectangle())
            .modifier(MediaRectReporter(id: StoryListRow.pressKey(key), scope: .storyRow,
                                        cornerRadius: StoryListRow.pressCorner))
            .accessibilityElement(children: .combine)
            HiddenUnhideButton(uid: uid, name: person.name)
        }
    }
}

/// One entry of the Hidden list: a hidden author, with their live stories when they have some.
struct HiddenStoryEntry: Identifiable {
    let uid: String
    /// Their stories now (ring + play). nil = nothing posted right now: face and name only.
    let group: StoryGroup?
    var id: String { uid }
}

/// NAMES AND FACES FOR HIDDEN PEOPLE WITH NO LIVE STORY. The hide store keeps uids only, and a
/// person with no story is not in `StoriesRepository`. Asked of what the phone already has first
/// (contact names, this run's profiles, the chat list's names and photos, a group's own title), then
/// the copies Firestore keeps on disk, and only then the server, all unknown people in one go and
/// once per run. (A single `in` query is not possible: listing `users` is admin-only in the rules, so
/// the one batch is parallel single-document gets, which the rules allow.)
@MainActor @Observable final class HiddenPeopleStore {
    static let shared = HiddenPeopleStore()

    struct Person: Equatable {
        var name: String
        var photoUrl: String?
        var squircle = false
    }

    private(set) var fetched: [String: Person] = [:]
    @ObservationIgnored private var asked: Set<String> = []

    /// Every hidden author: live stories first in the feed's order, then the rest by name.
    func entries(others: [StoryGroup]) -> [HiddenStoryEntry] {
        _ = StoryHiddenState.shared.tick
        let me = AuthService.shared.uid ?? ""
        let hidden = StoryPrefs.hiddenAuthors().filter { !$0.isEmpty && $0 != me }
        guard !hidden.isEmpty else { return [] }
        let live = others.filter { hidden.contains($0.authorUid) }
        let liveIds = Set(live.map(\.authorUid))
        let rest = hidden.subtracting(liveIds)
            .map { ($0, person($0).name) }
            .sorted { $0.1.localizedCaseInsensitiveCompare($1.1) == .orderedAscending }
            .map { HiddenStoryEntry(uid: $0.0, group: nil) }
        return live.map { HiddenStoryEntry(uid: $0.authorUid, group: $0) } + rest
    }

    /// Is anyone hidden at all (the ••• item)? Cheap: no name lookups.
    static var anyHidden: Bool {
        _ = StoryHiddenState.shared.tick
        let me = AuthService.shared.uid ?? ""
        return StoryPrefs.hiddenAuthors().contains { !$0.isEmpty && $0 != me }
    }

    /// The best name and face the phone has for `uid` right now.
    func person(_ uid: String) -> Person {
        if uid.hasPrefix(StoryGroup.groupKeyPrefix) {
            let cid = String(uid.dropFirst(StoryGroup.groupKeyPrefix.count))
            let c = ConversationsRepository.shared.conversations.first { $0.id == cid }
            return Person(name: c?.title ?? "Group", photoUrl: c?.avatarUrl,
                          squircle: Conversation.Right.isChannel(cid))
        }
        if OfficialChannel.isOfficial(uid) { return Person(name: OfficialChannel.name, photoUrl: nil) }
        let custom = ContactNames.shared.name(for: uid)
        if let p = ProfileStore.shared.known(uid) {
            return Person(name: custom ?? p.name, photoUrl: p.photoUrl)
        }
        if let f = fetched[uid] { return Person(name: custom ?? f.name, photoUrl: f.photoUrl) }
        if let c = ConversationsRepository.shared.conversations.first(where: { !$0.isGroup && $0.users.contains(uid) }),
           let n = c.names[uid], !n.isEmpty {
            return Person(name: custom ?? n, photoUrl: c.photos[uid])
        }
        return Person(name: custom ?? "Unknown", photoUrl: nil)
    }

    /// Fetches the people the phone could not name, once per run: disk copies first, then the
    /// server for the rest, all at once.
    func resolve(_ uids: [String]) {
        let todo = uids.filter { uid in
            !uid.isEmpty && !uid.contains("/") && !asked.contains(uid)
                && !uid.hasPrefix(StoryGroup.groupKeyPrefix) && !OfficialChannel.isOfficial(uid)
                && ProfileStore.shared.known(uid) == nil
        }
        guard !todo.isEmpty else { return }
        asked.formUnion(todo)
        Task { @MainActor in
            var got: [String: Person] = [:]
            await withTaskGroup(of: (String, UserProfile?).self) { group in
                for uid in todo {
                    group.addTask {
                        if let p = await ProfileStore.shared.cachedPeer(uid) { return (uid, p) }
                        return (uid, await ProfileStore.shared.fetch(uid))
                    }
                }
                for await (uid, p) in group {
                    if let p { got[uid] = Person(name: p.name, photoUrl: p.photoUrl) }
                }
            }
            guard !got.isEmpty else { return }
            fetched.merge(got) { _, new in new }
        }
    }
}
