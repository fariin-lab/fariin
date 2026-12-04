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
            Button { StoryUnhide.show(g.authorUid) } label: {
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
            .accessibilityLabel("Unhide \(g.name)")
        }
    }
}
