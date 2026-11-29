//
// ONE DOOR FOR EVERY STORY.
//
// WHY THIS FILE EXISTS. The viewer used to be opened five different ways from five different files,
// and each of them had written its own close: `fullScreenCover` + Apple's `.zoom` in MainShell, the
// same again with a different spring in ArchivedChatsView, `ownSwipeDismiss: true` in MyProfileView,
// `ownSwipeDismiss: false` + a zoom in ContactInfoView, a fourth arrangement in ThreadView. Five
// copies of one interaction is why a fix to the story open never reached the profile, and why the
// scroll-down felt like a different gesture depending on which circle you had tapped — the owner's
// 2026-08-07 report in as many words.
//
// The presentation itself lives in `StoryZoomPresenter` (our screen, our gesture, our animation) and
// the flight lives in `StoryCardMorph`. This is the layer between them and the app: it knows how to
// build a viewer, what a close has to put back, and nothing else. Every screen that can show a story
// calls `StoryDoor.open` and passes the key of the thing that was tapped.
//
// WHAT A CALLER OWES IT. One `MediaRectReporter(id:scope:.storyRow, cornerRadius:)` on the view that
// was tapped, reporting its REAL corner radius. That radius is the whole shape system: a card reports
// 24 and the story lands as a card; an avatar reports half its width and the story lands as a circle,
// the reference app's way, with no branch here or in the morph. See `StoryCardMorph.applyCore`.
//

import SwiftUI
import UIKit
import StoryUI

/// "A story viewer is on screen." Observable so the stories row can hold its order still while one is
/// up (`freezeOrder`) without every door owning a copy of that state, and so a door opened from the
/// profile can freeze the row it is not even on screen with.
@Observable final class StoryDoorState {
    static let shared = StoryDoorState()
    /// The group the viewer was OPENED on, or nil. Set before the presentation, cleared after the
    /// landing. This is the door, not the position — see `activeGroupId` for where he actually is.
    var openGroup: StoryGroup?
    /// The uploading-story viewer, which has no posted group of its own to name yet.
    var uploadingOpen = false
    var isOpen: Bool { openGroup != nil || uploadingOpen }
    /// ⛔ THE REAL MY STORY CARD, once the post this uploading viewer was opened on has landed
    /// (owner, 2026-10-12, second report: after the upload, pull down and release, the story does
    /// not go back into its card). The handoff's own `landedKey` never reached the drag: with other
    /// people's stories in the row the viewer runs on `StoryPager`, whose coordinator keeps the
    /// FIRST copy of the viewer and never refreshes it, so the drag kept aiming at the uploading
    /// card while the cover had moved to the real one. Kept here, the drag reads it live. Read only
    /// while `uploadingOpen`, and cleared at every uploading open, so no other door ever sees it.
    @ObservationIgnored var uploadingLandedKey: String?

    /// ⛔ THE ROW'S ORDER IS HELD FOR THE WHOLE STORIES SESSION, NOT JUST WHILE A STORY IS UP —
    /// owner, 2026-09-11, with the reference app's behaviour written out: "closing the story should
    /// only update its opened/read state. The UI position must remain stable during the current
    /// stories session. When the user leaves the stories context and comes back — for example by
    /// switching to another tab and then returning — refresh the story state and apply the new
    /// position. Do not make the story jump, disappear, or reposition immediately after closing."
    ///
    /// Raised when a door opens and lowered by `releaseOrderHold()`, which the shell calls as the
    /// Stories tab is re-entered. So the three things he asked to be separated really are:
    ///
    ///   1. the READ state — written the moment a story is watched, and the rings follow it as soon
    ///      as the viewer closes (`freezeRings`, which is the viewer's own lifetime);
    ///   2. the VISUAL POSITION — this flag, held until the tab is left and returned to;
    ///   3. the REFRESH — that return, which drops the hold and lets the row re-sort.
    ///
    /// ⚠️ SET AT THE OPEN RATHER THAN AT THE CLOSE, and that is what makes it work. The row latches
    /// its order the instant this turns true, so what it holds is the order as it stood BEFORE the
    /// story was watched — which is the position he is asking to keep. Latching at the close would
    /// preserve an order the re-sort had already changed.
    var orderHeldForSession = false

    /// The Stories tab was re-entered: let the row re-sort. Safe to call when nothing is held.
    func releaseOrderHold() { orderHeldForSession = false }

    // MARK: - THE ONE ANSWER TO "WHOSE STORY IS ON SCREEN RIGHT NOW"
    //
    // ⚠️ READ THIS BEFORE TOUCHING THE CLOSE'S LANDING.
    //
    // The viewer pages person to person, and for a long time nothing outside it knew that. The row
    // kept the position it had at the open, and the close asked "is the person he is on visible?" —
    // if the answer was no, because their card was off to the right of a row that had never
    // scrolled, it fell back to THE PERSON THE VIEWER WAS OPENED FROM. So Abdi → Ali → Salmo → Saki,
    // pull down, and the story flew home to Abdi. That fallback is his report exactly, and he named
    // the shape of the fix: do not special-case the opener, keep one live answer instead.
    //
    // This is that answer. The viewer writes it on EVERY change of person, immediately — the open,
    // a swipe forward, a swipe back, a carousel jump — and everything else reads it: the row scrolls
    // to it, the flight lands on it, the cover decides against it. One value, so the row, the
    // carousel and the dismissal cannot disagree about where he is.
    //
    /// `MediaOpenRects` key of the active person's row card. Nil while no viewer is up.
    var activeSourceKey: String?
    /// The same person, keyed the way the ROW identifies its cards (`.id(g.authorUid)`), so the row
    /// can scroll to them. Two spellings of one fact, written in the same breath and never apart.
    var activeAuthorUid: String?

    /// ⛔ THE NAMESPACE THE DOOR'S CARDS ARE REGISTERED UNDER — owner, 2026-09-09: "going back to
    /// position works correctly for the top friends stories… when I enter all friends stories those
    /// are not working well."
    ///
    /// ⚠️ THE VIEWER PUBLISHES A BARE GROUP ID AND IT ALWAYS HAS. `StoryViewer.publishActive` writes
    /// `setActive(sourceKey: g.id, …)` — the author's uid, nothing else, because for years every
    /// unpinned door registered its cards under exactly that. The all-friends page does not: its
    /// cards were given a `friendspage-` prefix of their own earlier today, precisely so they would
    /// stop fighting the strip for one key. The prefix works for the OPEN, which is handed the real
    /// key, and is then thrown away by the first `onUserChanged` — which fires at the open, before
    /// the finger ever touches the screen. From that instant the flight's key is the bare uid, which
    /// names the STRIP's card on the tab underneath; a pushed page takes that view out of the
    /// window, so `liveViewRect` answers nil, `heroEndpoints` gives up, and the pull-down does
    /// nothing at all. The prefix fix could not have worked on its own.
    ///
    /// So the door remembers the shape of the key it was opened with — everything in front of the
    /// group id — and puts a bare id back into it. Empty for every door that already passes the bare
    /// id (the friends strip), which is why nothing else moves.
    ///
    /// ⚠️ FIXED HERE RATHER THAN AT THE PUBLISHER because the publisher does not know, and cannot:
    /// it holds `StoryGroup`s, and how a SCREEN chose to key its cards is the screen's business,
    /// carried in through `open(from:)`. This is the one place both facts are in the same room.
    private(set) var keyPrefix = ""

    /// Record the namespace from the key the door was opened with. `sourceKey` ending in the group's
    /// own id means everything before it is the screen's prefix; anything else (a chat row keyed by
    /// conversation, the uploading card's constant) has no prefix to derive and gets none.
    func setKeyNamespace(openedWith sourceKey: String, groupId: String) {
        keyPrefix = (!groupId.isEmpty && sourceKey.count > groupId.count && sourceKey.hasSuffix(groupId))
            ? String(sourceKey.dropLast(groupId.count))
            : ""
    }

    /// A bare id put back into the door's namespace. Idempotent: a key that already carries the
    /// prefix is returned untouched, so the door's own writes (which pass the real key) are no-ops
    /// here and only the viewer's bare ids are repaired.
    func namespaced(_ key: String) -> String {
        guard !keyPrefix.isEmpty, !key.isEmpty, !key.hasPrefix(keyPrefix) else { return key }
        return keyPrefix + key
    }

    /// Called by the viewer whenever the person on screen changes, and once at the open.
    func setActive(sourceKey: String, authorUid: String) {
        let sourceKey = namespaced(sourceKey)
        if activeSourceKey != sourceKey { activeSourceKey = sourceKey }
        if activeAuthorUid != authorUid { activeAuthorUid = authorUid }
    }

    /// WHERE TO LEAVE THE ROW ONCE THE VIEWER HAS GONE AND THE ORDER HAS RE-SORTED. Consumed once.
    ///
    /// The close hands the story back to a card, and then — 0.4s later, deliberately, so the landing
    /// is not disturbed — the repo reloads and the row re-sorts: the people he just watched move
    /// behind the ones he has not. A scroll offset does not survive that; whoever ends up at those
    /// points is who he is left looking at, and after Abdi → Ali → Salmo → Saki that is not Saki.
    ///
    /// So the person is remembered rather than the offset, and the row scrolls back to them once the
    /// new order is drawn. Once: this is cleared on use, so an unrelated re-sort an hour later can
    /// never yank the row somewhere he did not ask for.
    var restoreRowToUid: String?
    /// ⛔ WHERE THE CLOSE LANDS AFTER MY LAST STORY IS DELETED — owner 2026-10-16. My story card is
    /// gone the moment the story is (the row draws "Add Story" in its place, under its own key), so
    /// the close is pointed there. Beats every other answer while set; dies with the visit.
    var landingOverride: String?

    func clearActive() {
        landingOverride = nil
        // The row still has to be put back on him after the re-sort, so the person outlives the
        // session by exactly one reorder. `activeSourceKey` is the flight's, and dies with it.
        restoreRowToUid = activeAuthorUid
        activeSourceKey = nil
        activeAuthorUid = nil
        // The namespace belongs to the visit, not to the app. Left standing it would prefix the
        // NEXT door's bare ids with the screen this one happened to be opened from.
        keyPrefix = ""
    }
}

@MainActor
enum StoryDoor {

    /// What the open was asked for, kept so a delete-with-stories-remaining can rebuild the viewer in
    /// place without the calling screen having to hold any of it.
    private struct Request {
        var group: StoryGroup
        var siblings: [StoryGroup]
        var sourceKey: String
        var pinned: Bool
        var deliveredToMe: Bool
        /// Which story to open on. Nil is the old behaviour: first unseen, else first.
        var startStoryId: String?
        var onProfile: (StoryGroup) -> Void
        var onClosed: () -> Void
    }
    private static var request: Request?

    /// True while a viewer is up. Callers guard their tap on it so a double tap cannot stack two.
    static var isOpen: Bool { StoryZoomPresenter.isActive }

    // MARK: - Opening

    /// Open `g` on the app's own presentation.
    ///
    /// - Parameters:
    ///   - siblings: the ordered bucket this story belongs to, so the viewer can page person to
    ///     person. Empty (the default) opens this group alone, which is what every door except the
    ///     stories row wants: a profile is one person's story and paging out of it into a stranger's
    ///     is not what the tap asked for.
    ///   - sourceKey: the `MediaOpenRects` id of the tapped view, in the `.storyRow` scope. It decides
    ///     what the flight lands on AND what shape it lands in.
    ///   - pinned: the anchor does not move as the viewer pages. True for every single-anchor door;
    ///     only the stories row passes false, because there the card under the story genuinely
    ///     changes as you swipe. See `StoryViewer.heroSourcePinned`.
    ///   - deliveredToMe: this story reached me through its author's audience choice, so the reply bar
    ///     is allowed. Do not pass true for a story found by other means (a public profile).
    static func open(_ g: StoryGroup,
                     among siblings: [StoryGroup] = [],
                     from sourceKey: String,
                     /// Open on this story rather than on first-unseen. What a grid of individual
                     /// stories means when one of them is tapped.
                     startStoryId: String? = nil,
                     pinned: Bool = true,
                     deliveredToMe: Bool = false,
                     onProfile: @escaping (StoryGroup) -> Void = { _ in },
                     onClosed: @escaping () -> Void = {}) {
        guard !StoryZoomPresenter.isActive else { return }   // one viewer at a time
        // ⛔ EACH RING ONCE (owner 2026-10-23: a group story opened to an all-black page). My own group
        // ring is `isMine` AND sits in `others`, so "[g] + others" carried it twice; two pages with one
        // id is what the pager cannot draw. Duplicates are dropped here, for every door, first one wins.
        var seen = Set<String>()
        let siblings = siblings.filter { seen.insert($0.id).inserted }
        let req = Request(group: g, siblings: siblings, sourceKey: sourceKey, pinned: pinned,
                          deliveredToMe: deliveredToMe, startStoryId: startStoryId,
                          onProfile: onProfile, onClosed: onClosed)
        request = req
        StoryDoorState.shared.openGroup = g
        // The row's order is pinned from here until the Stories tab is re-entered — see
        // `orderHeldForSession`. Raised at the OPEN so what the row latches is the order as it
        // stood before this story was watched.
        StoryDoorState.shared.orderHeldForSession = true
        // A fresh session starts on the person who was tapped, and owes nothing to the last one. The
        // pending row restore goes too: it belongs to a visit that is over, and letting it survive
        // into this one would scroll the row out from under the story that is opening.
        StoryDoorState.shared.restoreRowToUid = nil
        // BEFORE `setActive`, and that order is the whole point: the namespace is derived from the
        // key this screen handed us, and every bare id the viewer publishes from here on is put
        // back into it. See `StoryDoorState.keyPrefix`.
        StoryDoorState.shared.setKeyNamespace(openedWith: sourceKey, groupId: g.id)
        StoryDoorState.shared.setActive(sourceKey: sourceKey, authorUid: g.authorUid)
        // The tapped view is photographed HERE, at tap time, while it is definitely on screen: the
        // snapshot rides the flight as the cover the open wears. Nil (nothing registered, or the view
        // scrolled away) degrades to an open with no cover, which is still a correct flight.
        StoryZoomPresenter.present(viewer(req), coverFrom: liveView(sourceKey),
                                   coverRadius: sourceRadius(sourceKey), coverKey: sourceKey)
    }

    /// ⛔ A REPOST'S CREDIT LINE OPENS THE ORIGINAL STORY — 2026-09-24. From INSIDE a viewer: the
    /// one on screen leaves first and the original opens on the next tick, which is exactly what the
    /// profile path above does and for the same reason — one viewer at a time, and a presenter that
    /// is still up refuses a second (`StoryZoomPresenter.present`).
    ///
    /// `finish`, not the drift: the drift's teardown runs 0.2s later and dismisses whatever is above
    /// the old stage — which would be the new one.
    ///
    /// The original is looked for among the stories THIS viewer can see, which is the audience test
    /// itself: a story that expired, was deleted, or was never sent to me is not in the repository,
    /// and the answer is false so the caller can fall back to the author's profile.
    /// A STORY LINK, OPENED IN THE APP (owner, 2026-10-11: tapping one in a chat asked "Open link?").
    ///
    /// First among the stories this phone already holds, which covers my own and everything sent to
    /// me. Then a public group's story, read by its id (owner 2026-10-25: Share on a public group's
    /// story; its link names the group). Then, when the link names its author, that author's public
    /// stories. False means it has expired, was deleted, or was never mine to see, and the caller
    /// says so.
    ///
    /// `sourceKey`: the link card's picture (`LinkPreviewBubbleView.storySourceId`), so the story
    /// grows out of it and the pull-down lands back on it. Empty (a link tapped in the text) opens
    /// with no flight, as before.
    static func openLink(storyId: String, handle: String?, from sourceKey: String = "") async -> Bool {
        guard !StoryZoomPresenter.isActive else { return false }
        let repo = StoriesRepository.shared
        if var group = (repo.others + [repo.mine].compactMap { $0 })
            .first(where: { $0.stories.contains { $0.id == storyId } }) {
            group.stories = group.stories.filter { $0.id == storyId }
            open(group, from: sourceKey, deliveredToMe: !group.isMine)
            return true
        }
        // Not mine and not sent to me, so not a member: no reply field (replies are the members').
        if let group = await repo.linkedGroupStory(storyId) {
            open(group, from: sourceKey)
            return true
        }
        guard let handle, !handle.isEmpty,
              let user = await ChatService.findByHandle(handle, allowSelf: false),
              var group = await repo.publicStoryGroup(for: user.id, name: user.name,
                                                      photoUrl: user.photoUrl),
              let one = group.stories.first(where: { $0.id == storyId }) else { return false }
        group.stories = [one]
        open(group, from: sourceKey)
        return true
    }

    @discardableResult
    static func reopen(onStory storyId: String, by authorUid: String) -> Bool {
        let repo = StoriesRepository.shared
        guard let group = (repo.others + [repo.mine].compactMap { $0 })
                .first(where: { $0.authorUid == authorUid && $0.stories.contains { $0.id == storyId } })
        else { return false }
        // ⚠️ NOT INSIDE THE TAP (owner, 2026-10-11: tapping a full-screen repost's credit crashed the
        // app). This ran from the viewer's own tap handler and tore that viewer down, its video
        // players with it, while the handler was still on the stack. The teardown now waits for the
        // tap to finish, and the original opens a tick after that, as before.
        NotificationCenter.default.post(name: .init("pauseStory"), object: nil)
        //
        // ⛔ AND THE ORIGINAL OPENS WHEN THE OLD SCREEN IS GONE, NOT A TICK LATER (owner, 2026-10-11:
        // after the credit tap the story closed and reopened, then no story on the page would open).
        // On iOS 26 the old screen was still leaving at that tick, and the present landed on it. See
        // `StoryZoomPresenter.finish(then:)`.
        DispatchQueue.main.async {
            // The uploading door's own exit (`openUploading`'s `finish`) never runs on this path, so
            // its flag is dropped here as `dismiss()` does. Left up, `isOpen` stayed true for good:
            // the Stories page held its order and rings frozen after the viewer was gone.
            StoryDoorState.shared.uploadingOpen = false
            // `closed()` FIRST: the completion below can run inside `finish` (an iOS that removes the
            // screen at once), and the old exit's cleanup would then wipe the new viewer's request.
            closed()
            StoryZoomPresenter.finish {
                // No source key: there is no card on screen to fly out of, and an empty key is an
                // open with no cover, which is what a story opened from a chat's reply quote does.
                StoryDoor.open(group, from: "", startStoryId: storyId)
            }
        }
        return true
    }

    /// THE HOLE AND THE COVER FOLLOW THE SWIPE, so the close after paging to another person is the
    /// SAME close the tapped person gets — his 2026-08-08 report: "after swiping to the next story,
    /// scrolling down does not behave the same way." The tapped card's slot empties at the open and
    /// its picture rides the flight; a person you swiped to had neither, so the close fell back to
    /// a fade landing onto their still-visible card — a visibly different return.
    ///
    /// Called by the viewer on every change of person (through `publishActive`, the one write).
    /// Order matters twice over: the new card is photographed BEFORE it is hidden (an alpha-0 card
    /// renders blank), from its OWN layer tree (the window is the story right now — see
    /// `StoryCardShot.render`). Hiding the new key reveals the old one in the same write —
    /// `MediaSourceVisibility` holds one id — and that reveal happens behind the presenter's
    /// opaque wall, where nobody can see the exchange.
    ///
    /// If the photograph fails (no registered card, not in a window yet), NOTHING moves: the old
    /// hole and cover stay, `coverSourceKey` keeps naming the old person, and the close falls back
    /// to the fade landing exactly as before — a wrong-picture landing is worse than either.
    /// ⛔ A NEW PICTURE OF THE SAME CARD — owner 2026-10-16: delete one of my stories in the viewer,
    /// pull down, and the close landed with no picture (the old one had been dropped as possibly
    /// showing the deleted story) and the card popped in afterwards, sometimes still showing it.
    /// `retarget` never runs for this (same person, same key, and it skips a key it already wears).
    ///
    /// The card is hidden for the whole visit and a hidden card photographs blank (see
    /// `StoryZoomPresenter.invalidateCover`), so it is shown for a moment, BEHIND the viewer's
    /// opaque wall where nobody sees it, photographed once it has drawn its updated front, and
    /// hidden again. If the photograph fails, the close keeps the no-picture landing it already
    /// has. Call it after the card's data has changed.
    static func refreshCover(of sourceKey: String) {
        guard StoryZoomPresenter.isActive, !sourceKey.isEmpty else { return }
        let key = StoryDoorState.shared.namespaced(sourceKey)
        MediaSourceVisibility.shared.reveal()
        // Two frames or so for SwiftUI to redraw the card with its new front and drop the alpha 0.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            guard StoryZoomPresenter.isActive else { return }
            if let view = liveView(key),
               let shot = StoryCardShot.renderBehindCover(view, cornerRadius: sourceRadius(key)) {
                StoryZoomPresenter.retargetCover(shot, sourceKey: key)
            }
            MediaSourceVisibility.shared.hide(MediaOpenRects.key(.storyRow, key))
        }
    }

    static func retarget(to sourceKey: String) {
        guard StoryZoomPresenter.isActive else { return }
        // The viewer names the person by bare group id; the cards may be filed under a screen's own
        // prefix. Same repair, same reason, as `setActive` — and it has to happen here too or the
        // hole and the cover would follow the swipe on one screen while the flight followed it on
        // another. See `StoryDoorState.keyPrefix`.
        let sourceKey = StoryDoorState.shared.namespaced(sourceKey)
        // Already wearing him: nothing to do. This is also what keeps the OPEN out of here — the
        // first person's cover was photographed at tap time and his slot is the flight's to hide
        // (`stageHeroOpen`), and re-photographing the card mid-dip would trade a clean picture
        // for a shrunken one.
        guard StoryZoomPresenter.coverSourceKey != sourceKey else { return }
        guard let view = liveView(sourceKey),
              let shot = StoryCardShot.renderBehindCover(view, cornerRadius: sourceRadius(sourceKey))
        else { return }
        StoryZoomPresenter.retargetCover(shot, sourceKey: sourceKey)
        MediaSourceVisibility.shared.hide(MediaOpenRects.key(.storyRow, sourceKey))
    }

    /// The live viewer for a story still being uploaded. Same presentation, same flight, same close —
    /// it differs only in that its content is a handoff view that swaps itself for the real viewer
    /// when the upload lands.
    static func openUploading(meName: String, mePhoto: String?,
                              from sourceKey: String = uploadingSourceKey,
                              onProfile: @escaping (StoryGroup) -> Void = { _ in },
                              onClosed: @escaping () -> Void = {}) {
        guard !StoryZoomPresenter.isActive else { return }
        request = nil
        // No group id to derive a namespace from, and none is wanted: this door is pinned to one
        // card and publishes nothing. Cleared rather than left, so the last visit's prefix cannot
        // reach a later one. See `StoryDoorState.keyPrefix`.
        StoryDoorState.shared.setKeyNamespace(openedWith: "", groupId: "")
        StoryDoorState.shared.uploadingOpen = true
        StoryDoorState.shared.uploadingLandedKey = nil
        let finish: () -> Void = {
            StoryDoorState.shared.uploadingOpen = false
            MediaSourceVisibility.shared.reveal()
            onClosed()
        }
        StoryZoomPresenter.present(
            UploadingStoryHandoff(meName: meName, mePhoto: mePhoto,
                                  heroSourceKey: sourceKey,
                                  onHeroClose: {
                                      // Same order as every other hero close: the source comes back
                                      // BEFORE the copy goes away, so the card lands on something
                                      // already identical to it. See `heroClose` below.
                                      MediaSourceVisibility.shared.reveal()
                                      DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                                          StoryZoomPresenter.finish()
                                          finish()
                                      }
                                  },
                                  onClose: {
                                      StoryZoomPresenter.closeWithDrift()
                                      finish()
                                  },
                                  onProfile: { grp in
                                      // Same order as the viewer's own `profile` exit below.
                                      finish()
                                      StoryZoomPresenter.finish { onProfile(grp) }
                                  }),
            coverFrom: liveView(sourceKey), coverRadius: sourceRadius(sourceKey),
            coverKey: sourceKey)
    }

    /// The uploading card's own rect key. One constant so the card that registers it and the door that
    /// flies to it cannot drift apart.
    static let uploadingSourceKey = "my-story-uploading"

    /// Take any open viewer away NOW, with no flight: a notification tap that has to land on a chat
    /// underneath, and anything else that needs the stack clear. Safe when nothing is open.
    ///
    /// This used to be two binding writes (`viewerGroup = nil`, `showUploadViewer = false`) on the
    /// screen that owned the covers. A presented screen cannot be dismissed that way, so every such
    /// site has to come through here or it silently stops working the day its door migrates.
    ///
    /// - Parameter then: runs once the viewer has really left the window (at once when nothing was
    ///   open). For a caller that navigates next: on iOS 26 the stage is still leaving a tick later,
    ///   and a chat pushed underneath it then misses its own appearance and draws blank (owner,
    ///   2026-10-11: story > profile > the chat button > an empty chat page).
    static func dismiss(then: (() -> Void)? = nil) {
        guard StoryZoomPresenter.isActive || StoryDoorState.shared.isOpen else { then?(); return }
        StoryDoorState.shared.uploadingOpen = false
        closed()
        StoryZoomPresenter.finish(then: then)
    }

    // MARK: - The viewer, and the three ways out of it

    private static func liveView(_ key: String) -> UIView? {
        MediaOpenRects.liveView(MediaOpenRects.key(.storyRow, key))
    }

    /// The radius the source is drawn with, so the cover shot can be cut to it and its corners can
    /// never carry the chat list into the flight.
    ///
    /// ⚠️ IT USED TO READ `r == 14 ? 24 : r`, and 14 is not a sentinel. It is what `MediaOpenRects`
    /// answers when nobody registered a radius AND it is a real number that real views report — the
    /// story reply card in a chat is drawn at exactly 14. So that line quietly rewrote the one source
    /// that had told the truth, and the story flew home with the story row's 24pt corners onto a card
    /// with 14pt ones. `registeredCornerRadius` returns nil for silence, which is the only way to
    /// tell the two apart. 24 stays as the fallback for genuine silence: it is this screen's number,
    /// not the chat bubble's.
    private static func sourceRadius(_ key: String) -> CGFloat {
        MediaOpenRects.registeredCornerRadius(MediaOpenRects.key(.storyRow, key)) ?? 24
    }

    /// Every exit runs this: put the tapped view back, release the row order, and reload the rings
    /// only AFTER the landing has settled. The just-seen bucket moves when the repo reloads, and
    /// re-sorting while the card is still settling makes the landing look like it missed.
    private static func closed() {
        let req = request
        request = nil
        StoryDoorState.shared.openGroup = nil
        // Hands the last person he watched to the row, to be restored once the re-sort below lands.
        StoryDoorState.shared.clearActive()
        MediaSourceVisibility.shared.reveal()
        // Every retained item view (each holding a live AVPlayer) and every generated frame goes
        // with the viewer. A story opened LATER starts at its beginning like every story app.
        StoryVideoHost.viewerClosed()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            Task { await StoriesRepository.shared.load(force: true) }
        }
        req?.onClosed()
    }

    /// 2026-09-24 decision D20: a story on screen went away for me (deleted, expired, or no longer
    /// visible). Re-feed the open viewer without it, the way the author's own delete does
    /// (`onDeletedRemaining` below): the same person's next story if they have one, else the next
    /// person, through `replaceContent`. Returns false when there is nothing left to show, or no
    /// viewer of ours is open, and the caller closes instead.
    /// ⛔ A REPOST OF MY OWN STORY, OPENED FROM INSIDE A VIEWER: my story takes this screen's place
    /// (owner 2026-10-13). Same in-place swap as `dropStory` (`replaceContent`, no dismiss, no
    /// present), so the friend's story is simply gone and nothing overlaps. Closing it lands on MY
    /// card in the Stories list (owner, 2026-10-13 evening; see the note in the body). False when no
    /// viewer of ours is up or the story is gone; the caller then takes the old path.
    static func swapToOwnStory(_ storyId: String) -> Bool {
        guard var next = request, let mine = StoriesRepository.shared.mine,
              mine.stories.contains(where: { $0.id == storyId }) else { return false }
        // ⛔ THE CLOSE LANDS WHERE THE VIEWER WAS OPENED FROM — owner 2026-11-29: opened from a
        // chat-list ring, the repost's pill, then a pull-down on my original flew to a card in the
        // middle of the screen. My card (keyed by my group id) lives on the Stories tab, which is
        // not the screen he is on; its stale rectangle was the "card in the middle".
        //
        // So only the Stories tab's own row (the one unpinned door, `openStoryFromRow` with no key)
        // keeps the 2026-10-13 rule below. Every other door is pinned to one anchor (the chat ring,
        // a profile circle, a link card) and keeps it, its cover and its hole through the hop.
        let fromStoriesRow = !next.pinned
        next.group = mine
        next.siblings = []
        next.startStoryId = storyId
        next.deliveredToMe = false
        next.pinned = true
        let door = StoryDoorState.shared
        door.openGroup = mine
        guard fromStoriesRow else {
            request = next
            StoryZoomPresenter.replaceContent(viewer(next, refeed: true))
            return true
        }
        // ⛔ THE CLOSE LANDS ON MY OWN CARD — owner 2026-10-13 (third report, build 908): swiping my
        // story down went back to the friend's place in the list; "return to the Stories list and
        // show my own story card, since the story open is my own". This reverses this morning's
        // "leave the list where it was" (the empty key + untouched active person). My card is
        // keyed by my group id in both the row and the list (`openStoryFromRow` opens `from: g.id`).
        next.sourceKey = mine.id
        request = next
        // My card carries no screen prefix (the friends page's `friendspage-` would name a card that
        // is not there), so the namespace is reset to the bare id before the person moves to me.
        door.setKeyNamespace(openedWith: mine.id, groupId: mine.id)
        // The person on screen is me now: the list scrolls my card into view (`activeSourceKey`
        // observer in StoriesTabView, the row's `scrollToActiveIfNeeded`), and the close leaves the
        // row on me (`restoreRowToUid`).
        door.setActive(sourceKey: mine.id, authorUid: mine.authorUid)
        StoryZoomPresenter.replaceContent(viewer(next, refeed: true))
        // The hole and the cover move to my card once the list has scrolled it in (a lazy list has
        // no view for it before). If the photograph still fails, `retarget` moves nothing and the
        // close fades instead of flying the friend's picture into my card.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { retarget(to: mine.id) }
        return true
    }

    static func dropStory(_ storyId: String) -> Bool {
        guard var next = request else { return false }
        var list = next.siblings.isEmpty ? [next.group] : next.siblings
        guard let gi = list.firstIndex(where: { $0.stories.contains { $0.id == storyId } }),
              let si = list[gi].stories.firstIndex(where: { $0.id == storyId }) else { return false }
        var g = list[gi]
        g.stories.remove(at: si)
        let landing: StoryGroup
        if g.stories.isEmpty {
            list.remove(at: gi)
            guard !list.isEmpty else { return false }
            landing = list[min(gi, list.count - 1)]
            next.startStoryId = nil
        } else {
            list[gi] = g
            landing = g
            next.startStoryId = g.stories[min(si, g.stories.count - 1)].id
        }
        next.group = landing
        if !next.siblings.isEmpty { next.siblings = list }
        request = next
        StoryDoorState.shared.openGroup = landing
        StoryZoomPresenter.replaceContent(viewer(next, refeed: true))
        return true
    }

    /// `refeed: true` builds the replacement viewer for a delete-with-stories-remaining swap: the
    /// screen is already up, so the new viewer must not replay the open flight (`heroStageOpen`).
    @ViewBuilder
    private static func viewer(_ req: Request, refeed: Bool = false) -> some View {
        // THE HERO CLOSE'S EXIT: the card has already flown home by the time this runs, so the screen
        // leaves with no animation of its own — anything else plays a second close over the one the
        // finger just drew.
        //
        // THE SOURCE COMES BACK BEFORE THE COPY GOES AWAY. The card had been landing on an EMPTY slot
        // and the slot was refilled in the same breath as the screen was torn down — two changes in
        // one frame, and whichever landed second was a visible swap. Revealing first is free: the
        // flying card is sitting exactly on top of the slot wearing its picture, so the real view
        // comes back underneath where nobody can see it.
        let heroClose: () -> Void = {
            MediaSourceVisibility.shared.reveal()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) {
                StoryZoomPresenter.finish()
                closed()
            }
        }
        // The close with nowhere to fly (the source scrolled away, or the viewers sheet was up): the
        // presenter answers with its short drift-away, then the same teardown.
        let close: () -> Void = {
            StoryZoomPresenter.closeWithDrift()
            closed()
        }
        // A profile cannot be presented from under our screen, so leave first and open on the next
        // tick. (The viewer's own header tap uses its INTERNAL profile sheet and never reaches this;
        // this is the belt for the paths that do.)
        let profile: (StoryGroup) -> Void = { grp in
            let onProfile = req.onProfile
            // `closed()` first and the profile once the screen is really gone — the repost-credit
            // freeze's fix (`reopen`), for the same reason: on iOS 26 the stage is still leaving a
            // tick later, and a presentation made then lands on it.
            closed()
            StoryZoomPresenter.finish { onProfile(grp) }
        }
        if let idx = req.siblings.firstIndex(where: { $0.id == req.group.id }), req.siblings.count > 1 {
            StoryViewer(groups: req.siblings, startIndex: idx, startStoryId: req.startStoryId,
                        heroDismiss: true, heroSourceKey: req.sourceKey, heroSourcePinned: req.pinned,
                        deliveredToMe: req.deliveredToMe,
                        heroStageOpen: !refeed,
                        onHeroClose: heroClose,
                        onClose: close,
                        onProfile: profile)
        } else {
            // ⚠️ THE SINGLE-BUCKET BRANCH NEEDS IT TOO, and this is where the first attempt would
            // have quietly done nothing: `StoryDoor.open(mine, among: [mine], …)` has ONE sibling,
            // so it lands here rather than in the pager above. A grid of one person's own stories is
            // exactly that shape.
            StoryViewer(group: req.group, startStoryId: req.startStoryId,
                        heroDismiss: true, heroSourceKey: req.sourceKey, heroSourcePinned: req.pinned,
                        deliveredToMe: req.deliveredToMe,
                        heroStageOpen: !refeed,
                        onHeroClose: heroClose,
                        onClose: close,
                        onProfile: profile,
                        onDeletedRemaining: { fresh in
                            // A story was deleted but more remain: swap the viewer for one fed the
                            // remaining bucket, in place. `replaceContent` forces a fresh identity,
                            // which is what the old cover's nil→fresh dance existed to do.
                            guard var next = request else { return }
                            next.group = fresh
                            next.siblings = []
                            request = next
                            StoryDoorState.shared.openGroup = fresh
                            StoryZoomPresenter.replaceContent(viewer(next, refeed: true))
                        })
        }
    }
}
