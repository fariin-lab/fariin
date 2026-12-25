import SwiftUI
import UIKit
import Combine
import FirebaseAuth

/// Ticking a row on or off, everywhere a list in this file has multi-select.
///
/// It exists because the three lists had drifted into three different answers: the chat list used
/// `.smooth(0.2)`, the archive list repeated that by hand, and the calls list had NO animation at
/// all, so its circle simply appeared. One function means a tick feels the same wherever you are.
///
/// The spring is deliberate. `.smooth` is a pure ease and reads as a fade; a light overshoot is what
/// makes a tick feel like it LANDED. It is small on purpose (0.24s, damping 0.7): this fires on every
/// row you touch while picking twenty of them, and anything bouncier becomes noise by the third tap.
///
/// ⚠️ The circle itself is Apple's, drawn by `List(selection:)` in edit mode, so the curve and the
/// haptic are the whole of what we control here. A tick that draws its check on and scales from
/// nothing needs our own view, which is a much larger change to this file — see the note on the
/// row's structural identity in `chatListRow`.
/// ⚠️ A `Binding`, NOT `inout`. `inout` on a `@State` property is copy-in/copy-out: the assignment
/// inside `withAnimation` would land on a local temporary and only be written back to the real
/// storage when this function RETURNS, which is after the transaction has closed. The tick would
/// snap, the code would look correct, and nothing would say so. A Binding's setter runs at the point
/// of assignment, so it is inside the transaction where it belongs.
@MainActor func toggleTick(_ id: String, in selection: Binding<Set<String>>) {
    // The system's own tick sound-and-feel. `.selectionChanged()` is the light one Apple uses for a
    // picker detent, NOT an impact — an impact on every row of a twenty-row selection is a hammer.
    UISelectionFeedbackGenerator().selectionChanged()
    var next = selection.wrappedValue
    if next.contains(id) { next.remove(id) } else { next.insert(id) }
    withAnimation(.spring(response: 0.24, dampingFraction: 0.7)) { selection.wrappedValue = next }
}

// ⚠️ `StoryPresentation` IS GONE, AND SO IS THE FLAT WINDOW DIM IT DROVE (2026-08-07).
//
// It was one bool that switched a `Color.black.opacity(0.45)` over this whole shell — tab bar
// included — for as long as a story cover was up. It existed because a cover cannot darken what is
// behind it: anything inside the cover shrinks with the cover. Every door is on `StoryZoomPresenter`
// now, and that screen paints its own wall on the flight's own fraction (`heroDim`), so the backdrop
// answers to the finger continuously instead of snapping to grey on the first frame and back to
// white on the last. That snap is what the owner called "not fluid, not bound to the story frame".
//
// Do not reintroduce a boolean dim to "help" a door. Two dims on one flight is two curves fighting
// over the same pixels, and only one of them can be the one his finger is drawing.

// Native TabView keeps both tabs permanently mounted -> the header avatar never
// unmounts/blinks on tab switch (the RN bug, solved structurally).
struct MainShell: View {
    var onSignOut: () -> Void
    private var call: CallService { CallService.shared }
    private var profile = ProfileStore.shared
    private var callsRepo = CallsRepository.shared   // @Observable: drives the missed-call tab badge
    @State private var settingsIcon: UIImage?
    /// ⚠️ 2, WHICH IS CHATS. Stories took slot 0 when the bar was rebuilt (2026-08-30) and Calls
    /// took slot 1 when he swapped the two middle tabs the same day. The app opens on Chats, so
    /// this number follows Chats wherever it sits — it is not a default of "first tab".
    @State private var tab = 2
    /// Was a story upload in flight on the last body pass? Drives the tab switch below; see its note.
    @State private var sawStoryUpload = false
    // Missed-call badge on the Calls tab: incoming missed calls newer
    // than the last time the tab was viewed. Local-only "seen" watermark.
    @AppStorage("callsSeenAt") private var callsSeenAt: Double = 0
    /// ⛔ AND THE MISSED CALLS ACTUALLY SEEN, BY ID — owner, 2026-10-11: "after I viewed that
    /// missed call, the next missed call badges all the old ones too". The time watermark alone
    /// trusted every row's date to sit still and to sort against the newest row loaded; a row whose
    /// date moved past the mark came back as new. A missed call that was on screen in the Calls tab
    /// is remembered by its id and never counts again, whatever its date does. Newest 300 kept.
    @AppStorage("callsSeenIds") private var callsSeenIdsRaw: String = ""
    private var callsSeenIds: Set<String> { Set(callsSeenIdsRaw.split(separator: ",").map(String.init)) }
    private var missedBadge: Int {
        let seen = callsSeenIds
        return callsRepo.calls.filter {
            $0.missedIncoming && $0.date.timeIntervalSince1970 > callsSeenAt && !seen.contains($0.id)
        }.count
    }
    /// audit M-089, 2026-10-07: the badge only refreshed on my own calls (the history has no
    /// listener), so a call missed while the app slept never badged until a relaunch.
    @Environment(\.scenePhase) private var scenePhase
    /// audit M-089, 2026-10-07: "seen" is the newest row actually LOADED, not the clock. Opening the
    /// tab set the watermark to now before the reload had fetched anything, so a missed call that
    /// arrived meanwhile (its row is dated when it rang, earlier than now) was born already seen and
    /// never badged. Only moves forward.
    private func markCallsSeen() {
        let missed = callsRepo.calls.filter(\.missedIncoming).map(\.id)
        if !missed.isEmpty {
            var ids = callsSeenIdsRaw.split(separator: ",").map(String.init)
            let have = Set(ids)
            ids += missed.filter { !have.contains($0) }
            if ids.count > 300 { ids.removeFirst(ids.count - 300) }
            let raw = ids.joined(separator: ",")
            if raw != callsSeenIdsRaw { callsSeenIdsRaw = raw }
        }
        guard let newest = callsRepo.calls.first?.date.timeIntervalSince1970, newest > callsSeenAt else { return }
        callsSeenAt = newest
    }

    // CONVERSATIONS WAITING, NOT MESSAGES WAITING — how the standard messengers badge it. One person
    // sending five messages moves this by ONE, not five: the badge answers "how many chats do I need to
    // open", which is the question a chat list badge is actually for.
    //
    // The filter is deliberately the same one `markAllRead` uses, so the badge and the action that
    // clears it can never disagree about what counts: not cleared, not archived, and not a chat we have
    // silently blocked (a blocked contact's messages never badge a row either).
    //
    // It is computed, not stored, so it needs no invalidation: opening a chat, marking one read, or a
    // new message arriving all change `repo.conversations`, and @Observable re-reads this on the spot.
    private var chatsRepo = ConversationsRepository.shared
    private var unreadChatsBadge: Int {
        let me = AuthService.shared.uid ?? ""
        guard !me.isEmpty else { return 0 }
        // The official channel counts here exactly like any other chat. It is MUTED, not silent:
        // muting stops the noise, it does not hide that something arrived, and a row showing an
        // unread badge while the tab above it shows none is the kind of disagreement that reads as
        // a bug (the same rule the blocked-chat audit landed on).
        // D5 (owner 2026-11-12): a private chat's unread as its row shows it (`shown`).
        let rows = chatsRepo.conversations.map { chatsRepo.shown($0, me: me) }
        return (rows + [OfficialChannelStore.shared.listEntry].compactMap { $0 }).filter {
            !$0.isCleared(me) && !$0.isArchived(me) && !$0.isBlockedByMe(me)
                && (Flags.groupsEnabled || !$0.isGroup)   // audit: a hidden legacy group badged a list that refused to show it
                // A pending request is not in this list any more (see `visible`), so it does not
                // badge the tab either; its count is on the Message Requests menu entry instead.
                && MessageRequests.stance($0, myUid: me) != .incoming
                // `hasUnreadMark`, not a count: a chat you marked unread yourself still badges the
                // tab, it just does not claim a number. See Conversation.unread.
                && $0.hasUnreadMark(me)
        }.count
    }

    init(onSignOut: @escaping () -> Void) {
        self.onSignOut = onSignOut
        // My photo on the tab's FIRST frame (owner 2026-11-30: a person glyph after a cold start,
        // then his face). `.task` below only runs after the first frame; this reads the disk now.
        _settingsIcon = State(initialValue: SelfTabIcon.firstFrame())
    }

    var body: some View {
        // iOS 26 gets the new `Tab` API: floating Liquid-Glass pill (Chats · Calls · Settings)
        // with a native selected-tab highlight, plus the `.search` role tab drawn as the
        // SEPARATE circular button detached to the right. Older OS (deployment target 17.0)
        // can't use the `Tab` API, so it falls back to the classic `.tabItem` bar with a
        // normal 4th Search tab — same screens, just not the floating/detached styling.
        tabsLandingOnPostedStory
        // THE VOICE NOTE THAT IS STILL PLAYING is no longer mounted here: owner, 2026-09-29, it goes
        // UNDER each tab's header (below the search field), so each tab root carries
        // `voiceNoteBarSlot()` inside its own NavigationStack. A mount on this shell can only ever
        // sit above every header.
        // (The window dim that used to live here is gone — see the note above `MainShell`. The
        // presenter's own wall covers the tab bar and every tab's content, because it IS a screen
        // over them, and it is driven by the flight's fraction rather than by a bool.)
        // A pending chat (from a notification tap or the Calls "Go to Chat" menu) must
        // foreground the Chats tab — otherwise it opens on a hidden tab and looks like a no-op.
        .onChange(of: AppRouter.shared.pendingChatId) { _, id in
            if id != nil { tab = 2 }   // 2 = Chats: Stories took 0 and Calls took 1
        }
        // Which tab's stack may take a chat pushed under the story viewer (StoryUnderPush).
        .onChange(of: tab) { _, t in AppRouter.shared.visibleTab = t }
        // REMOVED: the conversations delta-detector banner. It was the SECOND in-app banner system.
        // `InAppBannerCenter`, added in build 383 and mounted on RootView, is driven by the push actually
        // arriving while the app is foregrounded — so one incoming message tripped both: the push fired
        // that one, and the Firestore listener updating the conversation fired this one. Two banners for
        // one message (user report).
        //
        // The push-driven one is the keeper: it rides above every screen rather than only MainShell, it
        // shows nothing for the chat you are already looking at, and it plays the chosen tone itself.
        // `InAppNotify` stays as a type because the Settings sound picker uses its `playTone` preview —
        // it just no longer presents anything.
        //
        // Known trade-off, stated rather than hidden: with notification permission denied there is no
        // push, so there is no in-app banner either. The delta detector used to cover that case. Showing
        // everyone two banners to serve a user who has switched notifications off is the wrong trade.
        // Keep Media (Settings > Storage): age out old re-downloadable photo cache on launch.
        .task {
            let d = UserDefaults.standard.integer(forKey: "keepMediaDays")
            if d > 0 { DiskImageCache.shared.sweep(olderThanDays: d) }
            // Leftovers in tmp (audit 06 F10): a decrypted view-once voice note left by a kill while
            // its page was open, and whole copies of picked videos, never removed after the send.
            // Upload files are left alone: a background upload may still be using them.
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                let tmp = fm.temporaryDirectory
                // "voice-once-" covers both one-time voice copies: the player's "voice-once-<id>"
                // and the page's "voice-once-page-<id>" (audit L22: only the page's was swept).
                let rules: [(String, TimeInterval)] = [("voice-once-", 600), ("pick-", 1800), ("story-up-", 86_400)]
                for name in (try? fm.contentsOfDirectory(atPath: tmp.path)) ?? [] {
                    guard let age = rules.first(where: { name.hasPrefix($0.0) })?.1 else { continue }
                    let url = tmp.appendingPathComponent(name)
                    let made = (try? fm.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? Date()
                    if Date().timeIntervalSince(made) > age { try? fm.removeItem(at: url) }
                }
            }
        }
        // An invite deep link (kulan://g/<code>) presents its Join sheet from the Chats tab — foreground
        // it so the sheet isn't dropped on a hidden tab.
        // 2026-10-19 groups v2: a public group's join page (GroupDirectory.open) likewise.
        // A channel admin invite too (bug hunt K-69): its sheet lives on the Chats tab.
        .onChange(of: AppRouter.shared.pendingInviteCode != nil || AppRouter.shared.pendingPublicGroup != nil
                  || AppRouter.shared.pendingAdminInvite != nil) { _, on in
            if on { tab = 2 }   // 2 = Chats: Stories took 0 and Calls took 1
        }
        // The widget's Add story. A task, not onChange: a cold launch sets it before this exists.
        .task(id: AppRouter.shared.pendingAddStory) {
            guard AppRouter.shared.pendingAddStory else { return }
            AppRouter.shared.pendingAddStory = false
            tab = 0
            guard AppLimits.shared.storiesEnabled, !StoriesService.shared.dailyLimitReached else { return }
            StoryCameraDoor.open()
        }
        // ⛔ A TAPPED "POSTED A NEW STORY" (owner 2026-12-03): that author's stories open in the viewer
        // at the new one. A task for the same reason as Add story above (a cold launch sets the intent
        // before the shell exists). The intent is cleared at the END: clearing it first would change
        // this task's id and cancel it mid-wait. Gone, expired, hidden or blocked: the Stories page.
        .task(id: AppRouter.shared.pendingStoryPush) {
            guard let tap = AppRouter.shared.pendingStoryPush else { return }
            defer { if AppRouter.shared.pendingStoryPush == tap { AppRouter.shared.pendingStoryPush = nil } }
            guard Date().timeIntervalSince(tap.at) < 600, AppLimits.shared.storiesEnabled else { return }
            tab = 0
            let repo = StoriesRepository.shared
            func target() -> StoryGroup? {
                guard !StoryPrefs.isHidden(tap.author), !BlockList.snapshot.contains(tap.author) else { return nil }
                return repo.others.first { g in
                    g.authorUid == tap.author && (tap.storyId.isEmpty || g.stories.contains { $0.id == tap.storyId })
                }
            }
            // Cold start: the row lands a beat after the shell, and a just-posted story can land after
            // the row's first (cached) paint. Up to 10 s; 3 s once the row is real knowledge.
            var waited = 0
            while target() == nil, waited < 40, !(repo.didLoad && waited >= 12) {
                try? await Task.sleep(nanoseconds: 250_000_000)
                if Task.isCancelled { return }
                waited += 1
            }
            guard let g = target(), !StoryDoor.isOpen else { return }
            StoryDoor.open(g, from: "", startStoryId: tap.storyId.isEmpty ? nil : tap.storyId, deliveredToMe: true)
        }
        // Call UI is mounted at the root (CallContainer in RootView) so it survives all
        // navigation. Here we only start listening for incoming calls.
        .onAppear {
            call.observeIncoming()
            // Fresh install: a 0 watermark counted EVERY historical missed call in the badge —
            // treat everything before first launch as seen. (Same unit as the compare above: seconds.)
            if callsSeenAt == 0 { callsSeenAt = Date().timeIntervalSince1970 }
        }
        .task(id: profile.me?.photoUrl) { await loadSettingsIcon() }
        // ⚠️ `previousTab` IS GONE WITH THE SEARCH TAB. It existed for one reason: the detached
        // search circle had to know whether it was searching Chats, Calls or Settings, so the
        // shell remembered where you came from. Search lives on its own page now and each page
        // knows what it searches, so there is nothing left to remember.
        .onChange(of: tab) { _, new in
            if new == 1 { markCallsSeen() }   // viewing Calls clears the badge (audit M-089: rows loaded so far)
            // ⛔ RE-ENTERING STORIES IS THE REFRESH — owner, 2026-09-11: "when the user leaves the
            // stories context and comes back, for example by switching to another tab and then
            // returning, refresh the story state and apply the new position". Dropping the hold
            // lets the row re-sort, so a story he watched last session takes its new place here and
            // nowhere else. See `StoryDoorState.orderHeldForSession`.
            //
            // ⚠️ ON THE TAB, NOT ON THE PAGE'S `onAppear`. That fires when a pushed page is popped
            // too — coming back from Glowing or All Friends is still the Stories context, and
            // re-sorting the row under him there is the jump this whole change exists to stop.
            if new == 0 { StoryDoorState.shared.releaseOrderHold() }
        }
        // New records landing while the user is already ON the Calls tab count as seen too.
        .onChange(of: callsRepo.calls) { _, _ in
            if tab == 1 { markCallsSeen() }   // audit M-089: up to the newest row now loaded
        }
        // audit M-089, 2026-10-07: back from the background, look for calls missed meanwhile so the
        // badge shows them. The repository's 30 s TTL keeps a quick app switch from re-reading.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await CallsRepository.shared.load() }
                OfficialStories.shared.refresh()   // Fariin's stories; a 5-minute floor inside
            }
        }
        // Load call history at startup so the badge is right before the tab is ever opened
        // (CallsView's own .task keeps it fresh after; the 30s TTL stops double-fires).
        // STAGGERED ~1.5s (deferred app-readiness): this isn't needed for the first frame, and launching
        // it alongside the chat-list listener + key warm + stories load made a main-thread stampede in
        // the fragile launch window. Delaying non-critical launch work spreads the load out.
        .task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await CallsRepository.shared.load()
        }
    }

    // Your profile photo as the Settings tab icon (full-color circle); falls back to a
    // person glyph — outline when inactive, filled when this tab is active. SwiftUI does NOT
    // auto-swap a base SF Symbol to its .fill on selection (it only tints), so we pick it.
    /// ⛔ A PRE-RENDERED GLYPH, BECAUSE A TAB ITEM DROPS VIEW MODIFIERS. His screenshot: the
    /// Stories icon came in at roughly twice the others and sat over its own label.
    ///
    /// `ic_stories.svg` declares an intrinsic 64pt and `ic_chat.svg` declares 27, which is the whole
    /// difference — Chats has been correct by accident. The 64 is deliberate and must stay: MenuIcon
    /// measures the ink on something big so the trim does not turn on a few edge pixels.
    ///
    /// `.resizable().frame(25)` does not fix it either. A tab item is converted to a native UIKit
    /// element and that conversion drops view modifiers — the same failure `MenuIcon`'s own comment
    /// records from the menus and the swipe actions, twice. Baking the size into the bitmap is the
    /// one thing the conversion cannot ignore, so this uses the same renderer they do.
    @ViewBuilder private var storiesTabLabel: some View {
        // ⛔ `ic_stories_fill` IS THE OUTLINE'S OWN GEOMETRY, NOT A NEW DRAWING. He asked for this
        // tab to fill like the others, so the front card of the existing mark is filled solid and
        // the plus is knocked OUT of it with `fill-rule="evenodd"` — the plus has to be a hole
        // rather than a white shape, because these assets render as TEMPLATES and a white fill
        // would be repainted with everything else.
        //
        // The back card stays a stroke on purpose. Filling both would need the front card
        // subtracted out of the back one to keep the gap between them, which is boolean geometry
        // and not something to hand-write into a path. One solid card behind one outlined card
        // reads as "selected" and keeps the mark he approved.
        // ⛔ ALWAYS THE FILLED MARK — owner, 2026-09-09, with the bar photographed: "icons i need
        // always Is Filled not outline". The outline asset is no longer reached from here; selection
        // is carried by the colour and by the bar's own pill, which is what he is looking at when he
        // says the filled one is how it looked before.
        // ⛔ HIS NEW MARK — owner, 2026-09-11, with the SVG: the two stacked cards, filled, for
        // this tab. `ic_stories_fill` (the card with the plus knocked out) is left in the catalogue
        // rather than overwritten, because the PLUS in it is what makes it mean "add a story" and
        // the Add Story actions still want exactly that.
        //
        // ⚠️ THE NOTE ABOVE ABOUT THE PLUS BEING KNOCKED OUT NO LONGER DESCRIBES THIS ICON. It
        // describes `ic_stories_fill`, which this line used to draw; it is kept because that asset
        // is still live on the Add Story menu items and the reasoning is still true of it.
        // Owner 2026-12-03: the tab is "News" once the News feed is on for this account (the page
        // then holds channel posts AND friends' stories). Without it the page is stories only, so
        // the old name stays. `NewsFeature.isOn` is live: the label follows the rollout.
        Label { Text(NewsFeature.isOn ? "News" : "Stories") } icon: { MenuIcon("ic_stories_stack_fill", size: 25) }
    }

    /// ⛔ THE ICON ACTUALLY SWAPS NOW, AND THE OLD CODE ONLY LOOKED LIKE IT DID.
    ///
    /// `Tab("Calls", systemImage: tab == 1 ? "phone.fill" : "phone", value: 1)` takes the icon's
    /// NAME and keeps whichever it was handed, so that ternary was read exactly ONCE, at launch,
    /// when the selected tab was not Calls. No build has ever drawn the filled phone. It reads like
    /// working code and has been dead since it was written.
    ///
    /// The `label:` closure form is re-evaluated when `tab` changes, which is the whole fix, and the
    /// Settings tab has quietly proved it for months.
    ///
    /// His call, 2026-08-30, after reading what the reference does on a tap: three things change
    /// there — a different drawing, a different colour, and a small animation. He asked for BLACK on
    /// the selected tab, so ours is a filled glyph in `.primary` against an outline in `.secondary`.
    ///
    /// ⚠️ THE COLOUR HALF MAY NOT TAKE. The tab bar is native UIKit under SwiftUI and it tints its
    /// own items; a `foregroundStyle` on the label is advice it is free to ignore, the same way it
    /// ignores `.resizable()`. The glyph swap does not depend on the colour landing.
    @ViewBuilder private var chatsTabLabel: some View {
        Label {
            Text("Chats")
        } icon: {
            // ⛔ ALWAYS FILLED — owner, 2026-09-09. `ic_chat_outline` is no longer reached from the
            // tab bar; the note above about the swap being live still explains why the closure form
            // is used, and it stays because the colour below depends on the same re-evaluation.
            MenuIcon("ic_chat", size: 25)
        }
    }

    @ViewBuilder private var callsTabLabel: some View {
        Label {
            Text("Calls")
        } icon: {
            // ⛔ PRE-RENDERED, BECAUSE A TAB BAR SUBSTITUTES THE `.fill` VARIANT BY ITSELF. His
            // report on 721: "the call one is always full, tap or not". The ternary was right and
            // the system was overriding it — UIKit's tab bar asks SF Symbols for the FILLED variant
            // of whatever symbol it is handed, so `phone` and `phone.fill` both arrive filled.
            //
            // Handing it a bitmap ends the argument: there is no symbol left for it to substitute.
            // Same renderer as the other three tabs, so all four are now one mechanism.
            //
            // ⚠️ THE COST, STATED: a bitmap cannot play `.symbolEffect(.replace)`, so the swap is
            // instant rather than animated. Theirs animates; ours is correct first.
            // ⛔ `.environment(\.symbolVariants, .none)`, NOT `.symbolVariant(.none)`, AND THE
            // DIFFERENCE IS THE WHOLE BUG.
            //
            // A tab bar deliberately forces the FILLED variant of any SF Symbol it is given — that
            // is documented behaviour since iOS 15, and it is why build 722 showed a filled phone
            // whether or not Calls was the selected tab. My first attempt to refuse it used
            // `.symbolVariant(.none)`, which COMBINES with the variant already in the environment
            // rather than replacing it, so the bar's `.fill` survived and nothing changed. Writing
            // the environment value directly is what overwrites it.
            //
            // Kept as a real symbol rather than the bitmap the other tabs use, deliberately: a
            // symbol is the only thing iOS can fill progressively as the glass pill glides over it,
            // which is the effect he is asking for. A bitmap forecloses it.
            //
            // ⚠️ IF THIS STILL COMES BACK FILLED, the environment is not the lever either and the
            // answer is that the bar simply cannot show an unselected symbol. Then this goes back to
            // `MenuIcon(system:)`, which does work, and the smooth fill needs a hand-built tab bar —
            // which is how the reference app does it: no system tab bar at all, and each icon is a
            // one-shot animation file (`AnimatedStickerNode`, `playbackMode: .once`, TabBarNode).
            // ⛔ ALWAYS FILLED — owner, 2026-09-09. Everything above is the history of fighting the
            // bar to get an OUTLINE phone when Calls was not selected. He has now asked for the
            // opposite on all four tabs, so the fight is over: the bar wants to fill a symbol, and
            // we want it filled. `.environment(\.symbolVariants, .none)` is removed rather than left
            // in place, because it existed only to refuse the fill and would now be working against
            // the thing it sits next to.
            Image(systemName: "phone.fill")
        }
    }

    @ViewBuilder private var settingsTabLabel: some View {
        Label {
            Text("Settings")
        } icon: {
            if let ui = settingsIcon {
                Image(uiImage: ui).renderingMode(.original)
            } else {
                // ⛔ ALWAYS FILLED — owner, 2026-09-09. This branch is only reached before his photo
                // has loaded; the photo itself is already a filled circle, so the fallback now
                // matches it instead of flicking from an outline to a face.
                Image(systemName: "person.crop.circle.fill")
            }
        }
    }

    /// The tab view, plus the one observer that lands a posted story on the Chats tab.
    ///
    /// ⚠️ A PROPERTY RATHER THAN ANOTHER MODIFIER ON `body`, and that is not style. Adding this
    /// `onChange` directly to the body's chain tipped it past the type-checker's budget — "unable to
    /// type-check this expression in reasonable time" — which this file has hit before. A separate
    /// property gets its own budget and the chain in `body` is left as it was.
    ///
    /// ⛔ A POSTED STORY LANDS YOU ON THE CHATS TAB — owner, 2026-08-25, after posting: the camera
    /// was still on screen, and behind it he had no sight of the story he had just sent.
    ///
    /// The reference app switches to its chat list BEFORE the upload even starts, then scrolls that
    /// list's story row to your own avatar, and only then lets the editor collapse into it — so the
    /// uploading ring is what you are looking at when the editor leaves. Ours draws that ring in the
    /// row's first slot; this is the half that takes you to it, and `StoriesRowUIKit.applyMyCard`
    /// brings the row itself back to the front.
    ///
    /// ⚠️ KEYED TO THE UPLOAD STARTING, not to the post button, because that is the one signal that
    /// exists wherever a story can be posted from — the camera, the library picker, a text story, the
    /// audience sheet. A flag at each of those call sites would be four places to keep in step and a
    /// fifth to forget.
    private var tabsLandingOnPostedStory: some View {
        Group {
            if #available(iOS 26.0, *) {
                modernTabView
            } else {
                legacyTabView
            }
        }
        // ⛔ THE SELECTED TAB IS BLUE — owner, 2026-09-11: "the active one always make blue, like
        // Apple. Now the active one is Chats; if I go to Calls, make Calls and the text Calls
        // blue." Icon AND label, which is what a tint does and what a per-item colour was not.
        //
        // ⚠️ THIS REVERSES HIS 2026-09-02 "follow my app color is black and white" FOR THIS ONE
        // CONTROL, deliberately and on his newer word. That rule still holds everywhere else — it
        // is why the Glowers switch, the audience badges and the Post Story capsule all carry no
        // colour. A tab bar is the one place he has asked for the system's blue, because a tab bar
        // is the one control people read as the platform's rather than as the app's.
        //
        // ⚠️ A TINT, NOT THREE MORE `foregroundStyle`s, AND THE OLD ONES HAD TO GO FIRST. Each
        // label painted itself `Color.primary` when selected, and a style set ON the label wins
        // over the bar's tint — so tinting alone would have changed nothing while they stood. With
        // them gone the system colours the selected item and greys the rest, which is the whole of
        // "like Apple" and keeps working if he ever changes this again.
        //
        // ⚠️ SETTINGS IS THE EXCEPTION AND STAYS ONE. Its icon is his profile photograph, drawn
        // `.renderingMode(.original)` so it keeps its own colours; a tint has nothing to say about
        // a photo. Its LABEL still follows the tint, which is the right half to follow.
        //
        // ⛔ AND EVERY TAB'S CONTENT TAKES `.tint(.primary)` BACK — owner, 2026-09-11, with the
        // whole of Settings blue: "i said only bottom bar but all my setting and text is goin
        // blue". A tint is an ENVIRONMENT value, not a property of the bar: set here it reaches
        // the bar AND everything inside every tab, so it repainted the settings glyphs, the
        // chevrons and every plain Button in the app. `KulanApp` sets `.tint(.primary)` above this
        // view, which is the black-and-white rule, and this line was overriding it wholesale.
        //
        // So the blue is applied here, where the bar reads it, and each tab's ROOT restores the
        // app's own tint for its content. The bar is outside those roots and keeps the blue.
        .tint(Color.fariinAction)
        .onChange(of: StoriesService.shared.uploading) { _, uploading in
            let wasUploading = sawStoryUpload
            sawStoryUpload = uploading
            guard uploading, !wasUploading, tab != 0 else { return }
            tab = 0
        }
    }

    /// `$tab`, plus the second tap on the tab already open (TabReselect): back to the root, then
    /// to the top of the list.
    private var tabSelection: Binding<Int> {
        Binding(get: { tab }, set: { new in
            if new == tab { TabReselect.post(new) }
            tab = new
        })
    }

    @available(iOS 26.0, *)
    private var modernTabView: some View {
        TabView(selection: tabSelection) {
            // ⚠️ BACK TO HOW IT WAS, ON THE OWNER'S WORD (2026-08-19). A whole afternoon went into
            // making these two icons swap between outline and filled on selection, it shipped to a
            // browser preview, he looked at it and said something was still off and he needs time to
            // decide. So this is the original, unchanged, and the decision is parked.
            //
            // ⚠️ AND THE LINE BELOW DOES NOT DO WHAT IT LOOKS LIKE IT DOES. `Tab(_:systemImage:value:)`
            // takes the icon's NAME and keeps the one it was handed, so this ternary is read exactly
            // once, at launch, with tab == 0 — Calls has therefore been permanently `phone` since it
            // was written, and no build has ever shown `phone.fill` here. It is left in place because
            // that IS the behaviour he is looking at and asked to keep for now. Making it real needs
            // the `label:` closure form. Do not "fix" it as a typo, and read the memory note first:
            // it holds the Apple guidance, why a black tint leaves the capsule as the only signal,
            // and the outline asset that is already drawn and waiting (`ic_chat_outline`).
            // ⛔ STORIES FIRST, AND SEARCH IS NOT A TAB ANY MORE — his call, 2026-08-30, off two
            // mockups. Search belongs at the top of the page it searches: Calls has had its own bar
            // for months and Chats has one now, which is what the detached circle was standing in
            // for. Settings gets none at all, on his word.
            // ⚠️ `ic_stories`, THE APP'S OWN GLYPH, NOT AN SF SYMBOL. His mockup of the bar draws
            // the stacked cards with a plus — the same mark the Stories tab's own add button wears,
            // so the tab and the action that fills it are one drawing. SF Symbols has nothing that
            // reads as "stories", and the circle-dashed stand-in that was here first read as a
            // loading state.
            Tab(value: 0) {
                StoriesTabView(onSignOut: onSignOut).tint(.primary)
            } label: {
                storiesTabLabel
            }
            // ⛔ CALLS SITS BESIDE STORIES, CHATS SITS BESIDE SETTINGS — his call, 2026-08-30.
            // The two middle tabs are swapped from where they were this morning; the indices
            // follow the position, so Calls is 1 and Chats is 2 everywhere in this file.
            Tab(value: 1) {
                CallsView().tint(.primary)
                    .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { if ($0.object as? Int) == 1 { TabReselect.popOrScrollToTop() } }
            } label: {
                callsTabLabel
            }
            .badge(missedBadge)   // 0 hides it
            Tab(value: 2) {
                ChatsView(onSignOut: onSignOut).tint(.primary)
                    .modifier(PlayerMiniButtonSlot())   // the folded player's round button (2026-11-21)
            } label: {
                chatsTabLabel
            }
            .badge(unreadChatsBadge)   // 0 hides it, same as the Calls tab
            Tab(value: 3) {
                SettingsView(onSignOut: onSignOut, asTab: true).tint(.primary)
                    .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { if ($0.object as? Int) == 3 { TabReselect.popOrScrollToTop() } }
            } label: {
                settingsTabLabel
            }
        }
        // ⛔ THE PLAYER IN THE TAB BAR — owner's M1/M2 design, 2026-11-21. iOS 26.2+ only; older
        // systems keep the floating bar on each tab's root (`voiceNoteBarSlot`). The tab bar never
        // shrinks; only on the chat list (tab 2) does scrolling down fold the player into a button.
        .modifier(PlayerTabAccessory(foldOnScroll: tab == 2))
    }

    private var legacyTabView: some View {
        TabView(selection: tabSelection) {
            StoriesTabView(onSignOut: onSignOut)
                .tint(.primary)
                .tabItem { storiesTabLabel }
                .tag(0)
            CallsView()
                .tint(.primary)
                .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { if ($0.object as? Int) == 1 { TabReselect.popOrScrollToTop() } }
                .tabItem { callsTabLabel }
                .badge(missedBadge)
                .tag(1)
            ChatsView(onSignOut: onSignOut)
                .tint(.primary)
                .tabItem { chatsTabLabel }
                .badge(unreadChatsBadge)
                .tag(2)
            SettingsView(onSignOut: onSignOut, asTab: true)
                .tint(.primary)
                .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { if ($0.object as? Int) == 3 { TabReselect.popOrScrollToTop() } }
                .tabItem { settingsTabLabel }
                .tag(3)
        }
    }

    private func loadSettingsIcon() async {
        // ⚠️ NO PHOTO MEANS TAKE THE OLD ONE DOWN, and that is the half this was missing. Removing
        // your picture writes an EMPTY `photoUrl`, so this ran, failed to make a URL out of "", and
        // returned — leaving `settingsIcon` holding the photograph that had just been deleted. The
        // tab kept showing it for the rest of the session, and it is the one place in the app that
        // draws your picture without going through `AvatarView`.
        // No profile read yet is not "no photo": keep the first-frame seed (`SelfTabIcon`) up until
        // the record answers.
        guard let me = profile.me else { return }
        guard let s = me.photoUrl, !s.isEmpty else {
            SelfTabIcon.remember(nil)
            await MainActor.run { settingsIcon = nil }
            return
        }
        SelfTabIcon.remember(s)
        if let warm = SelfTabIcon.icon(for: s) {
            await MainActor.run { settingsIcon = warm }
            return
        }
        // Persistent cache first (same store as every other avatar) — was a raw URLSession fetch that
        // re-downloaded my own profile photo on every launch.
        // 2026-09-25: through `ProfilePhotoLoader`, the one avatar pipeline (shared download, retry).
        var img = await ProfilePhotoLoader.shared.avatar(s)
        if img == nil, let ui = await DiskImageCache.shared.image(for: s) {
            img = ui
        }
        guard let img else { return }
        let circ = SelfTabIcon.make(img, for: s)
        await MainActor.run { settingsIcon = circ }
    }
}

/// My own photo as the Settings tab icon, ready on the FIRST frame of a cold start.
///
/// ⛔ Owner 2026-11-30: after a kill and reopen the tab showed the person glyph for a second, then
/// his face, while every chat row's photo was there at once. Rows seed `AvatarView` synchronously
/// from the disk cache in their initialiser; the tab only had `.task`, which runs after the first
/// frame and then waits for an async disk read. This is the synchronous half: the url from my
/// profile record, else the last url this account drew (kept per uid, so it works even in a launch
/// where the record is not in memory yet), read through `ProfilePhotoLoader.cachedAvatar` (memory,
/// then the file on disk). Only the url string is kept here; the picture stays in the one cache
/// that sign-out wipes. No cached file means nil, and the glyph as before.
enum SelfTabIcon {
    /// The circle drawn last, by url, so a body pass never redraws it.
    private static var memo: (url: String, icon: UIImage)?

    private static func key(_ uid: String) -> String { "selfTabPhotoUrl.\(uid)" }

    static func firstFrame() -> UIImage? {
        let url: String?
        if let me = ProfileStore.shared.me {
            url = me.photoUrl
        } else if let uid = Auth.auth().currentUser?.uid {
            url = UserDefaults.standard.string(forKey: key(uid))
        } else {
            url = nil
        }
        guard let url, !url.isEmpty else { return nil }
        return icon(for: url)
    }

    /// The tab circle for this url from memory or disk, or nil. Synchronous.
    static func icon(for url: String) -> UIImage? {
        if let m = memo, m.url == url { return m.icon }
        guard let img = ProfilePhotoLoader.shared.cachedAvatar(url) else { return nil }
        return make(img, for: url)
    }

    static func make(_ img: UIImage, for url: String) -> UIImage {
        let circ = img.circularIcon(28)   // tab-icon size — 56 overflowed onto the label
        memo = (url, circ)
        return circ
    }

    /// The url my record carries now; nil or empty = no photo, so the next launch draws the glyph.
    static func remember(_ url: String?) {
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let d = UserDefaults.standard
        if d.string(forKey: key(uid)) != (url ?? "") { d.set(url ?? "", forKey: key(uid)) }
    }
}

// Render a circular, aspect-filled thumbnail for use as a (non-tinted) tab-bar icon.
private extension UIImage {
    func circularIcon(_ size: CGFloat) -> UIImage {
        let s = CGSize(width: size, height: size)
        return UIGraphicsImageRenderer(size: s).image { _ in
            UIBezierPath(ovalIn: CGRect(origin: .zero, size: s)).addClip()
            let scale = Swift.max(s.width / self.size.width, s.height / self.size.height)
            let d = CGSize(width: self.size.width * scale, height: self.size.height * scale)
            self.draw(in: CGRect(x: (s.width - d.width) / 2, y: (s.height - d.height) / 2,
                                 width: d.width, height: d.height))
        }.withRenderingMode(.alwaysOriginal)
    }
}

// Pending outbound call awaiting the user's confirm — thread-view parity (its call-history
// rows ask first); these surfaces dialed instantly on a stray tap.
struct PendingCall: Identifiable {
    let uid: String
    let name: String
    let photo: String?
    let video: Bool
    var id: String { uid + (video ? "-v" : "-a") }
}

/// The Calls list's two call-link delete alerts: the confirm (same words as the link's own details
/// page) and the failure. Its own modifier so the list's body stays small enough to type-check.
private struct CallLinkDeleteAlerts: ViewModifier {
    @Binding var link: SavedCallLink?
    @Binding var failed: Bool
    let onDelete: (SavedCallLink) -> Void

    func body(content: Content) -> some View {
        content
            .alert("Delete this call link?",
                   isPresented: Binding(get: { link != nil }, set: { if !$0 { link = nil } }),
                   presenting: link) { l in
                Button("Delete", role: .destructive) { onDelete(l) }
                Button("Cancel", role: .cancel) {}
            } message: { l in
                // audit M-023, 2026-10-07: deleting the link of the call I am in also ends that
                // call for everyone (the server closes its room first), so the confirm says so.
                Text(!l.admin ? "It will be removed from your list."
                     : inCallOnLink(l) ? "People who have it will no longer be able to join, and the call on this link will end for everyone."
                     : "People who have it will no longer be able to join.")
            }
            .alert("Couldn't delete call link", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check your connection and try again.")
            }
    }

    /// audit M-023: the live group call is this link's call.
    private func inCallOnLink(_ l: SavedCallLink) -> Bool {
        let group = GroupCallService.shared
        return group.isActive && group.isLink && group.currentLink?.roomId == l.roomId
    }
}

// Native Phone-app-style call history (mockup IMG_4467): All / Missed segmented filter,
// search, rows with avatar, name (red if missed), direction, time, and an info button.
// Tap a row to call back; (i) opens the contact. Indigo brand kept.
struct CallsView: View {
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    @State private var repo = CallsRepository.shared
    @State private var showStoreCall = false
    @State private var filter = 0            // 0 = All, 1 = Missed
    @State private var profileTarget: CallEntry?
    @State private var showNew = false
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var showDeleteCalls = false
    @State private var searchText = ""
    @State private var pendingCall: PendingCall?   // confirm before dialing (thread-view parity)
    @State private var groupInfoTarget: CallEntry?   // (i) on a multi-person row → Call info
    @State private var groupChatTarget: ChatTarget?  // (i) on a group chat's call → its chat, pushed here
    @State private var linkTarget: SavedCallLink?    // a saved call link row → its details page
    @State private var showCreateLink = false
    @State private var linkService = CallLinkService.shared
    @State private var linkToDelete: SavedCallLink?   // long-press Delete on a link row → confirm
    @State private var linkDeleteFailed = false
    @State private var liveCalls = LiveGroupCalls.shared
    @State private var showLiveCall = false
    /// False until the live-call listeners have had their first answer since the tab appeared.
    @State private var liveSynced = false

    /// Join a live group call from the Calls tab: the same start the chat's Join bar makes.
    private func joinLive(_ live: LiveGroupCalls.Live) {
        if groupDoorHandled(live.id) { return }   // A2/A4: my own call comes back (RETURN)
        let title = ConversationsRepository.shared.conversations.first { $0.id == live.id }?.title ?? "Group"
        InstantCover.run { showLiveCall = true }
        Task { await GroupCallService.shared.start(cid: live.id, title: title, video: live.video, requireLive: true) }
    }

    /// A2/A3 (2026-10-23): this group's call already mine = brought back, no second cover; another
    /// call running or joining = "already in a call". True when the tap was answered here.
    private func groupDoorHandled(_ cid: String) -> Bool {
        switch GroupCallService.shared.door(for: cid) {
        case .open: return false
        case .restore: GroupCallService.shared.restoreCall(); return true
        case .busy: GroupCallService.presentOverTop(GroupCallService.busyNotice); return true
        }
    }

    /// A group history row (A6/A10, 2026-10-23): the same checks as the group page, said before any
    /// call screen. A running call is open to every member and is joined, never started again.
    private func callGroupAgain(_ g: String, title: String, video: Bool) {
        if groupDoorHandled(g) { return }
        let live = LiveGroupCalls.shared.calls.contains { $0.id == g }
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == g }) {
            // A closed group (audit 2026-10-26 item 4) is said as such, not as "only admins".
            if c.groupMod.blocksSending() {
                GroupCallService.presentOverTop(.init(title: "Can't Call", message: c.groupMod.noticeText))
                return
            }
            if !live && !c.canStartCall(AuthService.shared.uid ?? "") {
                GroupCallService.presentOverTop(.init(title: "Can't Call", message: "Only admins can start a call in this group."))
                return
            }
            if c.users.count <= 1 {
                GroupCallService.presentOverTop(.init(title: "Can't Call", message: "You're the only one in this group."))
                return
            }
        }
        InstantCover.run { showLiveCall = true }
        Task { await GroupCallService.shared.start(cid: g, title: title, video: video, requireLive: live) }
    }

    private var shown: [CallEntry] {
        var list = filter == 1 ? repo.calls.filter { $0.missedIncoming } : repo.calls
        // Owner, 2026-10-14: the live call's row comes from the call itself (`liveEntry`), so the
        // server's copy of it is left out, and the row is there from the moment of dialling.
        if let live = liveEntry {
            list.removeAll { $0.id == live.id }
            if filter == 0 { list.insert(live, at: 0) }
        }
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty { list = list.filter { $0.name.lowercased().contains(q) } }
        return list
    }

    /// ⛔ THE LIVE ROW IS LOCAL — owner, 2026-10-14: "Return" showed only after the call was
    /// answered, and late. The row it sits on was the server's `call_<callId>` record, which exists
    /// only once the call document has been created and the ring row written, and which this list
    /// sees only on its next fetch (30 s TTL, no listener). The reference app's call list draws the
    /// call that is up from the call's own state, not from the stored history. This does the same:
    /// built from `CallService` while a 1:1 call is calling, ringing, connecting or active, and gone
    /// the moment it ends (declined, cancelled, failed, hung up), when the stored record takes over.
    private var liveEntry: CallEntry? {
        let svc = CallService.shared
        let s = svc.state
        guard s == .outgoing || s == .active || s == .reconnecting, !svc.otherUid.isEmpty,
              let me = AuthService.shared.uid else { return nil }
        return CallEntry(
            // Before the call document exists there is no id yet; the placeholder never matches a
            // stored row, and the real id replaces it once the create lands.
            id: svc.callId.map { "call_\($0)" } ?? "call_live",
            cid: [me, svc.otherUid].sorted().joined(separator: "_"),
            name: svc.otherName, photoUrl: svc.otherPhotoUrl, otherUid: svc.otherUid,
            callerUid: svc.isCaller ? me : svc.otherUid,
            outcome: s == .outgoing ? "ringing" : "ongoing",
            video: svc.isVideoCall, durationSec: 0,
            date: Date())   // newest; the live row shows no time
    }
    // Consecutive same-kind calls collapse into one "name (3)" row (like the native Phone app):
    // same person, same direction/outcome/type, same day, adjacent in the list.
    struct CallRun: Identifiable {
        var entries: [CallEntry]          // newest first (list order)
        var latest: CallEntry { entries[0] }
        var id: String { latest.id }
        var ids: Set<String> { Set(entries.map(\.id)) }
    }
    private var shownRuns: [CallRun] {
        var runs: [CallRun] = []
        let liveId = liveEntry?.id
        for e in shown {
            if let last = runs.last?.latest,
               last.id != liveId, e.id != liveId,   // the live call is always a row of its own
               last.otherUid == e.otherUid, last.mine == e.mine,
               last.missed == e.missed, last.video == e.video,
               last.adhoc?.roomId == e.adhoc?.roomId,   // never merge two different rooms
               last.groupCid == e.groupCid,             // nor two different groups (audit 2026-10-20)
               Calendar.current.isDate(last.date, inSameDayAs: e.date) {
                runs[runs.count - 1].entries.append(e)
            } else {
                runs.append(CallRun(entries: [e]))
            }
        }
        return runs
    }
    private func deleteRun(_ r: CallRun) {
        Task { await repo.delete(ids: r.ids) }   // a grouped row deletes ALL calls in the run
    }
    /// 2026-09-24 audit: the same test the chat header's call buttons use (ThreadView). While a call
    /// is up, `startCall` refuses silently, so the menu and the confirm's Call button were dead taps.
    private var callsEnabled: Bool {
        let s = CallService.shared.state
        return s == .idle || s == .ended
    }
    /// 2026-09-24 decision D26: a row tapped while a call is live brings that call's screen forward,
    /// the way the floating card and the green bar do, instead of `startCall` refusing silently.
    /// Returns false when there is no live call, and the row dials as before.
    private func bringLiveCallForward() -> Bool {
        let s = CallService.shared.state
        if s == .outgoing || s == .active || s == .reconnecting {
            CallService.shared.minimized = false   // what the floating card's tap does (CallView)
            return true
        }
        let group = GroupCallService.shared
        if group.isActive {
            group.minimized = false   // CallContainer re-presents GroupCallView on this
            return true
        }
        return false
    }

    /// This run holds the 1:1 call that is up right now: its live row is `call_<callId>` (written at
    /// the ring, flipped to ongoing on connect; `ChatService.recordCallRinging`).
    private func isLiveCall(_ run: CallRun) -> Bool {
        guard let live = liveEntry else { return false }
        return run.ids.contains(live.id)
    }

    private func deleteSelectedCalls() {
        // A run's id is its NEWEST entry's id, and runs are regrouped live — a call ending mid-
        // selection (recordCall force-reloads the repo), or a change of filter/search, gives that
        // run a new id. Matching only against the CURRENT runs then silently dropped those rows
        // while the toolbar still said "N Selected", so Delete removed fewer than it promised.
        // Falling back to the id itself covers a run whose grouping moved under us (audit).
        var ids = Set<String>()
        var links: [SavedCallLink] = []
        for id in selection {
            if let link = linkService.links.first(where: { linkTag($0) == id }) { links.append(link) }
            else if let run = shownRuns.first(where: { $0.id == id }) { ids.formUnion(run.ids) }
            else { ids.insert(id) }   // the run regrouped; its newest entry id is still a real record
        }
        if !ids.isEmpty { Task { await repo.delete(ids: ids) } }
        if !links.isEmpty { deleteLinks(links) }
        selecting = false; selection = []
    }

    /// The creator's delete ends the link for everyone; anyone else's only drops it from their list
    /// (CallLinkService.delete). A failure leaves the row in place and says so.
    private func deleteLinks(_ links: [SavedCallLink]) {
        Task { @MainActor in
            var failed = false
            for l in links {
                do { try await linkService.delete(l) } catch { failed = true }
            }
            if failed { linkDeleteFailed = true }
        }
    }

    /// The bulk confirm names what is actually going: calls, links, or both.
    private var deleteSelectionTitle: String {
        let n = selection.count
        let linkCount = selection.filter { $0.hasPrefix("link:") }.count
        if linkCount == 0 { return "Delete \(n) call\(n == 1 ? "" : "s")?" }
        if linkCount == n { return "Delete \(n) call link\(n == 1 ? "" : "s")?" }
        return "Delete \(n) items?"
    }

    /// One history row: a multi-person call draws its own row, a 1:1 call the row it always had.
    @ViewBuilder
    private func historyRow(_ run: CallRun) -> some View {
        let call = run.latest
        if let info = call.adhoc {
            GroupCallHistoryRow(
                call: call,
                info: info,
                count: run.entries.count,
                onInfo: { groupInfoTarget = call },
                onCall: {   // the ROW: a new call with the same people, same kind, no confirm
                    if bringLiveCallForward() { return }
                    info.callAgain(video: info.video)
                }
            )
        } else {
            CallHistoryRow(
                call: call,
                count: run.entries.count,
                live: isLiveCall(run),
                onProfile: {
                    // A group's (i) opens the group's chat; a person's opens their profile.
                    // Owner 2026-10-28: pushed right here on the Calls tab with the system's slide
                    // from the side; it used to switch to the Chats tab first and open it there.
                    if let g = call.groupCid {
                        groupChatTarget = ChatTarget(id: g, name: call.name, photo: call.photoUrl)
                    } else {
                        profileTarget = call
                    }
                },
                onCall: {   // the ROW: call back the same way (video stays video), no confirm
                    if bringLiveCallForward() { return }   // 2026-09-24 decision D26
                    if let g = call.groupCid {
                        // The group again: its call (joined if one is running), never one member.
                        callGroupAgain(g, title: call.name, video: call.video)
                        return
                    }
                    CallService.shared.startCall(to: call.otherUid, name: call.name,
                                                 photo: call.photoUrl, video: call.video)
                }
            )
        }
    }

    // MARK: Call links

    /// Saved links are not calls, so the Missed filter leaves them out; search matches their title.
    private var shownLinks: [SavedCallLink] {
        guard filter == 0 else { return [] }
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        let links = linkService.links
        return q.isEmpty ? links : links.filter { linkTitle($0).lowercased().contains(q) }
    }
    private func linkTitle(_ l: SavedCallLink) -> String { l.name.isEmpty ? "Fariin Call" : l.name }

    /// A link's id in the shared List selection. Prefixed so it can never collide with a call id.
    private func linkTag(_ l: SavedCallLink) -> String { "link:" + l.roomId }

    /// ONE LIST IN TIME ORDER, links and calls together, newest first (owner, 2026-10-07: "when I
    /// call someone that call is not appearing in the call list"). The links used to sit as a block
    /// above the whole history, so a dozen links made that evening pushed every call off the screen.
    /// The reference app lists a call link among the calls at the time it was made; so does this.
    private enum CallsRow: Identifiable {
        case link(SavedCallLink)
        case run(CallRun)
        var id: String {
            switch self {
            case .link(let l): return "link:" + l.roomId   // = linkTag, the List's selection id
            case .run(let r): return r.id
            }
        }
        var date: Date {
            switch self {
            case .link(let l): return l.createdAt
            case .run(let r): return r.latest.date
            }
        }
    }
    private var mergedRows: [CallsRow] {
        let links = CallFeatures.callLinks ? shownLinks.map(CallsRow.link) : []
        return (links + shownRuns.map(CallsRow.run)).sorted { $0.date > $1.date }
    }

    /// A link row as the list holds it: pickable in Select mode, with its long-press menu. Its own
    /// function so the list's body stays small enough for the type checker.
    private func selectableLinkRow(_ link: SavedCallLink) -> some View {
        linkRow(link)
            .allowsHitTesting(!selecting)
            .overlay {
                if selecting {
                    Color.clear.contentShape(Rectangle()).onTapGesture {
                        toggleTick(linkTag(link), in: $selection)
                    }
                }
            }
            .tag(linkTag(link))
            // ⛔ ONE SWIPE TO DELETE (owner 2026-11-08: "a long process to kill the link, make a
            // shortcut"): swipe left -> Delete, the same confirm as the long-press Delete. For a link
            // I created it ends the link for everyone; for one shared with me it only leaves my list.
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { linkToDelete = link } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)
            }
            .contextMenu { linkMenu(link) }
    }

    /// A call row as the list holds it: the history row with its pick overlay, swipe and long-press
    /// menu. Its own function so the list's body stays small enough for the type checker, and so a
    /// link row and a call row can share one `ForEach` (see `mergedRows`).
    private func runRow(_ run: CallRun) -> some View {
        let call = run.latest
        return historyRow(run)
            // In edit mode the row's own buttons stayed live, so tapping the name or
            // avatar pushed a profile and the round button dialled — instead of
            // selecting the row. The chat list got this exact fix; this list didn't.
            //
            // allowsHitTesting, not disabled: disabled ALSO dims, and a greyed-out
            // call list reads as switched off rather than ready to be picked from.
            // Same fix, same reason, as the chat list one row type over.
            .allowsHitTesting(!selecting)
            .overlay {
                if selecting {
                    Color.clear.contentShape(Rectangle()).onTapGesture {
                        toggleTick(run.id, in: $selection)
                    }
                }
            }
            .tag(run.id)
            // ⚠️ THE HAIRLINE IS GONE, AND ITS ARGUMENT IS RECORDED because it was
            // a good one at the time: all three references drew a rule here —
            // Apple's Recents (77pt rows ruled from 76) and the reference app's
            // own source — and it was inset 58 so it began where this row's text
            // does. That was measured, not guessed. It is simply not what he
            // wants any more, and his own chat list has drawn no rules for weeks.
            //
            // ⛔ NO RULES ON THIS LIST EITHER — owner, 2026-09-02: "on the call
            // page remove lines". The chat list lost its separators on his word
            // weeks ago and this one kept the pair it was given, so the two lists in
            // one app disagreed about whether rows are divided. They do not divide
            // rows anywhere now.
            //
            // ⚠️ THE LEADING GUIDE GOES WITH THEM. A 58pt inset on a rule that is
            // never drawn is a number waiting to be wrong the day somebody turns
            // them back on with a different avatar size.
            .listRowSeparator(.hidden)
            .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) { deleteRun(run) } label: {
                    Label("Delete", systemImage: "trash")
                }
                .tint(.red)   // force red — the app's white tint was washing it out
            }
            // Long-press menu — every action is real.
            // (Tick reposition lives in ChatRow; see chat list.)
            // ⚠️ EVERY GLYPH CARRIES ITS OWN INK — `MenuIcon(ink:)`, never a bare
            // `systemImage:`. A `.contextMenu` becomes a UIKit `UIMenu`, which tints
            // its images with the presenting view's `tintColor`, and the app's
            // `.tint(.primary)` is a SwiftUI value that never reaches it: white
            // lettering, system-blue glyphs. See `MenuIcon.ink`.
            .contextMenu {
                if let info = call.adhoc {
                    // A multi-person call has no one chat to open; voice and video start
                    // a new call with the same people.
                    Button { info.callAgain(video: false) } label: {
                        Label { Text("Voice Call") } icon: { MenuIcon(system: "phone", ink: .label) }
                    }
                    .disabled(!callsEnabled || GroupCallService.shared.isActive)
                    Button { info.callAgain(video: true) } label: {
                        Label { Text("Video Call") } icon: { MenuIcon(system: "video", ink: .label) }
                    }
                    .disabled(!callsEnabled || GroupCallService.shared.isActive)
                } else {
                    Button {
                        pendingCall = PendingCall(uid: call.otherUid, name: call.name, photo: call.photoUrl, video: false)
                    } label: { Label { Text("Voice Call") } icon: { MenuIcon(system: "phone", ink: .label) } }
                    .disabled(!callsEnabled)   // 2026-09-24 audit: already on a call
                    Button {
                        pendingCall = PendingCall(uid: call.otherUid, name: call.name, photo: call.photoUrl, video: true)
                    } label: { Label { Text("Video Call") } icon: { MenuIcon(system: "video", ink: .label) } }
                    .disabled(!callsEnabled)
                    Button {
                        AppRouter.shared.pendingChatName = call.name
                        AppRouter.shared.pendingChatPhoto = call.photoUrl
                        AppRouter.shared.pendingChatId = call.cid
                    } label: {
                        Label { Text("Chats") } icon: { MenuIcon("ic_menu_chat", ink: .label) }
                    }
                }
                Button {
                    withAnimation(.smooth(duration: 0.35)) { selecting = true; selection = [run.id] }
                } label: { Label { Text("Select") } icon: { MenuIcon(system: "checkmark.circle", ink: .label) } }
                Divider()
                // Red, to match its own title — the one item whose ink is not the label's.
                Button(role: .destructive) { deleteRun(run) } label: {
                    Label { Text("Delete") } icon: { MenuIcon(system: "trash", ink: .systemRed) }
                }
            }
    }

    /// Long-press menu on a link row: the same four items, in the same order, as a call row.
    @ViewBuilder
    private func linkMenu(_ link: SavedCallLink) -> some View {
        let busy = !callsEnabled || GroupCallService.shared.isActive
        Button {
            Task { await GroupCallService.shared.joinLink(key: link.key, video: true) }
        } label: { Label { Text("Video Call") } icon: { MenuIcon(system: "video", ink: .label) } }
        .disabled(busy)
        Button {
            Task { await GroupCallService.shared.joinLink(key: link.key, video: false) }
        } label: { Label { Text("Voice Call") } icon: { MenuIcon(system: "phone", ink: .label) } }
        .disabled(busy)
        Button {
            withAnimation(.smooth(duration: 0.35)) { selecting = true; selection = [linkTag(link)] }
        } label: { Label { Text("Select") } icon: { MenuIcon(system: "checkmark.circle", ink: .label) } }
        Divider()
        Button(role: .destructive) { linkToDelete = link } label: {
            Label { Text("Delete") } icon: { MenuIcon(system: "trash", ink: .systemRed) }
        }
    }

    private var createLinkRow: some View {
        Button { showCreateLink = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "link")
                    .font(.system(size: 20, weight: .medium))
                    .frame(width: 46, height: 46)
                Text("Create a Call Link").font(.headline)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
    }

    private func linkRow(_ link: SavedCallLink) -> some View {
        // ⛔ THE SAME ROW AS A CALL — owner, 2026-10-06, with a screenshot ringing the right edge:
        // link rows carried a round video button and no time, call rows the time and an (i). Now a
        // link row works like a call row: tap the row to call (join the link, on video, the way its
        // card joins), the (i) opens its details page, and the time it was made sits where a call's
        // time sits, on the same day/weekday/date rule.
        HStack(spacing: 12) {
            Button {
                if bringLiveCallForward() { return }
                GroupCallService.shared.openLobby(key: link.key)   // pre-join screen (owner, 2026-10-06)
            } label: {
                HStack(spacing: 12) {
                    CallLinkAvatar(key: link.key, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(linkTitle(link))
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.primary)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Image(systemName: "link").font(.system(size: 11, weight: .semibold))
                            Text("Call Link").font(.system(size: 14)).lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(Self.linkTime(link.createdAt)).font(.system(size: 14)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button { linkTarget = link } label: {
                Image(systemName: "info.circle")
                    .font(.system(size: 21))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Link details")
        }
        .padding(.vertical, 2)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
    }

    /// The call rows' time rule (CallHistoryRow.timeLabel), for a link's creation date.
    private static func linkTime(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day, days < 7 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }

    var body: some View {
        NavigationStack {
            Group {
                if !repo.hasLoaded && ConversationsRepository.shared.expectsChats && liveEntry == nil {
                    // Shimmer only for an account with history on this device — a fresh sign-up goes
                    // straight to the empty state instead of fake rows (same rule as the chat list).
                    CallListSkeleton()
                        .transition(.opacity)
                } else {
                    List(selection: $selection) {   // stable binding (Set selects only in edit mode) -> smooth edit transition
                        // Call links sit on top of the history, the create row first. The create row
                        // steps aside while rows are being picked; the links stay, and can be picked
                        // and deleted with the calls (owner, 2026-10-05).
                        // owner 2026-10-23: Create a Call Link ALWAYS first, then live calls in my
                        // groups (they were above it since 2026-10-20).
                        if !selecting && CallFeatures.callLinks { createLinkRow }
                        if !selecting && CallFeatures.groupCalls {
                            ForEach(liveCalls.calls) { live in
                                LiveGroupCallRow(live: live,
                                                 conv: ConversationsRepository.shared.conversations.first { $0.id == live.id },
                                                 onJoin: { joinLive(live) })
                                    // The history rows' insets, so the photo lines up under theirs.
                                    .listRowInsets(EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16))
                            }
                        }
                        // Links and calls in ONE time-ordered list; see `mergedRows` for why.
                        ForEach(mergedRows) { row in
                            switch row {
                            case .link(let link): selectableLinkRow(link)
                            case .run(let run): runRow(run)
                            }
                        }
                        // The empty states live INSIDE the list, under whatever links there are, so
                        // the create row above them is always there, even before the first call.
                        if repo.hasLoaded && repo.loadFailed && repo.calls.isEmpty && liveEntry == nil {
                            // A failed or stalled load is not an empty history: say so, with a retry.
                            ContentUnavailableView {
                                Label("Couldn't Load Calls", systemImage: "wifi.exclamationmark")
                            } description: {
                                Text("Check your connection and try again.")
                            } actions: {
                                Button("Try Again") { Task { await repo.load(force: true) } }
                            }
                            .callsPlaceholderRow()
                        } else if (!repo.hasLoaded || repo.calls.isEmpty) && liveEntry == nil {
                            EmptyStateView(title: "No Calls Yet", icon: "phone",
                                           text: "Your call history will appear here.")
                                .callsPlaceholderRow()
                        } else if mergedRows.isEmpty && !searchText.trimmingCharacters(in: .whitespaces).isEmpty {
                            // 2026-09-24 audit: a search with no match drew a blank list. Same view the
                            // other searches in the app use. `mergedRows`, not the calls alone: a search
                            // that matches only a link has its result on screen (check, 2026-10-07).
                            ContentUnavailableView.search(text: searchText)
                                .callsPlaceholderRow()
                        } else if mergedRows.isEmpty {
                            // 2026-09-24 audit: Missed with no missed calls drew a blank list too.
                            EmptyStateView(title: "No Missed Calls", icon: "phone",
                                           text: "Missed calls will appear here.")
                                .callsPlaceholderRow()
                        }
                    }
                    .listStyle(.plain)
                    // ANIMATE THE HISTORY CHANGING, NOT THE QUESTION CHANGING (owner 2026-08-13: tap
                    // Missed and "the whole page sorts in front of me"). Keyed on `shownRuns` this
                    // fired on the FILTER and the SEARCH too, so switching All → Missed sprang every
                    // surviving row into a new position while the rest faded — a re-sort performed
                    // for somebody who only asked a different question. Keyed on the call count it
                    // still animates the things that are genuinely movement in the list (a call
                    // arrives, a run is deleted), and a filter or a search term, which change no
                    // history at all, simply show their answer.
                    .animation(.spring(response: 0.38, dampingFraction: 0.86), value: repo.calls.count)
                    // Same spring for the other two kinds of row in this list: a call link made or
                    // deleted, and a live group call starting or ending. Neither changes the call
                    // count, so they were cut in and out and the rows under them jumped. Keyed on the
                    // ids (not the search-filtered rows), so a filter or search still just shows its
                    // answer, as above.
                    .animation(.spring(response: 0.38, dampingFraction: 0.86), value: linkService.links.map(\.roomId))
                    // Only once the tab's first answer is in: `stopAll` empties the list when the
                    // tab goes away, so the live rows that come back on the next visit just show.
                    .animation(liveSynced ? .spring(response: 0.38, dampingFraction: 0.86) : nil,
                               value: liveCalls.calls.map(\.id))
                    .environment(\.defaultMinListRowHeight, 56)   // tight, compact rows
                    // Owner, 2026-10-06, screenshot: a call link row stayed grey after tapping it to join.
                    // Tapping a tagged row sets the List's selection, the call screen covers the list, and
                    // nothing clears it on the way back: the row stays SELECTED. The chat list's two handlers,
                    // same reason; outside Select there is no selected call.
                    .onChange(of: selection) { _, sel in
                        if !selecting, !sel.isEmpty { selection.removeAll() }
                    }
                    .onChange(of: selecting) { _, on in
                        if !on, !selection.isEmpty { selection.removeAll() }
                    }
                    .environment(\.editMode, .constant(selecting ? .active : .inactive))
                    // THE SELECTION TICK. Edit mode draws its circle in the TINT, and this app tints
                    // itself `.primary` — so the filled tick was a white disc with a white check
                    // inside it, on a dark phone. Selected and unselected looked identical; the only
                    // way to know was the "4 Selected" title (owner 2026-08-16, calls page).
                    // Apple's own systemBlue, the same value and for the same reason as the unread
                    // count on the scroll-to-bottom button in ThreadView. Every swipe action in this
                    // list already names its own colour, so nothing else here moves.
                    .tint(Theme.defaultBubble(dark))
                    .transition(.opacity)
                }
            }
            // The shimmer hands over to the real list with a short crossfade when history arrives,
            // not a hard cut. Keyed on `hasLoaded` only, so nothing else on this tab is touched.
            .animation(.easeOut(duration: 0.2), value: repo.hasLoaded)
            .voiceNoteBarSlot()   // under the search field (owner, 2026-09-29)
            .navigationTitle("Calls")
            // Live group calls (2026-10-20): follow my groups while the tab is up.
            .onAppear { liveCalls.sync(groups: ConversationsRepository.shared.conversations) }
            .onDisappear { liveCalls.stopAll(); liveSynced = false }   // only while the Calls tab is up (audit)
            // The listeners' first snapshots (cache, usually well inside this) land unanimated.
            .task {
                liveSynced = false
                try? await Task.sleep(for: .milliseconds(600))
                if !Task.isCancelled { liveSynced = true }
            }
            // S8 (perf audit 2026-11-11): keyed on the repository's `groupIds`, which changes only
            // when my groups do. Keying on `conversations` itself redrew this tab, rows and all,
            // on every typing flag and read receipt in any chat, on whatever tab was showing.
            .onChange(of: ConversationsRepository.shared.groupIds) { _, _ in
                liveCalls.sync(groups: ConversationsRepository.shared.conversations)
            }
            .searchable(text: $searchText, prompt: "Search calls")
            .searchFieldOwnsFill()   // the grey survives the back swipe — see `SearchFieldFill`
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { withAnimation(.smooth(duration: 0.35)) { selecting = false; selection = [] } } label: { Image(systemName: "xmark") }.tint(.primary)
                    }
                    // No Select All: the owner had it removed 2026-10-04 (it was added 2026-08-16).
                    // Tap rows to select.
                    ToolbarItem(placement: .principal) {
                        Text(selection.isEmpty ? "Select Calls" : "\(selection.count) Selected").font(.headline)
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(role: .destructive) { showDeleteCalls = true } label: {
                            Image(systemName: "trash")
                        }
                        .disabled(selection.isEmpty).tint(.red)
                    }
                } else {
                    if !repo.calls.isEmpty || !linkService.links.isEmpty {
                        ToolbarItem(placement: .topBarLeading) {
                            Button("Edit") { withAnimation(.smooth(duration: 0.35)) { selecting = true } }.tint(.primary)
                        }
                    }
                    // Owner 2026-11-20: the connection line is on the Chats header only, so the
                    // All/Missed pill always keeps this slot.
                    ToolbarItem(placement: .principal) {
                        Picker("", selection: $filter) {
                            Text("All").tag(0)
                            Text("Missed").tag(1)
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 150)   // compact All/Missed pill, not full-width
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        // The owner's own new-call glyph (2026-10-04), a template SVG like his others.
                        // Filled in the action colour like Chats' compose pen (owner 2026-11-01:
                        // missed when the one colour went in).
                        Button { showNew = true } label: {
                            Image("ic_new_call").renderingMode(.template).resizable().scaledToFit()
                                .frame(width: 22, height: 22).foregroundStyle(Color.onFariinAction)
                        }
                        .buttonStyle(.glassProminent).tint(Color.fariinAction)
                        .accessibilityLabel("New Call")
                    }
                }
            }
            // Owner 2026-11-20: no connection line on Calls (Chats header only).
            .task { await repo.load() }
            // Load the list, then make the next "Create a Call Link" ahead of the tap (owner, 2026-10-06).
            // 2026-11-17 (owner: a tap right after opening Calls still spun): the link is made ahead
            // AT ONCE, beside the list load, not after it.
            .task { linkService.prepare(); await linkService.load() }
            .refreshable { await repo.load(force: true); await linkService.load() }
            // ⛔ AFTER `.refreshable`, NOT BEFORE IT (owner 2026-10-28: pulling the call's people
            // sheet down to close it showed a refresh spinner). A cover attached inside the refresh
            // hands that pull-to-refresh to everything it presents, down to the sheet's list.
            .fullScreenCover(isPresented: $showLiveCall) { GroupCallView() }
            // App Store screenshot of a group call (debug only, see DemoMode.storeShotsCall).
            .fullScreenCover(isPresented: $showStoreCall) { DemoGroupCallView() }
            .task { if DemoMode.storeShotsCall { try? await Task.sleep(nanoseconds: 1_500_000_000); showStoreCall = true } }
            .confirmationDialog(deleteSelectionTitle,
                                isPresented: $showDeleteCalls, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { deleteSelectedCalls() }
                Button("Cancel", role: .cancel) {}
            }
            .modifier(CallLinkDeleteAlerts(link: $linkToDelete, failed: $linkDeleteFailed,
                                           onDelete: { deleteLinks([$0]) }))
            // Tapping a row pushes the contact's profile (back chevron, native). Calling
            // back happens only via the round phone button on the row.
            .navigationDestination(item: $profileTarget) { c in
                ContactInfoView(cid: c.cid, name: c.name, photoUrl: c.photoUrl, source: .calls)
            }
            // ⛔ THE CHATS FIX OF 2026-09-29, HERE TOO (owner, 2026-10-11: the search field's grey
            // goes blank for the whole Back swipe). A root that declares no scheme gets one only
            // when the pop ENDS, and the bar redraws the field then. Declared, nothing flips.
            .toolbarColorScheme(scheme, for: .navigationBar)
            .navigationDestination(item: $groupInfoTarget) { c in GroupCallInfoView(entry: c) }
            .navigationDestination(item: $groupChatTarget) { t in
                // Audit round 2, A35 (2026-11-26): its in-chat opens push on this Calls stack.
                ThreadView(cid: t.id, title: t.name, photoUrl: t.photo).id(t.id)
                    .environment(\.chatPushesInOwnStack, true)
            }
            .navigationDestination(item: $linkTarget) { l in CallLinkDetailsView(link: l) }
            .createCallLinkFlow(isPresented: $showCreateLink)
            // New Call's group buttons and its call-link row close the sheet first: a cover asked
            // for while a sheet is still going down is dropped by UIKit.
            .sheet(isPresented: $showNew) {
                NewCallView(onCallGroup: { g, title, video in
                    showNew = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { callGroupAgain(g, title: title, video: video) }
                }, onCreateLink: {
                    showNew = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showCreateLink = true }
                })
            }
            // Same native confirm the thread view uses — never dial on a stray tap.
            .alert(pendingCall?.video == true ? "Video call" : "Voice call",
                   isPresented: Binding(get: { pendingCall != nil }, set: { if !$0 { pendingCall = nil } }),
                   presenting: pendingCall) { c in
                Button("Cancel", role: .cancel) { }
                Button("Call") {
                    CallService.shared.startCall(to: c.uid, name: c.name, photo: c.photo, video: c.video)
                }
                .disabled(!callsEnabled)   // 2026-09-24 audit: already on a call
            } message: { c in
                Text("\(c.video ? "Video call" : "Call") \(c.name)?")
            }
        }
    }
}

private extension View {
    /// An empty state drawn as a row of the calls list (so the call-link rows stay above it).
    func callsPlaceholderRow() -> some View {
        self.frame(maxWidth: .infinity)
            .padding(.top, 48)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }

    /// The chat list's folder tabs over the list. iOS 26: the page's top bar (`safeAreaBar`) is a
    /// CLEAR band the tabs' height, so the system's soft top edge reaches down under the tabs as well
    /// as the navigation bar (owner 2026-11-20: rows stayed crisp under the tabs, with a hard edge
    /// above them). The tabs themselves float over the band as an overlay. Older iOS: the plain
    /// inset, as before.
    ///
    /// ⛔ 2026-11-21, build 1251: the system edge never showed on the phone with the tabs on, so the
    /// table turns it off and draws its own band behind the title row and the tabs
    /// (`ChatListTableController.headerBand`). This clear bar draws nothing; it stays only so the
    /// page's layout is what it was. The table makes the tabs' room itself (`setFolderBarInset`),
    /// so rows still start below the tabs at rest.
    ///
    /// ⛔ THE TABS ARE NOT INSIDE THE BAR (owner 2026-11-21, device screenshots, reported three
    /// times: with the folder tabs on, rows ran fully sharp under the title row AND the tabs, no soft
    /// edge anywhere; without folders it was fine). It broke when the tabs became the All Media bar
    /// (1a45a2f9c): a UIKit strip with its own scroll view, drawn wholly inside UIKit glass. Inside
    /// the page's top bar, that took the whole soft edge away, the navigation bar's part with it.
    /// Before, the bar held SwiftUI tabs and the edge was right. Re-tying the table to the bar and
    /// registering the glass as an edge element (a94afbc1f) did not bring it back on the phone; the
    /// tag sheet found the same and fixed it the same way, a clear `safeAreaBar` the header's
    /// height with the header floating over it (`TagResultsList`). Keep the strip out of the bar.
    @ViewBuilder
    func folderTabsEdgeBar<C: View>(bandHeight: CGFloat, @ViewBuilder _ bar: () -> C) -> some View {
        let content = bar()
        if #available(iOS 26.0, *) {
            self.safeAreaBar(edge: .top) {
                // Nothing at all without the tabs, as the empty layer was before: the no-folders
                // list keeps exactly the bar it always had.
                if bandHeight > 0 {
                    Color.clear
                        .frame(height: bandHeight)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            // Over the band, at the top of the page's safe area (under the navigation bar), where
            // the bar used to draw them. The overlay is laid out against this view, not the band's
            // inset content, so it starts at the same place. Its own height, as the bar measured
            // it (an overlay is offered the whole page; the bar offered no height).
            .overlay(alignment: .top) { content.fixedSize(horizontal: false, vertical: true) }
        } else {
            self.safeAreaInset(edge: .top, spacing: 0) { content }
        }
    }
}

/// A multi-person call in the history: the people's names, two overlapping avatars, the same
/// direction line as a 1:1 row. The row starts a new call with the same people; (i) opens Call info.
private struct GroupCallHistoryRow: View {
    let call: CallEntry
    let info: AdhocCallInfo
    var count: Int = 1
    var onInfo: () -> Void
    var onCall: () -> Void

    private var me: String { AuthService.shared.uid ?? "" }
    private var directionIcon: String {
        call.video ? (call.mine ? "arrow.up.right.video.fill" : "arrow.down.left.video.fill")
                   : (call.mine ? "arrow.up.right" : "arrow.down.left")
    }
    private var directionText: String { call.mine ? "Outgoing" : (call.missed ? "Missed" : "Incoming") }
    private var durationText: String? {
        guard count == 1, !call.missed, call.durationSec > 0 else { return nil }
        let secs = call.durationSec
        if secs < 60 { return "\(secs) sec" }
        let mins = secs / 60
        if mins < 60 { return "\(mins) min" }
        let hours = mins / 60, rest = mins % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onCall) {
                HStack(spacing: 12) {
                    GroupCallAvatars(info: info, me: me, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(count > 1 ? "\(call.name) (\(count))" : call.name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(call.missedIncoming ? Color.red : Color.primary)
                            .lineLimit(1)
                        HStack(spacing: 4) {
                            Image(systemName: directionIcon).font(.system(size: 11, weight: .semibold))
                            Text(durationText.map { "\(directionText) (\($0))" } ?? directionText)
                                .font(.system(size: 14))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    Text(timeLabel(call.date)).font(.system(size: 14)).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onInfo) {
                Image(systemName: "info.circle")
                    .font(.system(size: 21))
                    .foregroundStyle(Color.primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
    }

    // Same day/weekday/date rule as CallHistoryRow.
    private func timeLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        // Owner audit 2026-10-06 #39: calendar-day difference (see CallHistoryRow.timeLabel).
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day, days < 7 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct CallHistoryRow: View {
    let call: CallEntry
    var count: Int = 1        // consecutive same-kind calls collapsed into this row → "name (3)"
    /// The call on this row is up right now: Return instead of the time and the (i).
    var live: Bool = false
    var onProfile: () -> Void
    var onCall: () -> Void

    // Video calls get the camera-direction glyphs (Phone-app style); voice keeps the arrows.
    private var directionIcon: String {
        call.video ? (call.mine ? "arrow.up.right.video.fill" : "arrow.down.left.video.fill")
                   : (call.mine ? "arrow.up.right" : "arrow.down.left")
    }
    // Red "Missed" ONLY for calls THEY placed that I didn't answer; my own unanswered
    // outgoing call reads "Outgoing" like every big app (was wrongly red before).
    private var directionText: String { call.mine ? "Outgoing" : (call.missed ? "Missed" : "Incoming") }

    /// HOW LONG IT LASTED, which the entry has carried in `durationSec` since the call log was
    /// built and nothing has ever drawn. A call history that says only who and when is missing the
    /// third thing anybody looks one up for: whether the call actually happened. "Outgoing" alone
    /// cannot tell a four-minute conversation from one that rang out — both rows look identical.
    ///
    /// ONLY ON A SINGLE CALL. A collapsed "name (3)" row covers three calls with three different
    /// lengths; printing one of them beside the count would be a number that belongs to a call the
    /// reader cannot see, and adding them up would read as one long call rather than three.
    /// A missed call has no duration to report, and a zero-second answered one has nothing worth
    /// reporting.
    private var durationText: String? {
        guard count == 1, !call.missed, call.durationSec > 0 else { return nil }
        let secs = call.durationSec
        if secs < 60 { return "\(secs) sec" }
        let mins = secs / 60
        if mins < 60 { return "\(mins) min" }
        let hours = mins / 60, rest = mins % 60
        return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
    }

    var body: some View {
        HStack(spacing: 12) {
            // ⛔ THE ROW DIALS. THE (i) OPENS THE PROFILE. Owner, 2026-08-29, with the reference
            // app's calls list beside ours: "that is how people assume it to work, not like now we
            // do". Ours had the two the other way round — the row opened a profile and a round
            // button dialled after a confirm — which reads backwards to anyone who has used any
            // other phone or messaging app: a call log is a list of calls, and tapping one places it.
            //
            // The confirm went with it. A call log entry is already a deliberate act of picking one
            // person out of a history, and every app people came from dials on that tap.
            Button(action: onCall) {
                HStack(spacing: 12) {
                    AvatarView(name: call.name, photoUrl: call.photoUrl, size: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Text(count > 1 ? "\(call.name) (\(count))" : call.name)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(call.missedIncoming ? Color.red : Color.primary)
                                .lineLimit(1)
                            VerifiedMark(uid: call.otherUid, size: 13)
                        }
                        HStack(spacing: 4) {
                            Image(systemName: directionIcon).font(.system(size: 11, weight: .semibold))
                            // One Text, not two: "Outgoing" and "(4 min)" are one sentence about one
                            // call, and as separate views the line could break between them and put
                            // a bare bracketed number on a row of its own.
                            Text(durationText.map { "\(directionText) (\($0))" } ?? directionText)
                                .font(.system(size: 14))
                                .lineLimit(1)
                        }
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                    if !live {
                        Text(timeLabel(call.date)).font(.system(size: 14)).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            // ⛔ RETURN — owner 2026-10-13, with the reference app's row. While this call is up its row
            // shows no time and one green pill: prominent glass tinted green, the filled phone (or
            // camera) glyph 4pt from a bold subheadline "Return". The row's tap already brings the
            // call forward (`bringLiveCallForward`), so the pill runs the same action.
            if live {
                Button(action: onCall) {
                    HStack(spacing: 4) {
                        Image(systemName: call.video ? "video.fill" : "phone.fill")
                        Text("Return")
                    }
                    .font(.subheadline.bold())
                }
                .buttonStyle(.glassProminent)
                .tint(.green)
            }

            // The (i) → the contact profile. Plain glyph, no disc behind it: the reference's is an
            // outline on the page's own background, and the disc we used to draw was there to make a
            // call button look like an action. This is not the action any more.
            if !live {
                Button(action: onProfile) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 21))
                        // ⛔ THE APP'S OWN INK, NOT THE TINT — owner, 2026-09-02: "the blue icon, make
                        // it our colour". `.tint` here resolved to the system blue rather than the
                        // app's `.primary`, so this was the one blue mark on a black-and-white page —
                        // the same rule he set for Glow: the app is black and white.
                        .foregroundStyle(Color.primary)
                        .frame(width: 44, height: 44)        // 44pt hit target (HIG min) without enlarging the visual
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 2)
    }

    private func timeLabel(_ d: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        // Owner audit 2026-10-06 #39: calendar-day difference, not elapsed 24h blocks, so last week's
        // same weekday (6 days + a few hours ago) shows a date, not today's weekday name.
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: Date())).day, days < 7 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }
}

struct ChatsView: View {
    var onSignOut: () -> Void
    init(onSignOut: @escaping () -> Void = {}) { self.onSignOut = onSignOut }
    private var repo = ConversationsRepository.shared
    private var profile = ProfileStore.shared
    private var router = AppRouter.shared
    private var storiesRepo = StoriesRepository.shared   // @Observable: drives the chat-list story rings
    private var officialChannel = OfficialChannelStore.shared   // @Observable: the one synthetic row in the list
    private var call = CallService.shared                // @Observable: the live 1:1 call, for the row below
    /// @Observable, like its neighbours here: reading `state` in the toolbar is what subscribes this
    /// screen to it, so the title follows the connection with no notification plumbing.
    private var connection = ConnectionStatus.shared
    /// S2 (perf audit 2026-11-11): the filtered and sorted list, made once per change of what it is
    /// made from, not three or four times per body pass. See `visible`.
    @State private var visibleMemo = ChatListVisibleMemo()
    @Environment(\.colorScheme) private var scheme
    @State private var showNew = false
    /// Find Channels from the empty Channels filter (owner 2026-10-31: an empty page gives one next step).
    @State private var showFindChannelsFromEmpty = false
    @State private var chatFilter = 0   // 0 = all, 1 = unread
    /// FARIIN PLUS CHAT FOLDERS (owner 2026-11-19, Services/ChatFolders.swift). @Observable. While
    /// `active` (more than All Chats saved, tabs not hidden; free for everyone since owner 2026-11-28)
    /// the folder chips over the list sit beside the menu's filters (`menuFilterSection`), never both
    /// narrowing at once. When Plus ends the folders are kept on the tabs, read-only.
    private var chatFolders = ChatFoldersStore.shared
    @State private var folderCountMemo = ChatFolderCountMemo()
    /// The folder tabs' room at the top of the table. Kept while searching on purpose: the tabs hide
    /// then, but the table is hidden under the search page too, so the inset never moves under it.
    /// Kept in Select mode too: the tabs dim there instead of leaving, so nothing jumps.
    private var folderBarInset: CGFloat {
        guard chatFolders.active else { return 0 }
        return folderBarMeasured > 0 ? folderBarMeasured : ChatFolderBar.slotHeight
    }
    /// The clear top bar under the folder tabs (`folderTabsEdgeBar`): the tabs' height while they
    /// show, nothing while they are hidden (no folders, or searching), as the bar held before.
    private var folderBandHeight: CGFloat {
        guard chatFolders.active, !searchPresented else { return 0 }
        return folderBarInset
    }
    /// The tab row's real height, measured (Dynamic Type moves it). Only the bar's own content
    /// sets it; the table's inset never feeds back into the bar's size.
    @State private var folderBarMeasured: CGFloat = 0
    /// The chat list card for now (`ChatCards.pick`): only on the All list with no search. Drawn
    /// by the table, or inside the folder tabs' panel while the tabs show.
    private var listTopCard: ChatCard? {
        ChatCards.pick(uid: me, hidden: chatFilter != 0 || folderFilterOn || !searchTrimmed.isEmpty || searchPresented)
    }
    /// The chosen folder other than All Chats, or nil (no folders, All Chats, or Plus not on).
    private var folderFilter: ChatFolder? { chatFolders.current }
    private var folderFilterOn: Bool { folderFilter != nil }
    private var chatFilterName: String? {
        switch chatFilter {
        case 1: return "Unread"
        case 2: return "Groups"
        case 3: return "Channels"
        default: return nil
        }
    }
    /// The page's own search box (2026-08-30): Apple's field in the top bar, exactly as Stories and
    /// Calls have it — owner, 2026-09-26, "make it exactly like the Stories search". For one day
    /// (2026-09-25) it was the list's own placeholder, the reference app's design; he asked for the
    /// native one back because a field inside the list cannot fold away on scroll.
    @State private var chatSearch = ""
    /// Whether the search page is up, so a door from outside can close it first (audit N2).
    @State private var searchPresented = false
    /// The folder tabs leave and come back with the search by fading only, with Reduce Motion on.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The Join sheet for an invite link, shown once nothing else covers the list (audit N2: a
    /// sheet asked for over another one was dropped, and the same link could never bring it back).
    @State private var inviteItem: InviteCodeItem?
    /// The channel admin invite sheet on screen (bug hunt K-69).
    @State private var adminInviteItem: ShareText?
    /// ⛔ THE CHAT LIST'S SEARCH REACHES PAST THE CHAT LIST — owner, 2026-09-02: "the search inside
    /// the chat list must work like global; when the user wants to search: chats, users, new users".
    ///
    /// People who are NOT in your chats, found by username. `searchUsers` is an exact-handle lookup
    /// and deliberately not a prefix query — the note on it says so: a prefix search over profiles
    /// would need `list` permission on every profile document in the app, which is the same decision
    /// as making everyone's account enumerable. So this finds somebody when you type their username,
    /// and finds nobody when you type three letters of it.
    @State private var userHits: [UserProfile] = []
    /// Public groups and channels from the same server answer (2026-12-01: one call, not two).
    @State private var groupHits: [PublicGroupHit] = []
    /// People the server found that I already chat with (its `my` list): Chats and Contacts.
    @State private var myHits: [UserProfile] = []
    /// The server's ranking of `userHits` and `groupHits` together ("u:uid" / "g:cid").
    @State private var globalOrder: [String] = []
    /// True only while a server call for the CURRENT query is out. Cleared on every way out of
    /// `lookUpPeople`, a cancelled one included (owner 2026-12-01: "akrea" left the page on a
    /// skeleton for good).
    @State private var remoteLoading = false
    /// The lowercased query the people and groups on screen answer. Differs from the field for the
    /// moment between a keystroke and the lookup starting, which also counts as waiting.
    @State private var remoteAnswered = ""
    /// Answers per query while the search page is up, empty ones included, so retyping, a
    /// trailing space or deleting back to a query is instant. A failed call is never kept.
    @State private var globalCache: [String: ChatService.GlobalAnswer] = [:]
    /// Bumped each time the search closes. A server call cannot be cancelled, so an answer that
    /// lands after the close would refill `globalCache` for the next search; it is kept only when
    /// this is still the number it started under.
    @State private var searchSession = 0
    /// The lowercased query whose server call failed (offline, timeout, rate limit) and has no
    /// answer yet. The page then says the search could not reach Fariin, with Retry, instead of a
    /// confident "No Results"; `lookUpPeople` keeps trying (see `waitToRetry`).
    @State private var remoteFailed = ""
    /// Bumped by the page's Retry: a failed lookup waiting in `waitToRetry` asks again at once.
    @State private var searchRetry = 0
    @State private var path = NavigationPath()
    /// ⛔ TWO PANES ON A WIDE WINDOW (owner 2026-11-16, iPad and the unfolded iPhone Duo): the list on
    /// the left, the open chat on the right, no back button. Size class, not device or orientation,
    /// as Apple asks. An iPhone is always compact, so on it `wide` is false and every door below
    /// does exactly what it did before. See `openChat`, `chatsColumns`, `wideChanged`.
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// The chat in the right-hand pane. Only ever set while `wide`.
    @State private var selectedChat: ChatTarget?
    /// Which columns of the wide layout show. Both, to start with: an upright iPad would otherwise
    /// open on the chat alone with the list tucked away. Read only while `wide`.
    @State private var splitColumns: NavigationSplitViewVisibility = .all
    /// The chat `openChat` last pushed on `path` and the depth it landed at, so unfolding can move
    /// it into the right-hand pane (a NavigationPath cannot be read back). Bookkeeping only: nothing
    /// on screen reads it.
    @State private var lastPushedChat: PushedChat?
    private struct PushedChat {
        let target: ChatTarget
        let depth: Int
    }
    /// Size class first, so an iPhone never even reads the switch.
    private var wide: Bool { heldWide ?? liveWide }
    private var liveWide: Bool { hSizeClass == .regular && Flags.splitViewEnabled }
    /// ⛔ THE LAYOUT HOLDS STILL UNDER A SIDEWAYS SCREEN (owner 2026-11-28, screen recording: Full
    /// Screen turned the video, then the video closed back into the chat). On a Plus / Pro Max
    /// iPhone, turning sideways makes the window wide, the chats go to two columns, the chat view is
    /// rebuilt in its new column, and the video cover that view presented goes with it. While a
    /// screen owns landscape (`OrientationLock.allowLandscape`, the video viewer or a call) the
    /// columns stay as they were when it opened; they follow the window again once it lets go.
    @State private var heldWide: Bool?
    /// Where Explore sits in `path` (the count before it was pushed), nil when it is not on the stack.
    /// A Leave from a chat Explore opened returns to Explore (owner 2026-11-11, `ExploreStack`).
    @State private var exploreAt: Int?
    // NO "CURRENTLY OPEN CHAT" HIGHLIGHT. There was one here, and it is gone on the owner's word
    // (2026-08-03): "highlight only while the user's finger is touching it… never during the back
    // swipe". The whole highlight is Apple's pressed state now and nothing of ours — see the note at
    // the row's Button.
    @State private var pendingDelete: Conversation?
    // Multi-select edit mode.
    @State private var selecting = false
    @State private var selection = Set<String>()
    // A page in the chat list's own stack. NavigationPath is type-erased, so one case is all the
    // archive needs to become a destination.
    enum ArchiveRoute: Hashable { case archive }
    /// Message Requests, a page of the same stack — his 2026-09-09 ask. Its OWN type rather than a
    /// second case on `ArchiveRoute`: the path is type-erased, so a route type that names one page
    /// costs nothing and reads at the destination as the thing it actually is.
    enum RequestsRoute: Hashable { case requests }
    /// My Chat PIN, a page of the same stack, for the same reason `RequestsRoute` is its own type.
    enum ChatPinRoute: Hashable { case mine }
    /// Chat Color from the Get Started card (owner 2026-10-18), pushed like the pages above.
    enum GetStartedRoute: Hashable { case chatColor }
    /// The two Get Started cards that open a sheet.
    enum GetStartedSheet: String, Identifiable { case newGroup, editProfile; var id: String { rawValue } }
    @State private var getStartedSheet: GetStartedSheet?
    /// The compose button's centre in window points, so the first-chat tip points at it.
    @State private var composeMidX: CGFloat?
    private var getStarted = GetStartedStore.shared
    /// The "Card hidden · Undo" capsule after the Get Started card's X, and its 5 s timer.
    @State private var getStartedUndo = false
    @State private var getStartedUndoTask: Task<Void, Never>?
    /// Somebody's unanswered requests to me, by the Message Requests page's own definition (not
    /// cleared, not blocked, stance `.incoming`), so the number on the menu entry and the rows on
    /// the page cannot disagree.
    private var pendingRequestCount: Int {
        repo.conversations.filter {
            !$0.isCleared(me) && !$0.isBlockedByMe(me) && MessageRequests.stance($0, myUid: me) == .incoming
        }.count
    }
    /// The doors at the top of the list (owner 2026-11-24), only the ones holding something. Not
    /// under a folder, a filter or a search: those narrow the list to chats.
    /// Archived Chats row swiped away on this phone (owner 2026-11-29). Per device, not synced, and
    /// per ACCOUNT: the key carries the uid, so another account on this phone keeps its row, and a
    /// sign-out clears it (`SessionWipe.wipeAccountPrefs`, prefix `archiveDoorHiddenPrefix`).
    static let archiveDoorHiddenPrefix = "chatList.archiveDoorHidden."
    @State private var archiveDoorTick = 0
    private var archiveDoorHidden: Bool {
        get {
            _ = archiveDoorTick
            return !me.isEmpty && UserDefaults.standard.bool(forKey: Self.archiveDoorHiddenPrefix + me)
        }
        nonmutating set {
            guard !me.isEmpty else { return }
            UserDefaults.standard.set(newValue, forKey: Self.archiveDoorHiddenPrefix + me)
            archiveDoorTick &+= 1
        }
    }
    /// The chats the Archived row stands for.
    private var archivedChats: [Conversation] {
        (repo.conversations + [OfficialChannelStore.shared.listEntry].compactMap { $0 })
            .filter { $0.isArchived(me) && !$0.isCleared(me) && (Flags.groupsEnabled || !$0.isGroup) }
    }
    /// Where the Archived Chats row can exist: the same gate as `listDoors`, plus something archived.
    /// The pull-down and the menu item that bring a hidden row back are offered only here.
    private var archiveDoorCanShow: Bool {
        !folderFilterOn && chatFilter == 0 && searchTrimmed.isEmpty && !selecting && !archivedChats.isEmpty
    }
    private var listDoors: [ChatListDoor] {
        // Shared with Android: on All only, with no folder and no search (and not while selecting).
        guard !folderFilterOn, chatFilter == 0, searchTrimmed.isEmpty, !selecting else { return [] }
        var out: [ChatListDoor] = []
        let archivedChats = self.archivedChats
        if !archivedChats.isEmpty, !archiveDoorHidden {
            // Owner 2026-11-28 (the reference app's archive row): the names of the archived chats,
            // newest first, as the second line, and a grey badge with how many of them are unread.
            let newest = archivedChats.sorted { $0.updatedAtMillis > $1.updatedAtMillis }
            out.append(ChatListDoor(kind: .archive, count: archivedChats.count,
                                    names: newest.prefix(12).map { $0.displayName(me) }.joined(separator: ", "),
                                    unreadChats: archivedChats.filter { $0.unread(me) > 0 }.count))
        }
        let requests = repo.conversations.filter {
            !$0.isCleared(me) && !$0.isBlockedByMe(me) && MessageRequests.stance($0, myUid: me) == .incoming
        }
        if !requests.isEmpty {
            out.append(ChatListDoor(kind: .requests, count: requests.count,
                                    names: requests.map { $0.displayName(me) }.joined(separator: ", ")))
        }
        return out
    }
    /// "Message Requests (3)" — the count travels on the entry now that the rows are out of the
    /// list and off the tab badge; without it nothing on the Chats tab would say anyone is waiting.
    private var requestsMenuTitle: String {
        let n = pendingRequestCount
        return n > 0 ? "Message Requests (\(n))" : "Message Requests"
    }
    @State private var showDeleteSelected = false
    @State private var storyLimitReached = false
    /// The server says this account may not post a story at all — see `AppLimits.storiesEnabled`.
    @State private var storiesOff = false
    /// Observed, so the button closes the moment the fiftieth story lands rather than at the next
    /// launch — `StoriesService` is `@Observable` and this reads its two counter properties.
    private var storyBudget: StoriesService { StoriesService.shared }
    @State private var showMyQR = false   // welcome empty-state → My QR Code sheet
    @State private var welcomeGreet = 0   // one-shot greeting bounce on the welcome glyph
    /// ⚠️ THE COVER IS GONE, AND SO ARE `viewerSourceID` AND `viewerHero` (2026-08-07, migration
    /// complete). Every story door in the app — this row, the chat-row rings, the archive, both
    /// profiles, a reply quote and the uploading card — now opens through `StoryDoor`, which is our
    /// own presentation, our own gesture and our own animation end to end. There is no
    /// `fullScreenCover` and no `.navigationTransition(.zoom(...))` left on any of them.
    ///
    /// Do not bring one back to "fix" a door. Two presentations for one interaction is what made the
    /// scroll-down feel like a different gesture depending on which circle you had tapped, and it is
    /// what build 481's crash cost. `StoryDoor` is the one way in.
    @State private var profileGroup: StoryGroup?
    // (`storyDoorState` went with the row: it existed to freeze the row's order while a viewer was
    // open, and this page has no row to freeze. It lives in `StoriesTabView` now.)
    /// ⛔ THE ARCHIVE ROW IS HIDDEN UNTIL THE LIST IS PULLED DOWN — the reference app's behaviour,
    /// which he asked for by name and asked me to change nothing else about the row.
    ///
    /// Theirs is not a disclosure control and there is nothing to tap: the row lives above the first
    /// chat, off the top of the list, and the only way to it is to overscroll. Pull down and it is
    /// there; scroll back down and it is gone again until the next pull. Their own documentation for
    /// it is one line — "pull down on the inbox list to unhide the archived chats folder, as well as
    /// pull up on the list to temporarily hide it" — and once it goes out of view it returns to
    /// hidden rather than staying put.
    ///
    /// ⚠️ IT IS INSERTED WHILE THE LIST IS ALREADY PULLED OPEN, and that is the whole trick. By the
    /// time this flips true the finger has already dragged the content down past the row's own
    /// height, so a 44pt row appearing at the top fills a gap that is already there instead of
    /// shoving every chat down. That is why there is no animation on it: the finger is the animation.
    // Stories opt-out (Settings > Stories > Turn Off Stories): the row disappears and chat-row
    // rings go dark — the whole surface, not a hidden-but-alive row.
    @AppStorage("storiesOptedOut") private var storiesOptedOut = false

    // MARK: - The chat list's story door
    //
    // ⛔ `openStoryFromRow` AND `openUploadingStory` MOVED TO `StoriesTabView` (2026-08-30),
    // with the row itself. They are not duplicated here: the row's door is unpinned (the
    // viewer pages person to person and the row has a card for whoever you paged to), the
    // ring's door below is pinned, and two copies of that distinction is exactly how one of
    // them ends up quietly wrong. The story-limit alerts and `composeStory` stay standing but
    // UNREFERENCED since the menu's Add Story was removed (2026-09-02) — see the note there.

    /// THE CHAT LIST'S RINGED AVATAR. Same door, same flight, and because the ring reports its
    /// radius as half its width the story grows out of it and lands back into it as a CIRCLE —
    /// The reference app's shape, the owner's reference. See StoryCardMorph's circular branch.
    ///
    /// `pinned` (the door's default), unlike the row: the ring is the only anchor this list has for
    /// the person who was tapped, and paging on to somebody else does not produce a second one.
    ///
    /// One person's story alone (`among:` left empty). The list is sorted by conversation, not by
    /// story, so paging out of a ring would walk an order nothing on screen is showing.
    private func openStoryFromRing(_ conv: Conversation, _ g: StoryGroup) {
        StoryDoor.open(g, from: "row-\(conv.id)", deliveredToMe: true,
                       onProfile: { grp in profileGroup = grp })
    }

    // Welcome empty state: icon + copy + the three ways to get a first chat going.
    // Reuses the existing flows (NewChatView search, MyQRView, Settings' invite text).
    private var inviteText: String {
        let h = profile.me?.handle ?? ""
        return h.isEmpty ? "Chat with me on Fariin." : "Chat with me on Fariin, my username is @\(h)"
    }
    // Big-app empty state (the big messengers rule: one visual, one line, ONE button).
    // The stacked three-pill version read as clutter — secondary actions are quiet
    // inline text links instead.
    private var emptyWelcome: some View {
        VStack(spacing: 14) {
            // ⛔ HIS OWN CHAT MARK — owner, 2026-09-11: "update, use my custom icon chats". It was
            // `bubble.left.and.bubble.right.fill`, an SF Symbol, on the one screen a brand-new
            // account sees first — drawn in a different hand from the tab bar two inches below it.
            //
            // ⚠️ AN ASSET CANNOT TAKE `.symbolEffect`, so the greeting had to be re-expressed rather
            // than dropped. `symbolEffect(.bounce)` is SF Symbols only; on an `Image(_:)` it does
            // nothing at all, quietly. A spring on a `scaleEffect` driven by the same one-shot
            // counter gives the same single greeting — the note that was here about an endless
            // repeat reading as fidgety is still the reason it fires once.
            Image("ic_chat").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 40, height: 40)
                .foregroundStyle(.quaternary)
                .scaleEffect(welcomeGreet > 0 ? 1 : 0.86)
                .animation(.spring(response: 0.5, dampingFraction: 0.55), value: welcomeGreet)
                .onAppear { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { welcomeGreet += 1 } }
            VStack(spacing: 4) {
                Text("No chats yet").font(.title3.weight(.semibold))
                Text("Find a friend by username to start talking.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            // NOTHING ELSE. A fresh account used to get a "Find People" button plus "My QR" and
            // "Invite" links stacked under the message, which read as a landing page rather than an
            // empty inbox. The standard apps all show only a glyph, a title and one line here -
            // the actions already live in the compose button in the nav bar, so repeating them cluttered
            // the first thing a new user ever sees.
        }
        .padding(.horizontal, 32)
    }

    private func storyCid(_ other: String) -> String {
        // A group's ring (owner 2026-10-23) opens the group chat itself.
        if other.hasPrefix(StoryGroup.groupKeyPrefix) { return String(other.dropFirst(StoryGroup.groupKeyPrefix.count)) }
        return [AuthService.shared.uid ?? "", other].sorted().joined(separator: "_")
    }
    private func openStoryChat(_ g: StoryGroup) {
        openChat(ChatTarget(id: storyCid(g.authorUid), name: g.name, photo: g.photoUrl))
    }
    /// ⛔ ONE DOOR FOR EVERY CHAT THIS LIST OPENS. Narrow (every iPhone): the push it always was,
    /// `path.append(t)`, plus a note of where it landed. Wide: the chat goes in the right-hand pane
    /// and the list keeps whatever page it is on. A public group's page is not a chat and is still
    /// pushed on `path` by its callers, in the list column.
    private func openChat(_ t: ChatTarget) {
        if wide {
            selectedChat = t
            return
        }
        let depth = path.count + 1
        path.append(t)
        lastPushedChat = PushedChat(target: t, depth: depth)
    }
    /// Wide only: a chat that leaves the list (deleted for me, archived, left) leaves the right-hand
    /// pane too, as it would be popped off the stack narrow. Narrow does nothing here: the chat was
    /// never in a pane, and a list action cannot reach a chat that is covering the list.
    private func closeIfOpen<S: Sequence>(_ ids: S) where S.Element == String {
        guard wide, let s = selectedChat, ids.contains(s.id) else { return }
        selectedChat = nil
    }
    // Header fade: hide the nav-bar icons while a chat is pushed so they
    // don't float statically over the screen during the interactive swipe-back. Driven by
    // navigation depth — a non-empty path (which holds through the ENTIRE drag) keeps them
    // hidden; they fade back only when the list is fully back (path empty again on commit).
    @State private var showHeaderIcons = true
    /// The header buttons' edges, so "Waiting for network" centres between them (owner 2026-11-19).
    @State private var headerEdges = HeaderEdges()

    // Drops the toolbar icons to opacity 0 the instant we leave the list and fades them
    // back when it re-appears — without this SwiftUI keeps them pinned over the transition.
    private struct SwipeFade: ViewModifier {
        let on: Bool
        func body(content: Content) -> some View {
            content.opacity(on ? 1 : 0).animation(.easeInOut(duration: 0.15), value: on)
        }
    }

    private var me: String { AuthService.shared.uid ?? "" }
    private var dark: Bool { scheme == .dark }
    /// The ring a chat row wears: the 1:1 peer's stories, or a group's own ring (owner 2026-10-25:
    /// "after a group story is posted the group's row shows no ring"). A group's ring is keyed
    /// "g:" + its id in `others`, my own posts included; a group story of mine that sits in My Story
    /// instead (an upload in flight) is gathered into a ring of the same key, so either way the
    /// viewer opens it as the group's.
    private func storyRing(_ conv: Conversation) -> StoryGroup? {
        guard !UserDefaults.standard.bool(forKey: "storiesOptedOut") else { return nil }   // opted out: no rings anywhere
        guard conv.isGroup else {
            guard !StoryPrefs.isHidden(conv.otherUid(me)) else { return nil }   // hidden author: no ring on the chat-list avatar
            return storiesRepo.others.first(where: { $0.authorUid == conv.otherUid(me) })
        }
        let key = StoryGroup.groupKeyPrefix + conv.id
        guard !StoryPrefs.isHidden(key) else { return nil }   // "…" → Hide on the group's ring
        if let g = storiesRepo.others.first(where: { $0.authorUid == key }), !g.stories.isEmpty { return g }
        let mine = storiesRepo.mine?.stories.filter { $0.groupId == conv.id } ?? []
        guard !mine.isEmpty else { return nil }
        return StoryGroup(authorUid: key, name: conv.displayName(me), photoUrl: conv.displayPhoto(me),
                          stories: mine, lastViewedAt: nil, isMine: true)
    }
    // Per-segment seen flags for the row's ring (empty = no active story → no ring).
    private func storySeen(_ conv: Conversation) -> [Bool] {
        guard let g = storyRing(conv) else { return [] }
        // upTo watermark = same split-brain guard as the stories row (server lastViewedAt
        // covers views from other devices / reinstalls, not just local flags).
        return StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt)
    }

    // Mark every (non-archived) unread chat as read. Same filter as the tab badge — including
    // the blocked exclusion the badge always had: marking a silently-blocked chat read sent the
    // blocked person read receipts, revealing the block-hidden activity (audit).
    private func markAllRead() {
        let ids = repo.conversations
            .filter { !$0.isCleared(me) && !$0.isArchived(me) && !$0.isBlockedByMe(me)
                      && (Flags.groupsEnabled || !$0.isGroup)   // the clause the badge has; see above
                      && $0.hasUnreadMark(me) }   // clears a manual mark too — that is what "read all" means
            .map(\.id)
        for id in ids { NotificationCleaner.clear(cid: id) }   // their banners go, as one row's Read does (K-75)
        Task { await withTaskGroup(of: Void.self) { g in for id in ids { g.addTask { await ChatService.resetUnread(id); await ChatService.markRead(id) } } } }
    }

    // One chat-list row: full-row Button (a NavigationLink would draw the disclosure chevron;
    // in edit mode a Button is auto-disabled so native multi-select toggles via the row tag),
    // long-press menu + conversation PEEK preview, swipe actions both edges.
    /// In edit mode the List's own selection only reacts to taps on NON-interactive row content, and
    /// every chat row is a Button — so a tap on the avatar, the name, or the empty space was swallowed
    /// and pushed the chat instead of selecting it. Only the checkbox (outside the Button) worked.
    /// Route those taps here so the whole row toggles, like Mail and the reference app.
    private func toggleSelection(_ id: String) { toggleTick(id, in: $selection) }

    /// THE SEARCH BOX'S TEST, A METHOD AND NOT AN INLINE CLOSURE. `visible` is one long chained
    /// expression and it is already at this file's type-checker budget — adding four lines
    /// inside the chain tipped it over ("unable to type-check this expression in reasonable
    /// time"), which is the same wall the story handlers hit. Named, it costs the checker
    /// nothing.
    ///
    /// Name only. The previews are ciphertext until a row decrypts them, so matching on those
    /// would search whatever subset happened to be decrypted and silently miss the rest.
    ///
    /// ⛔ NOT ONLY THE SHOWN NAME (2026-12-01, the reference app's local search): a 1:1 chat also
    /// answers to the other person's own profile name (under a saved contact name) and to their
    /// @username when this run has read their profile; a group or channel to its public @name.
    /// So "@abdi" finds the chat with @abdi on the keystroke, with no server wait.
    private func searchMatches(_ c: Conversation) -> Bool {
        if searchTrimmed.isEmpty { return true }
        // A "#tag" is looked for in messages only (the reference app skips its local peers for
        // it); `normalize` drops the '#', so "#abdi" would otherwise list chats named Abdi.
        if searchTrimmed.hasPrefix("#") { return false }
        var names = [c.displayName(me)]
        if c.isGroup {
            if !c.publicName.isEmpty { names.append(c.publicName) }
        } else if !c.isDeletedAccount(c.otherUid(me)) {
            // A deleted account answers only to "Deleted Account": its old name and @username
            // belong to nobody now (the @username may already be someone else's).
            let other = c.otherUid(me)
            if let own = c.names[other], !own.isEmpty { names.append(own) }
            // This run's copy first, then the on-disk map of every @username ever read here.
            if let handle = ProfileStore.shared.known(other)?.handle ?? HandleIndex.handle(other),
               !handle.isEmpty { names.append(handle) }
        }
        return ChatSearch.peerMatch(query: chatSearch, names: names)
    }

    /// The query, once. Read from four places in a body that re-runs on every typing dot.
    private var searchTrimmed: String { chatSearch.trimmingCharacters(in: .whitespaces) }

    /// 2026-09-24 feature-audit: a search or a filter other than All has to see EVERY chat, so the
    /// repository keeps paging until there is nothing older (see `needWholeList`).
    private var needsWholeList: Bool { chatFilter != 0 || folderFilterOn || !searchTrimmed.isEmpty }

    /// 2026-09-24 feature-audit: the list is empty only for now. Older chats are still being fetched
    /// for a search or filter, or the All list's newest page held nothing to show (all of it
    /// archived or cleared) and there is more behind it. Holds back the empty state meanwhile.
    private var olderChatsPending: Bool {
        repo.loadingWholeList || (chatFilter == 0 && !folderFilterOn && searchTrimmed.isEmpty && repo.canLoadOlder)
    }

    /// Found people who are NOT already a row above. Somebody you chat with matching the query is
    /// already in the list; offering to "start" a chat you are in the middle of would be two rows
    /// for one person saying different things.
    private var newPeople: [UserProfile] {
        let v = visible
        // S2: the set of people already in the list, once per new `visible`.
        let known: Set<String>
        if let k = visibleMemo.knownPeople, visibleMemo.knownStamp == visibleMemo.stamp {
            known = k
        } else {
            known = Set(v.compactMap { $0.isGroup ? nil : $0.otherUid(me) })
            visibleMemo.knownPeople = known
            visibleMemo.knownStamp = visibleMemo.stamp
        }
        return userHits.filter { !known.contains($0.id) && $0.id != me }
    }

    /// One found stranger. Tapping opens the chat with them, which is what creates it.
    ///
    /// ⚠️ THEIR PHOTO IS THEIR CHOICE. A search result is by definition somebody you may not know,
    /// so the Profile Picture audience is honoured here exactly as `NewChatView` honours it — the
    /// two are the same situation and must not answer it differently.
    /// ⛔ THE BUTTON AND THE LIST-ROW MODIFIERS ARE GONE, and both for the same reason: this row is
    /// a `UITableView` cell now. The table's `didSelectRowAt` owns the tap (see `openPerson`), and a
    /// `Button` inside the cell would take that touch before the table ever saw it — the same
    /// swallowing that made `chatListRow` attach its context menu to the label rather than the
    /// Button. `listRowInsets`, `listRowSeparator`, `listRowBackground` and `selectionDisabled` were
    /// instructions to a `List` that no longer exists; the table answers all four itself
    /// (`margins(.all, 0)`, `separatorStyle = .none`, a clear cell, and `canEditRowAt` false for
    /// this section).
    @ViewBuilder private func newPersonRow(_ u: UserProfile) -> some View {
        HStack(spacing: 12) {
            AvatarView(name: u.name.isEmpty ? u.handle : u.name,
                       photoUrl: PrivacyPrefs.allows(u.privacy, "photo",
                                                     contactOfMine: PrivacyPrefs.mayViewPhotoOf(u.id))
                                 ? u.photoUrl : nil,
                       size: 56)
                .padding(.vertical, 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(u.name.isEmpty ? u.handle : u.name).font(.headline).foregroundStyle(.primary)
                // Blue like a channel's @name in the same list (owner 2026-10-29).
                Text("@\(u.handle)").font(.subheadline).foregroundStyle(Color.fariinAction)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .contentShape(Rectangle())
    }

    /// The same found person on the search page, in its compact row (2026-12-01, `SearchPeerRow`).
    /// Same photo rule as `newPersonRow`; the @name stays blue (owner 2026-10-29).
    /// A person I saved as a contact shows under my name for them, as their chat row would.
    @ViewBuilder private func searchPersonRow(_ u: UserProfile) -> some View {
        SearchPeerRow(name: ContactNames.shared.name(for: u.id) ?? (u.name.isEmpty ? u.handle : u.name),
                      photo: PrivacyPrefs.allows(u.privacy, "photo",
                                                 contactOfMine: PrivacyPrefs.mayViewPhotoOf(u.id))
                          ? u.photoUrl : nil,
                      uid: u.id,
                      handle: u.handle,
                      personName: true)
    }

    /// Tapping a stranger opens the chat with them, which is what creates it. Lifted out of the row
    /// unchanged when the row stopped being a Button.
    private func openPerson(_ u: UserProfile) {
        let cid = ChatService.convId(me, u.id)
        chatSearch = ""
        openChat(ChatTarget(id: cid, name: u.name.isEmpty ? u.handle : u.name, photo: u.photoUrl))
        Task { try? await ChatService.openConversation(other: u) }
    }

    /// THE SEARCH PAGE, as one value. See the `.overlay` above for why it exists and where it sits.
    ///
    /// ⚠️ `AnyView`, AND FOR THIS FILE'S USUAL REASON. Nine arguments written inline in that chain is
    /// exactly the kind of addition that has tipped this body into "unable to type-check this
    /// expression in reasonable time" — the archive destination did it once and `visible`'s own
    /// search filter did it twice. Erased here, the chain sees one already-solved view.
    ///
    /// ⚠️ THE TWO CALLBACKS ARE THE ONES THE LIST ALREADY USES, not new ones. `onOpenChat` is the
    /// same push `ChatListTable.onOpen` makes and `onOpenPerson` is `openPerson` itself, so a chat
    /// opened from the search page and the same chat opened from the list are the same navigation.
    /// Whether the search page waits on the server for what is typed now. Never for a query that
    /// is never sent ('#' tags, a bare "@") or one answered before (`globalCache`): those are
    /// answered on the lookup's first turn, and the frame before it showed the placeholder and a
    /// leftover `remoteLoading` from the query typed before.
    private var remoteWaiting: Bool {
        let key = searchTrimmed.lowercased()
        if key.hasPrefix("#") || key.trimmingCharacters(in: CharacterSet(charactersIn: "@")).isEmpty { return false }
        if globalCache[key] != nil { return false }
        return remoteLoading || remoteAnswered != key
    }

    private var chatSearchOverlay: AnyView {
        AnyView(
            ChatSearchOverlay(
                query: searchTrimmed,
                me: me,
                dark: dark,
                // Only the server call for this query (owner 2026-12-01, "akrea": the page waited on
                // the whole chat list too and sat on a skeleton). Older chats still arriving are the
                // page's own small spinner (`ChatSearchPage`, `repo.loadingWholeList`).
                searching: remoteWaiting,
                remoteAnswered: remoteAnswered,
                remoteFailed: !remoteFailed.isEmpty && remoteFailed == searchTrimmed.lowercased(),
                onRetrySearch: { searchRetry += 1 },
                chats: { visible },
                people: { newPeople },
                myPeople: { myHits },
                groups: { groupHits },
                globalOrder: { globalOrder },
                chatMenu: { chatMenuElements($0, fromSearch: true) },
                chatPeek: { chatPeek($0) },
                personRow: { AnyView(searchPersonRow($0)) },
                onOpenChat: { conv in
                    openChat(ChatTarget(id: conv.id, name: conv.displayName(me),
                                        photo: conv.displayPhoto(me)))
                    // The page dismisses its search on open (`ChatSearchPage.select`), and the text
                    // goes with it, so Back lands on the plain list, as on Stories.
                    chatSearch = ""
                },
                // A found message: the new ThreadView takes `pendingMessageId` as it opens and pages
                // to that message, the same door a quoted post and the media gallery use. An id
                // nobody takes is cleared after 10 s.
                onOpenMessage: { conv, mid in
                    AppRouter.shared.pendingMessageId = mid
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        if AppRouter.shared.pendingMessageId == mid { AppRouter.shared.pendingMessageId = nil }
                    }
                    let target = ChatTarget(id: conv.id, name: conv.displayName(me),
                                            photo: conv.displayPhoto(me))
                    // Wide, with this chat already in the right-hand pane: the pane is keyed by the
                    // chat id, so setting the same chat again makes no new ThreadView and nobody
                    // takes the id (it would wait 10 s for the NEXT chat opened). Empty the pane,
                    // then put the chat back a moment later (its own update, as `openChatFromGallery`
                    // waits), so a new one opens at the message.
                    if wide, selectedChat?.id == conv.id {
                        selectedChat = nil
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 100_000_000)
                            openChat(target)
                        }
                    } else {
                        openChat(target)
                    }
                    chatSearch = ""
                },
                onOpenPerson: { openPerson($0) },
                // A public group I am not in: its page on `path`, pushed on the tap like a chat
                // (the router door, `openPendingPublicGroup`, is for links from outside the list).
                onOpenPublicGroup: { t in
                    // A group the server says I am in, but outside the loaded part of my chat list
                    // (owner 2026-10-23, 5th report: @v is an admin of Juni). Its chat goes on the
                    // path at once, like a chat row, instead of a visitor's page that swaps itself
                    // for the chat in the middle of the push.
                    if let cid = t.cid, let p = GroupDirectory.cachedPreview(name: nil, cid: cid), p.isMember {
                        openChat(ChatTarget(id: cid, name: p.title, photo: p.photoUrl))
                    } else {
                        path.append(t)
                    }
                    chatSearch = ""
                },
                // The search reports whether it is up (`clearCovers` closes it before a door moves).
                // Plain: only the folder tabs animate this (`folderBarLayer` carries its own
                // animation), the tab bar and the list's cards change at once.
                onSearchingChange: { on in
                    searchPresented = on
                    // The answers are kept for one search; closing it lets the next one ask again.
                    if !on { globalCache = [:]; searchSession += 1 }
                },
                // "Did you mean …?" (owner 2026-10-31): the suggestion goes into the field.
                onSuggest: { chatSearch = $0 })
        )
    }

    /// Whether `key` only adds letters to the query the rows on screen answer (a leading "@" on
    /// either side ignored), so those rows may stay while it is looked up.
    private static func narrows(_ key: String, answered: String) -> Bool {
        let bare = { (s: String) in String(s.drop(while: { $0 == "@" })) }
        let a = bare(answered)
        return !a.isEmpty && bare(key).hasPrefix(a)
    }

    /// Ask the server who owns this username. Debounced by the trailing-edge check rather than by a
    /// timer: a stale answer is discarded when it lands, so a fast typist never sees the result of a
    /// query they have moved on from.
    private func lookUpPeople(_ raw: String) async {
        let q = raw.trimmingCharacters(in: .whitespaces)
        let key = q.lowercased()
        // Under the server's 3-character minimum the exact handle only is asked (owner 2026-10-11:
        // "@V" must be findable), so only an empty query stops here. A '#' query is a hashtag:
        // it is looked for in messages only, never sent as a username (2026-12-01).
        guard !q.trimmingCharacters(in: CharacterSet(charactersIn: "@")).isEmpty, !q.hasPrefix("#") else {
            userHits = []; myHits = []; groupHits = []; globalOrder = []
            remoteLoading = false; remoteAnswered = key; remoteFailed = ""; return
        }
        // ⛔ THE REFERENCE APP'S TIMING — owner, 2026-10-04. A query answered before is answered again
        // at once with no request, no wait and no loading sign (theirs keeps one context per
        // query); a new one waits 0.4s, and `.task(id:)` cancels it on the next keystroke, so a
        // request is only ever sent for the query the typist stopped on. Meanwhile the previous
        // answer stays on screen (theirs does the same) until the new one lands.
        if let cached = globalCache[key] {
            userHits = cached.people; myHits = cached.myPeople; groupHits = cached.groups
            globalOrder = cached.order
            remoteLoading = false; remoteAnswered = key; remoteFailed = ""
            return
        }
        // A different word, not more letters of the one answered: its people, groups and `my`
        // chats answer nothing typed now, so they go at once instead of sitting under the new text
        // for the wait and the round trip (counted as results, they also held off the placeholder).
        // Typing on ("abd" to "abdi") keeps them; the page drops the ones that stop matching.
        if !Self.narrows(key, answered: remoteAnswered) {
            userHits = []; myHits = []; groupHits = []; globalOrder = []
        }
        remoteLoading = true
        let session = searchSession
        // Every way out clears the flag for this query, a cancelled task included. A newer query
        // has already set it for itself, so only the query still in the field clears it.
        defer { if chatSearch.trimmingCharacters(in: .whitespaces) == q { remoteLoading = false } }
        try? await Task.sleep(nanoseconds: 400_000_000)
        if Task.isCancelled { return }
        // Answered while this one waited: the same text typed again ("abdi", "abdis", "abdi")
        // while its first request was still out. No second request (it counts against the
        // server's per-minute budget).
        if let cached = globalCache[key] {
            userHits = cached.people; myHits = cached.myPeople; groupHits = cached.groups
            globalOrder = cached.order
            remoteAnswered = key; remoteFailed = ""
            return
        }
        var tries = 0
        while true {
            // A pasted fariin.com/<name> link asks for the name in it (its owner comes first: the
            // server sorts the exact name to the top).
            let answer = await ChatService.searchGlobal(prefix: ChatSearch.linkName(q) ?? q, groups: Flags.groupsEnabled)
            // An empty answer is an answer and is kept; a failure (timeout, offline, rate limit) is not.
            // Not into a search that has closed since the call went out (its cache was emptied).
            if !answer.failed && session == searchSession { globalCache[key] = answer }
            // A failure from a task already cancelled is the cancel itself, not the server's answer:
            // the lookup that replaced it is still out, so its rows and its waiting stay as they are.
            if answer.failed && Task.isCancelled { return }
            guard chatSearch.trimmingCharacters(in: .whitespaces) == q else { return }
            // A failed second call for text that already has a good answer (the first call landed
            // meanwhile) keeps the good rows rather than the failure's exact-handle fallback.
            if answer.failed, let cached = globalCache[key] {
                userHits = cached.people; myHits = cached.myPeople; groupHits = cached.groups
                globalOrder = cached.order
                remoteAnswered = key; remoteFailed = ""
                return
            }
            userHits = answer.people
            myHits = answer.myPeople
            globalOrder = answer.order
            groupHits = answer.groups
            remoteAnswered = key
            guard answer.failed else { remoteFailed = ""; return }
            // FAILED IS NOT "NOTHING FOUND" (2026-12-02). Offline, a timeout or the per-minute limit
            // used to end here as an answer, so the page said there were no results and stayed that
            // way when the line came back. Now the page says the search could not reach Fariin,
            // with Retry, and this asks again by itself (`waitToRetry`).
            remoteFailed = key
            remoteLoading = false
            guard await waitToRetry(after: tries, query: q) else { return }
            tries += 1
            remoteLoading = true
        }
    }

    /// The pause before a failed lookup asks again. Never while the phone has no route; once it
    /// has one, 2, 5, 10 and 20 s on the first four failures (the server allows 30 calls a
    /// minute, shared with mentions and add-people), then only a route coming back. Retry on the
    /// page (`searchRetry`) cuts any wait short. False when the query moved on or the task ended.
    private func waitToRetry(after tries: Int, query q: String) async -> Bool {
        let pauses: [Double] = [2, 5, 10, 20]
        let token = searchRetry
        var waited = 0.0
        var sawNoRoute = false
        while true {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if Task.isCancelled || chatSearch.trimmingCharacters(in: .whitespaces) != q { return false }
            if searchRetry != token { return true }
            guard connection.routeUp else { sawNoRoute = true; waited = 0; continue }
            waited += 0.5
            // Back online after a stretch without a route: one more try, whatever the count.
            if sawNoRoute && waited >= 1 { return true }
            if tries < pauses.count && waited >= pauses[tries] { return true }
        }
    }

    /// The two halves of `visible`, for the "Pinned" / "Chats" sections.
    ///
    /// ⚠️ ONE PROPERTY RETURNING BOTH, AND THAT IS NOT TIDINESS. `visible` filters and SORTS the
    /// whole conversation list every time it is read, and this body re-runs on typing indicators,
    /// presence dots and read receipts. Two separate `pinned` / `unpinned` properties would sort it
    /// twice more on every one of those passes, for an answer that was already in hand.
    ///
    /// Split off the SAME sorted array, so a chat cannot land in both or in neither, and the order
    /// inside each section is the order it already had.
    private var chatSections: (pinned: [Conversation], rest: [Conversation]) {
        let v = visible
        // S2: split once per new `visible`, not once per read.
        if let split = visibleMemo.sections, visibleMemo.sectionsStamp == visibleMemo.stamp { return split }
        let split = (v.filter { $0.isPinned(me) }, v.filter { !$0.isPinned(me) })
        visibleMemo.sections = split
        visibleMemo.sectionsStamp = visibleMemo.stamp
        return split
    }

    /// A section heading, theirs, read from source 2026-09-02 (`CLVTableDataSource.swift:309-322`):
    /// `.headline` — 17pt semibold, the same style and weight as a row's NAME — in the label colour,
    /// with insets of 14 above, 8 below and 16 each side.
    ///
    /// ⚠️ `.textCase(nil)` IS LOAD-BEARING. A SwiftUI plain-list section header upper-cases its text
    /// by default, so this would read "PINNED" — which is Apple's grouped-list convention and not
    /// what theirs draws. ⚠️ `.listRowInsets` is what lets the 16pt leading land where the row's own
    /// 16pt gutter does; the header is a row like any other and inherits the same zeroed insets.
    ///
    /// ⛔ A `Section` HEADER AGAIN, AND THE STYLE IS WHAT KEEPS IT SCROLLING. It was briefly a plain
    /// row, because a PLAIN list floats its headers and he reported them not following the scroll.
    /// That worked and cost more than it bought: a heading that is a row is a peer of a chat row in
    /// SwiftUI's diff, free to animate across one, which is the pin/unpin overlap he reported next.
    /// Their table is `style: .grouped`, where headers scroll AND sections stay sections — see
    /// `.listStyle(.grouped)` at the list.
    ///
    /// ⛔ ONE NUMBER FOR EVERY HEADING, 14, AND I INVENTED THE EXCEPTION — owner, 2026-09-02: "go
    /// read the real code, get the space the reference uses between search and Pinned, then make it
    /// exactly like that".
    ///
    /// Read from their source rather than guessed at this time. `CLVTableDataSource`'s
    /// `viewForHeaderInSection` builds a plain container with
    /// `layoutMargins = (top: 14, leading: 16, bottom: 8, trailing: 16)` and a `dynamicTypeHeadline`
    /// label in `.label`, and that is the whole of it — there is no first-section case in their file.
    /// My `first: 8` was an adjustment by eye toward a number I had not looked up, which is the
    /// exact move his instruction is aimed at.
    ///
    /// ⚠️ AND THE 14 IS THE ONLY SPACING THEY ALLOW. The same file returns `.leastNormalMagnitude`
    /// for every titleless header and for every footer, with the comment "we do not want that
    /// spacing" — so nothing sits between the search field and this heading except these 14 points.
    /// The list's own top margin below therefore has to be 0, or ours is 14 plus whatever we added.
    @ViewBuilder private func chatSectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            // ⛔ `Color(.label)`, NOT `.primary` — owner, 2026-09-02, off build 725: "chats and
            // pinned text now looks dark, make it like the reference exactly". `.primary` is a
            // HIERARCHICAL style, and inside a list's header environment the primary level can
            // still render dimmed — which on his phone it did, a grey where theirs is full label.
            // The reference app's header colour is literally `UIColor.label` (read from its chat
            // list data source), so this is not an approximation of their colour, it is their
            // colour, and a concrete `Color` carries no hierarchy for a container to dim.
            .foregroundStyle(Color(.label))
            .textCase(nil)
            .padding(.top, 14)
            .padding(.bottom, 8)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .selectionDisabled(true)
    }

    /// ⛔ ONCE PER CHANGE, NOT ONCE PER READ (perf audit 2026-11-11, S2). This used to run its seven
    /// filters and the sort over every chat on each of the three or four reads a single body pass
    /// makes (sections, empty state, get-started cue, the found-people filter). It is now made once
    /// for each new set of inputs and handed back as is until one of them changes.
    ///
    /// ⚠️ EVERY OBSERVABLE INPUT IS READ BEFORE THE MEMO IS CONSULTED, and that is load-bearing:
    /// SwiftUI re-subscribes on every body pass to exactly what that pass read, so a cache hit that
    /// skipped the reads would quietly unsubscribe this screen from the chat list. The reads are
    /// cheap (an array reference, a version number, a few small sets); the filtering is what is saved.
    private var visible: [Conversation] {
        let all = repo.conversations
        let official = officialChannel.listEntry
        let leaving = LeaveGroupUndo.shared.hiddenIds
        let drafts = Drafts.shared.map
        let live = liveCallCid
        let key = ChatListVisibleMemo.Key(list: repo.listVersion, official: official, leaving: leaving,
                                          drafts: drafts, voiceDrafts: Set(AudioRecorder.draftIndex.keys),
                                          live: live, search: chatSearch, filter: chatFilter, me: me,
                                          groupsOn: Flags.groupsEnabled, policy: MsgPolicy.shared.revision,
                                          folder: folderFilter)
        if visibleMemo.key == key { return visibleMemo.value }
        let made = makeVisible(all: all, official: official, leaving: leaving, live: live)
        visibleMemo.key = key
        visibleMemo.value = made
        visibleMemo.stamp &+= 1
        return made
    }

    private func makeVisible(all: [Conversation], official: Conversation?, leaving: Set<String>,
                             live: String?) -> [Conversation] {
        // The official channel joins the list as an ordinary Conversation value, so every filter,
        // sort, badge and swipe below treats it like any other chat and none of them had to learn
        // what an announcement is. It is nil until it has something to say — another mainstream messenger
        // keeps its release channel hidden the same way (an internal visibility flag) so a brand-new account never
        // opens onto an empty official chat.
        // `live` is read ONCE by the caller — the comparator below runs n·log n times.
        // ⛔ STEPS, NOT ONE CHAIN. This was a single chained expression and it sat exactly at the
        // type-checker's budget: adding one `.filter` for the search box tipped it into "unable to
        // type-check this expression in reasonable time", twice. Each step is annotated, so the
        // checker resolves them one at a time instead of solving the whole pipeline at once.
        var out = all + [official].compactMap { $0 }
        // ⛔ A SEARCH HAS ITS OWN LIST (2026-12-01, the reference app's local search): it covers
        // archived chats too, and it does not obey the list's Unread/Groups/Channels filter or the
        // chosen folder, which nothing on the search page would show is still on.
        let searching = !searchTrimmed.isEmpty
        out = out.filter { !$0.isCleared(me) && (searching || !$0.isArchived(me)) }
        out = out.filter { Flags.groupsEnabled || !$0.isGroup }
        // A group I just left stays out of the list while its Undo bar is up (owner 2026-10-25).
        if !leaving.isEmpty { out = out.filter { !leaving.contains($0.id) } }
        // ⛔ A PENDING REQUEST IS NOT A CHAT — owner, 2026-09-11, on the new spec (§11): "A pending
        // request must NOT appear as a normal conversation in the Main Chat List." This reverses
        // his 08-04 placement, on his word. Somebody's unanswered request to me lives on the
        // Message Requests page and nowhere else; my OWN unanswered request to somebody stays
        // here, because that is my chat and I am the one waiting.
        out = out.filter { MessageRequests.stance($0, myUid: me) != .incoming }
        // owner 2026-10-18: with Message Requests switched off (MsgPolicy) a stranger's chat comes
        // straight here, so a stranger I have BLOCKED stays out of the list, as their request stays
        // off the Requests page today. Nothing of theirs shows until I answer or unblock.
        out = out.filter { (c: Conversation) -> Bool in
            !(MessageRequests.rawStance(c, myUid: me) == .incoming && c.isBlockedByMe(me))
        }
        // A 1:1 chat you merely OPENED (from search / a profile) but never exchanged a message
        // in stays OUT of the list (standard behavior) until something real happens: a message
        // either way, an unread, a pin, or a draft you typed. Groups always list — creating
        // one is deliberate.
        out = out.filter { (c: Conversation) -> Bool in
            c.isGroup || !c.lastMessageCipher.isEmpty || c.hasUnreadMark(me) || c.isPinned(me)
                || !Drafts.shared.text(c.id).isEmpty
                || AudioRecorder.draftIndex[c.id] != nil   // a parked voice draft keeps its chat listed
                || c.id == live   // ...and so does a call: ringing someone you have never texted
        }                         //   otherwise the "Active call" row has no chat to sit on
        PinnedDropTrace.check(all: all, kept: out, me: me, leaving: leaving)
        out = out.filter { searchMatches($0) }
        if !searching {
            out = out.filter { (c: Conversation) -> Bool in   // Filter: 0 All, 1 Unread, 2 Groups, 3 Channels
                switch chatFilter {
                // Blocked-aware, like the row badge and the tab badge (audit: a silently blocked
                // chat appeared under Unread with no badge and a zero tab count).
                case 1: return !c.isBlockedByMe(me) && c.hasUnreadMark(me)
                case 2: return c.isGroup && !c.isChannel   // channels have their own filter (2026-10-29)
                case 3: return c.isChannel
                default: return true
                }
            }
            // The chosen Plus chat folder (nil for everyone without folders: nothing changes for them).
            if let folder = folderFilter {
                let nowMs = Date().timeIntervalSince1970 * 1000
                out = out.filter { (c: Conversation) -> Bool in folder.contains(c, me: me, nowMs: nowMs) }
            }
        }
        return out.sorted { (a: Conversation, b: Conversation) -> Bool in
            // A call you are ON outranks a pin. It is the one thing in the list that is
            // happening RIGHT NOW, and it goes back to where it was the moment it ends —
            // nothing is written to the conversation, so this costs the order nothing.
            if (a.id == live) != (b.id == live) { return a.id == live }
            if a.isPinned(me) != b.isPinned(me) { return a.isPinned(me) }
            // Both pinned: manual order (higher rank = higher in list).
            if a.isPinned(me) && b.isPinned(me) {
                if a.pinRank(me) != b.pinRank(me) { return a.pinRank(me) > b.pinRank(me) }
                return a.listSortDate(me) > b.listSortDate(me)
            }
            return a.listSortDate(me) > b.listSortDate(me)   // recency (frozen if blocked; a channel's follow time)
        }
    }

    /// The one chat that is on a call right now — 1:1 or group — or nil. Read by the sort above and
    /// by the row, so both agree without either of them knowing how a call is put together.
    /// S3 (perf audit 2026-11-11): the group call's cid through `LiveGroupCallCid`, which changes
    /// only when that one value does. Observing the whole GroupCallService redrew this list (and
    /// re-sorted it) on every member join, mute, camera toggle and toast of a minimised call.
    private var liveCallCid: String? { call.liveConversationId ?? LiveGroupCallCid.shared.cid }


    /// The menu's own filters. ⛔ NONE THAT IS ALREADY A TAB — owner, 2026-11-20: a filter the
    /// person has as a folder (matched by the folder's rule, not its name: see
    /// `ChatFoldersStore.menuFiltersTaken`) is left out while the tabs show, and comes back the
    /// moment that folder is deleted. ONE RULE BETWEEN THE TWO: picking anything here selects the
    /// All Chats tab; picking another tab puts this back to All (`onChange` of `selectedId`). While
    /// a folder tab is chosen nothing here is ticked.
    /// ⛔ THE MENU LISTS EVERY TAB — owner 2026-12-19, with the menu ringed ("when user make a chat
    /// tab, add it here"). Overrides the 2026-11-20 "the menu does not list the folders". While tabs
    /// are in use the Show section IS the tabs, in the bar's order, each with its own icon; picking
    /// one selects it, exactly as a tap on its chip does. Without tabs, the old filters.
    @ViewBuilder private var menuFilterSection: some View {
        // ⛔ NO FOLDER LIST WHILE THE FOLDER BAR IS ON (owner 2026-12-19, the list ringed: "don't
        // show these folders when the Folders bar is active"). The bar under the title already
        // picks them; the menu repeated it.
        if chatFolders.active {
            EmptyView()
        } else {
            menuFilterPicker
        }
    }

    /// The folders as a menu picker. Unused since 2026-12-19 (the bar picks them); kept for the
    /// day the bar is hidden while folders exist.
    @ViewBuilder private var menuFolderPicker: some View {
        if chatFolders.active {
            let pick = Binding<String>(
                get: { chatFolders.selectedId },
                set: { id in
                    chatFilter = 0
                    withTransaction(Transaction(animation: nil)) { chatFolders.select(id) }
                })
            Section("Show") {
                Picker("", selection: pick) {
                    ForEach(chatFolders.folders) { f in
                        Label { Text(f.name) } icon: {
                            if f.icon.system { MenuIcon(system: f.icon.name) } else { MenuIcon(f.icon.name) }
                        }
                        .tag(f.id)
                    }
                }
                .pickerStyle(.inline)
            }
        } else {
            menuFilterPicker
        }
    }

    private var menuFilterPicker: some View {
        let taken = chatFolders.menuFiltersTaken
        let pick = Binding<Int>(
            get: { folderFilterOn ? -1 : chatFilter },
            set: { v in
                // Animated, so the header's "Chats / Unread" title eases in with the rows'
                // cross-fade instead of jumping up in one frame.
                withAnimation(.easeInOut(duration: 0.2)) { chatFilter = v }
                chatFolders.select(ChatFolder.allChats.id)
            })
        return Section("Show") {
            Picker("", selection: pick) {
                Label { Text("All Chats") } icon: { MenuIcon("ic_menu_read") }.tag(0)
                if !taken.contains(1) {
                    Label { Text("Unread") } icon: { MenuIcon("ic_menu_unread") }.tag(1)
                }
                if Flags.groupsEnabled {
                    // The owner's group icon, as on the New group / Group Type rows (2026-10-21).
                    if !taken.contains(2) {
                        Label { Text("Groups") } icon: { MenuIcon("ic_gs_group_type") }.tag(2)
                    }
                    // Channels apart from groups (owner 2026-10-29). No drawing of his yet: the
                    // megaphone the app already uses for a channel.
                    if !taken.contains(3) {
                        Label { Text("Channels") } icon: { MenuIcon(system: "megaphone") }.tag(3)
                    }
                }
            }
            .pickerStyle(.inline)
        }
    }

    /// The Plus chat folder tabs over the list (owner 2026-11-19): only while folders are in use,
    /// hidden while searching, dimmed in Select mode. Everyone else gets nothing here.
    ///
    /// An always-present container, so the search opening and closing animates the tabs' own
    /// transition here and nowhere else (`searchPresented` itself is written plainly: the tab bar
    /// and the list's cards follow it at once, as they always did).
    private var folderBarLayer: some View {
        VStack(spacing: 0) { folderBarContent }
            // The reference app's search transition curve, 0.4 s (0.38, 0.7, 0.125, 1).
            .animation(.timingCurve(0.38, 0.7, 0.125, 1, duration: 0.4), value: searchPresented)
    }

    @ViewBuilder private var folderBarContent: some View {
        if chatFolders.active && !searchPresented {
            ChatFolderBar(folders: chatFolders.folders, selected: chatFolders.selectedId,
                          stats: folderCountMemo.stats(list: repo.conversations, official: officialChannel.listEntry,
                                                       version: repo.listVersion,
                                                       folders: chatFolders.folders, me: me),
                          actions: folderBarActions,
                          // Any tab, All Chats too, clears the menu's filter (see `menuFilterSection`).
                          onSelect: { chatFilter = 0; chatFolders.select($0) },
                          // Drawn under the tabs on its own glass (2026-11-21). Not in Select mode, as the
                          // list's own card (`ChatListTable` drops it there too).
                          card: selecting ? nil : listTopCard)
                .transition(reduceMotion ? AnyTransition.opacity : .move(edge: .top).combined(with: .opacity))
                // No backing of our own (owner 2026-11-20): rows pass behind the one glass capsule
                // under the system scroll edge, as before. The table makes the tabs' room itself
                // (`folderBarInset`).
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    let r = h.rounded()
                    if r > 0, abs(r - folderBarMeasured) > 0.5 { folderBarMeasured = r }
                }
                // Select mode dims the tabs and turns their touches off, instead of hiding them
                // (the reference app's way: no layout jump).
                .opacity(selecting ? 0.5 : 1)
                .allowsHitTesting(!selecting)
        }
    }

    /// A chip's long-press menu (gap G1). Each acts on the chats the folder shows now (archived
    /// ones never show), through the same writes as a chat's own menu.
    private var folderBarActions: ChatFolderBarActions {
        ChatFolderBarActions(
            markRead: { f in
                guard f.kind == .all else { markFolderRead(f); return }
                markAllRead()
                // The chip counts the official channel's row (as the list shows it); markAllRead
                // reads repo.conversations only, so the row is read here as well.
                if let o = officialChannel.listEntry, !o.isBlockedByMe(me), o.hasUnreadMark(me) {
                    Task { await ChatService.resetUnread(o.id) }
                }
            },
            mute: { f, hours in muteFolder(f, hours: hours) },
            unmute: { f in unmuteFolder(f) },
            // Changing a folder is Plus (owner 2026-11-28); without it the tab's Edit Folder opens
            // the Chat Folders page, where order and delete are free.
            edit: { f in path.append(chatFolders.featureOn ? ChatFolderRoute.edit(f) : ChatFolderRoute.manage) },
            manage: { path.append(ChatFolderRoute.manage) })
    }

    /// The chats a folder shows now, by the chat list's own rules (not cleared, not archived, not an
    /// incoming request). The official channel's row is in the list but not in `repo.conversations`,
    /// so it is added here as the list adds it.
    private func folderChats(_ f: ChatFolder) -> [Conversation] {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let all = repo.conversations + [officialChannel.listEntry].compactMap { $0 }
        return all.filter { c in
            !c.isCleared(me) && !c.isArchived(me)
                && MessageRequests.stance(c, myUid: me) != .incoming
                && (Flags.groupsEnabled || !c.isGroup)
                && f.contains(c, me: me, nowMs: nowMs)
        }
    }

    /// Mark All as Read on one folder: Mark All Read's rule (blocked chats skipped, a hand mark
    /// cleared too), limited to the folder's chats.
    private func markFolderRead(_ f: ChatFolder) {
        let ids = folderChats(f).filter { !$0.isBlockedByMe(me) && $0.hasUnreadMark(me) }.map(\.id)
        Task { await withTaskGroup(of: Void.self) { g in for id in ids { g.addTask { await ChatService.resetUnread(id); await ChatService.markRead(id) } } } }
    }

    /// Mute All: the chats not muted yet, for the chosen time. The official channel's mute is a
    /// plain on/off (see the chat menu), so it gets that.
    private func muteFolder(_ f: ChatFolder, hours: Double?) {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let ids = folderChats(f).filter { !$0.isMuted(me, now: nowMs) }.map(\.id)
        let until = ChatService.muteUntil(hours)
        Task {
            await withTaskGroup(of: Void.self) { g in
                for id in ids {
                    g.addTask {
                        if OfficialChannel.isOfficial(id) { _ = await ChatService.setMuted(id, true) }
                        else { _ = await ChatService.setMute(id, until: until) }
                    }
                }
            }
        }
    }

    private func unmuteFolder(_ f: ChatFolder) {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let ids = folderChats(f).filter { $0.isMuted(me, now: nowMs) }.map(\.id)
        Task {
            await withTaskGroup(of: Void.self) { g in
                for id in ids {
                    g.addTask {
                        if OfficialChannel.isOfficial(id) { _ = await ChatService.setMuted(id, false) }
                        else { _ = await ChatService.setMute(id, until: 0) }
                    }
                }
            }
        }
    }

    // ⛔ THE HEADER IS THE REFERENCE APP'S, ITEM FOR ITEM — owner, 2026-09-24. Left: your own
    // 40pt avatar, no glass behind it, opening the one menu. Title: plain "Chats". Right: camera
    // and compose in one capsule. Search: the system's field, hiding on scroll. Nothing else.
    //
    // ⚠️ ONE MENU, NOT THREE DOORS. The standalone Edit pill, the standalone filter button and the
    // title's chevron menu are gone; everything they held is in this menu, in this order: the
    // filter picker, Select Chats, Message Requests, Chat Key, Archive, Mark All Read.
    private var avatarMenu: some View {
        Menu {
            // ⛔ THE TOP BAR'S ONE MENU, ON THE LEFT — owner, 2026-11-09 (Android builds the same):
            // Select Chats (what the old "Edit" pill did), Mark All as Read, then a "Show" section with
            // the filters. The entries that leave the list (requests, Chat Key, Archive) stay at the
            // bottom so none of them loses its only door.
            Button { withAnimation(.smooth(duration: 0.35)) { selecting = true } } label: {
                Label { Text("Select Chats") } icon: { MenuIcon(system: "checkmark.circle") }
            }
            Button { markAllRead() } label: {
                Label { Text("Mark All as Read") } icon: { MenuIcon("ic_read_all") }
            }
            // ⛔ THE THREE FILTERS ARE A `Picker` NOW, AND THAT IS WHAT LETS THEM CARRY ICONS —
            // owner, 2026-09-11: "add icons to All, Unread, Groups… use my custom icons only".
            //
            // ⚠️ THREE HAND-ROLLED `Button`s COULD NOT DO BOTH. Each one drew EITHER a checkmark
            // (when it was the active filter) OR nothing, because a menu row has one leading slot
            // and the tick was using it. Giving the rows icons that way would mean the selected
            // filter silently losing its icon, or losing the tick — one or the other, on whichever
            // row you are looking at. An inline `Picker` is the platform's own answer: the row keeps
            // its icon and the selection is drawn as a trailing tick, which is what every system
            // menu with a chosen option does.
            //
            // ⚠️ ALL TAKES THE READ DRAWING AND UNREAD TAKES THE UNREAD ONE — his pairing, not a
            // choice of mine. Groups takes `person.2.fill`, which is the glyph this app already
            // means "a group" with (New Group in the compose sheet, the My Friends story audience);
            // he has no drawing of his own for it and asked for the one that already fits.
            menuFilterSection
            // ⛔ NO "HIDE TABS / SHOW TABS" ROW — owner 2026-12-03: no one-tap hide. The menu does not
            // list the folders either (owner 2026-11-20); to drop the tabs, delete the folders on the
            // Tabs page.
            // Only while the Archived Chats row is hidden (owner 2026-11-29): the second way back to
            // the archive besides a pull down at the top of the list. Not when nothing is archived:
            // the row would not show anyway.
            if archiveDoorHidden, archiveDoorCanShow {
                Button { archiveDoorHidden = false } label: {
                    Label { Text("Show Archived Chats") } icon: { MenuIcon("ic_archive") }
                }
            }
            // ⛔ NOTHING ELSE — owner 2026-11-24 (both apps): the menu stays minimal. Message Requests,
            // Chat Key and Archive left it. Archive and Message Requests each have their own row at
            // the top of the chat list whenever they hold something; Chat Key lives in Settings >
            // Privacy.
            // Mark All as Read moved to the top, under Select Chats (owner 2026-11-09 spec; it
            // was last here since 2026-09-11).
            // ⛔ NO "ADD STORY" HERE — owner, 2026-09-02, with the entry ringed. Posting a story is
            // the Stories tab's job and that tab now opens with its own add button in the header;
            // this menu belongs to the chat list, and every other thing in it acts on the chat list.
            // The camera bar item (`cameraButton`, 2026-09-24, the reference app's) is that second
            // entry point, and it goes through `composeStory` because that is the one door with the
            // day's-limit check in it, not a second copy of the check.
        } label: {
            // ⛔ A FILTER ICON ON THE RIGHT, BESIDE COMPOSE — owner, 2026-09-25, with the header he
            // wants: "Edit" on the left, filter and compose in one capsule on the right. It was a
            // "…" on the left (and his photo before that, 2026-09-24: "the is no bussnes to
            // aviator here"). Same menu, new door.
            Image(systemName: "line.3.horizontal.decrease")
        }
    }
    // ⛔ EXPLORE IS A ROUND GLASS BUTTON ON THE RIGHT — owner, 2026-11-09. The "Edit" pill on the
    // left is gone (Select Chats lives in the filter menu, which took its place). This opens the
    // same Find Channels page the empty list's button does; the Chats tab is the one way in.
    private var exploreButton: some View {
        // Owner 2026-11-10 "sometimes the tap misses": the whole 44 pt circle takes the tap, not
        // only the glyph's own box.
        Button { showFindChannelsFromEmpty = true } label: {
            Image(systemName: "safari").frame(width: 44, height: 44).contentShape(Circle())
        }
            .accessibilityLabel("Explore")
    }
    // The two right items: the filter menu, then compose at the trailing edge (owner, 2026-09-25;
    // the camera that stood here left the header, stories are posted from the Stories tab). Plain
    // bar images: no tint of their own (the tab root's `.tint(.primary)` already reaches this bar)
    // and no font size forced on them, so the bar draws them at its own glyph size.
    private var composeButton: some View {
        // The pencil's tip juts out top right, so the glyph's box sits the square low and left in
        // the circle; nudged so the square is what is centred (owner 2026-10-26). Up only: measured on
        // his screenshot, x 1.5 put the square 1.5 pt right of centre, so the sideways nudge is gone.
        // The opposite of the fill: white on black, black on white (owner 2026-10-31, one colour).
        Button { showNew = true } label: {
            Image(systemName: "square.and.pencil").foregroundStyle(Color.onFariinAction).offset(y: -1.5)
        }
            // Where the first-chat tip points (owner 2026-10-18).
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).midX } action: { composeMidX = $0 }
    }

    @ToolbarContentBuilder private var homeToolbar: some ToolbarContent {
        if selecting {
            // Selection mode is the reference app's: a system "Cancel" text item on the left, the
            // selected count as the title (the page title while nothing is ticked), no right items.
            // No "Select All" — tap rows to select.
            // ✕ rather than the word — owner, 2026-09-25, the same glyph Calls' select mode uses.
            // The label stays for VoiceOver, which cannot read a glyph.
            ToolbarItem(placement: .topBarLeading) {
                Button { exitSelect() } label: { Image(systemName: "xmark") }
                    .tint(.primary)
                    .accessibilityLabel("Cancel")
            }
            ToolbarItem(placement: .principal) {
                Text(selection.isEmpty ? "Chats" : "\(selection.count) Selected").font(.headline)
            }
            // Native bottom toolbar (like Mail/Photos edit mode) — no custom glass bar.
            ToolbarItemGroup(placement: .bottomBar) {
                // No bulk Mute here — owner, 2026-09-25: "remove the mute button when I select
                // chats". Mute stays on each chat's swipe and long-press menu.
                Button { archiveSelected() } label: {
                    Image("ic_archive").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 22, height: 22)
                }
                    .tint(.primary).disabled(selection.isEmpty)
                    .accessibilityLabel("Archive")
                Spacer()
                Button(readTitle) { markReadTargets() }.tint(.primary).disabled(readTargets.isEmpty)
                Spacer()
                Button(role: .destructive) { showDeleteSelected = true } label: { Image(systemName: "trash") }
                    .disabled(selection.isEmpty)
            }
        } else {
            // ⛔ THE TITLE BECOMES THE CONNECTION — owner, 2026-09-16, with the reference app's header
            // ringed: a small spinner where the title sits, and the word "Connecting".
            //
            // ⚠️ ADDED ONLY WHEN THERE IS SOMETHING TO SAY, and that is what keeps it safe. A
            // `.principal` item REPLACES `navigationTitle`, so one that is always present but
            // sometimes empty would take the Chats title away for the ordinary case. Present only
            // while `label` is non-nil, the normal header is untouched code.
            if let status = connection.state.label {
                ToolbarItem(placement: .principal) { ConnectionTitleLabel(text: status, edges: headerEdges) }
            } else if let filterName = chatFilterName {
                // The filter in use, under the title (owner 2026-10-31): "Chats / Unread".
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Chats").font(.headline)
                        Text(filterName).font(.caption).foregroundStyle(.secondary)
                            .contentTransition(.opacity)   // Unread -> Groups cross-fades
                    }
                    .transition(.opacity)
                    .accessibilityElement(children: .combine)
                }
            }
            // The "…" menu gets the system glass circle (no avatar any more, see `avatarMenu`).
            // `SwipeFade` stands in for the system's own bar-item pop transition: it drops the
            // items to opacity 0 the instant a chat is pushed and brings them back on return.
            // (The deployment target is iOS 26, so there is no pre-26 branch to keep here.)
            // Left: the filter menu's glass circle (owner 2026-11-09, where "Edit" stood).
            ToolbarItem(placement: .topBarLeading) {
                avatarMenu.tint(.primary).modifier(SwipeFade(on: showHeaderIcons))
                    .headerEdge(headerEdges, leading: true)
            }
            // Two buttons, not one shared capsule (owner 2026-10-25): a fixed spacer splits the glass.
            ToolbarItem(placement: .topBarTrailing) {
                exploreButton.tint(.primary).modifier(SwipeFade(on: showHeaderIcons))
                    .headerEdge(headerEdges, leading: false)
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            ToolbarItem(placement: .topBarTrailing) {
                // A filled Fariin-blue circle with a white pen, the screen's main action (owner
                // 2026-10-26: the whole button blue, not just the pen; was a glass circle).
                composeButton.buttonStyle(.glassProminent).tint(Color.fariinAction)
                    .foregroundStyle(Color.onFariinAction)
                    .modifier(SwipeFade(on: showHeaderIcons))
            }
        }
    }

    private func exitSelect() { withAnimation(.smooth(duration: 0.35)) { selecting = false; selection = [] } }

    // System action list for a chat row's context menu (HIG order + SF Symbols).
    /// The long-press menu, as `UIMenuElement`s for the table's `UIContextMenuConfiguration`.
    ///
    /// ⚠️ A STRAIGHT TRANSCRIPTION OF THE OLD SwiftUI CONTEXT MENU (removed, audit L21: it had no
    /// caller left once the row moved to `UIContextMenuConfiguration`). Every rule below still
    /// applies and none of it was re-derived here: `hasUnreadMark` rather than `unread(me) > 0` because a self-marked chat
    /// stores −1 and would otherwise be offered "Unread" forever with no way back; the official
    /// channel's mute is a plain on/off rather than a timer because a "Mute for 1 hour" that never
    /// un-mutes is a label that lies; blocked chats are offered neither.
    ///
    /// ⚠️ THE ICONS ARE THE SAME TWO KINDS THE SwiftUI MENU USED — an `ic_` name is one of our own
    /// drawings, anything else is an SF Symbol — so this reads the identical asset names rather than
    /// substituting system glyphs that are merely close.
    ///
    /// ⛔ AND ALL FIVE GO THROUGH `ChatListIcon` SO THEY COME OUT ONE SIZE — his report, 2026-09-05
    /// off build 733, with the menu screenshotted: Unread / Mute / Pin / Archive / Delete do not
    /// match each other. `UIMenu` does not size the images it is handed, and the two kinds arrive at
    /// wildly different sizes — a symbol is a glyph already rendered at the body text style, our
    /// drawings are authored at 64pt. The full arithmetic, the measured artwork sizes and why the box
    /// is taken off the symbols rather than chosen are all on `ChatListIcon` in `ChatListTable.swift`.
    /// Do not go back to bare `UIImage(systemName:)` / `UIImage(named:)` here, in either direction:
    /// mixing one sized image with one unsized one is the whole of what he circled.
    /// The long-press peek of a chat: the real chat screen in preview mode. Shared by the chat
    /// list and the search page's chat results.
    private func chatPeek(_ conv: Conversation) -> UIViewController {
        // ⛔ THE REAL CHAT, NOT A DRAWING OF IT — owner, 2026-09-27: "the preview is not
        // real; do what the reference app does". Theirs hands the menu its actual
        // conversation screen in a preview mode (read from its source, four passes): same
        // wallpaper, same bubbles, same colour, same ticks, no input bar, no header, nothing
        // marked read. `ChatPeekPreview` redrew the chat with the old SwiftUI bubble, which is
        // why its colours, ticks and spacing never matched. The official channel keeps its
        // own page, as it does when opened.
        let vc: UIViewController = OfficialChannel.isOfficial(conv.id)
            ? UIHostingController(rootView: ChatPeekPreview(cid: conv.id, me: me))
            : UIHostingController(rootView: ThreadView(cid: conv.id, title: conv.displayName(me),
                                                       photoUrl: conv.displayPhoto(me), preview: true))
        vc.view.backgroundColor = .clear
        vc.preferredContentSize = ChatPeekPreview.platterSize
        // ⛔ AND THE CORNERS COME BACK WITH THE BACKGROUND — his report, 2026-09-09, once
        // the wallpaper was showing: "when I long press chat preview corners is going to
        // change". Clearing the view's background is what fixed the picture and is also
        // what squared it off: the platter's rounding is applied to the controller's own
        // backdrop, so once that is transparent there is nothing rounded left and the
        // wallpaper runs to four square corners.
        //
        // The view clips itself instead. `continuous` because every other rounded surface in
        // this app is, and a circular corner beside them reads as the odd one out.
        //
        // ⛔ 33 ON iOS 26, NOT A FLAT 12 — his 2026-09-11 "the preview corners now look
        // custom, please use rounded corners for iOS 26", with the square top corners
        // circled. 12 is the PRE-26 number: `CMContextMenu`'s card already switches 33/12 on
        // the same availability check, so the menu under the preview was drawing a 33pt
        // corner while the preview above it drew 12. On a preview this wide 12 does not read
        // as rounded at all, and beside a 33 it reads as a different design.
        //
        // ⚠️ ONE RULE, TWO SURFACES. Taken from the menu rather than measured off the
        // screenshot, so the card and the thing it hangs off cannot drift apart again — the
        // same reason `StoryAudienceRow.insets` and `StoryPeoplePicker.rowInsets` exist.
        vc.view.clipsToBounds = true
        vc.view.layer.cornerRadius = CMActionsCard.cardCorner
        vc.view.layer.cornerCurve = .continuous
        return vc
    }

    /// `fromSearch`: the menu is on a search result or a top face of the search page. There it has
    /// no "Select": select mode belongs to the chat list hidden under the opaque search page, so it
    /// showed nothing until Cancel, and then the list sat in select mode with the tab bar gone.
    private func chatMenuElements(_ conv: Conversation, fromSearch: Bool = false) -> [UIMenuElement] {
        let nowMs = Date().timeIntervalSince1970 * 1000
        var out: [UIMenuElement] = []

        // ⛔ HIS OWN DRAWING FOR READ — owner, 2026-09-11, with the row circled: "read icon update…
        // don't touch unread icon, only update read icon". It was `envelope.open`, an SF Symbol, and
        // the Unread row beside it has been one of his drawings since it was added. Two rows of one
        // menu in two different hands is the mismatch he keeps photographing.
        //
        // ⚠️ `ic_menu_unread` IS UNTOUCHED, which he asked for in the same breath.
        if !conv.isBlockedByMe(me) && conv.hasUnreadMark(me) {
            out.append(UIAction(title: "Read", image: ChatListIcon.asset("ic_menu_read")) { _ in
                // Full parity with opening the chat: reset MY counter, send read receipts, and drop
                // its delivered notifications + fix the app badge.
                Task { await ChatService.resetUnread(conv.id); await ChatService.markRead(conv.id) }
                NotificationCleaner.clear(cid: conv.id)
            })
        } else {
            out.append(UIAction(title: "Unread", image: ChatListIcon.asset("ic_menu_unread")) { _ in
                Task { await ChatService.markUnread(conv.id) }
            })
        }

        // ⛔ HIS OWN TWO BELLS — owner, 2026-09-11, "mute and unmute icon update", with the Mute row
        // circled and two SVGs attached. They were `bell` / `bell.slash`, SF Symbols.
        //
        // ⚠️ WHICH BELL GOES ON WHICH ROW IS HIS CALL, NOT THE CONVENTION, AND HE WAS ASKED. The
        // drawing he labelled "mute icon" has NO slash and the one he labelled "unmute icon" HAS
        // one — the opposite of what this menu drew before and of what a slash usually means. He was
        // shown that and answered "exactly as I labelled them". So `ic_menu_mute` is the plain bell
        // and `ic_menu_unmute` is the struck one. Do not "fix" this back.
        if OfficialChannel.isOfficial(conv.id) {
            let quiet = conv.isMuted(me, now: nowMs)
            out.append(UIAction(title: quiet ? "Unmute" : "Mute",
                                image: ChatListIcon.asset(quiet ? "ic_menu_unmute" : "ic_menu_mute")) { _ in
                Task { await ChatService.setMuted(conv.id, !quiet) }
            })
        } else {
            var mutes: [UIAction] = []
            if conv.isMuted(me, now: nowMs) {
                mutes.append(UIAction(title: "Unmute") { _ in
                    Task { await ChatService.setMute(conv.id, until: 0) }
                })
            }
            // ⚠️ `Double`, SPELLED OUT. `muteUntil` takes `Double?`, and as separate literal calls
            // the integers inferred to Double on their own. Collected into an array they infer the
            // array's element type FIRST — `(String, Int)` — and the call then has nothing to widen.
            let timed: [(String, Double)] = [("Mute for 1 hour", 1), ("Mute for 8 hours", 8),
                                             ("Mute for 1 week", 168)]
            for (label, hours) in timed {
                mutes.append(UIAction(title: label) { _ in
                    Task { await ChatService.setMute(conv.id, until: ChatService.muteUntil(hours)) }
                })
            }
            mutes.append(UIAction(title: "Mute Always") { _ in
                Task { await ChatService.setMute(conv.id, until: ChatService.muteUntil(nil)) }
            })
            // The submenu's own row, which is the one he circled. Same drawing as the plain Mute
            // above — it is the same action, only with a choice of durations behind it.
            out.append(UIMenu(title: "Mute", image: ChatListIcon.asset("ic_menu_mute"), children: mutes))
        }

        let pinned = conv.isPinned(me)
        out.append(UIAction(title: pinned ? "Unpin" : "Pin",
                            image: pinned ? ChatListIcon.symbol("pin.slash") : ChatListIcon.symbol("pin")) { _ in
            Task { await ChatService.setPinned(conv.id, !pinned) }
        })
        out.append(UIAction(title: "Archive", image: ChatListIcon.asset("ic_archive")) { _ in
            closeIfOpen([conv.id])
            Task { await Self.archive(conv.id) }
        })
        // ⛔ SELECT FROM THE LONG PRESS — owner, 2026-11-09. The long press already opens this menu
        // over the chat's preview, so select mode is one row in it (the Calls page's own "Select"),
        // with this chat ticked, rather than taking the press away from the preview.
        if !fromSearch {
            out.append(UIAction(title: "Select", image: ChatListIcon.symbol("checkmark.circle")) { _ in
                withAnimation(.smooth(duration: 0.35)) { selecting = true; selection = [conv.id] }
            })
        }
        out.append(contentsOf: folderMenuElements(conv))
        // `.destructive` reddens the row itself, which is what `MenuIcon(ink: .systemRed)` was doing
        // by hand on the SwiftUI side. The delete still goes through the app's own alert.
        out.append(UIAction(title: "Delete", image: ChatListIcon.symbol("trash"),
                            attributes: .destructive) { _ in
            pendingDelete = conv
        })
        return out
    }

    /// Plus chat folders on a chat's long-press menu (gaps G2, G3), only while folders may be made:
    /// "Add to Folder", a submenu of the person's folders (All Chats is not one you add to; a tick
    /// on the folders that already take this chat in) ending in "New Folder…"; and inside a folder,
    /// "Remove from This Folder". Everyone without the feature gets nothing here.
    private func folderMenuElements(_ conv: Conversation) -> [UIMenuElement] {
        guard chatFolders.featureOn else { return [] }
        var out: [UIMenuElement] = []
        var picks: [UIMenuElement] = chatFolders.customFolders.map { f in
            UIAction(title: f.name, image: ChatListIcon.asset("ic_tabs"),
                     state: f.covers(conv, me: me) ? .on : .off) { _ in
                chatFolders.add(chat: conv, to: f.id, me: me)
            }
        }
        if chatFolders.canAddFolder {
            let cid = conv.id
            let create = UIAction(title: "New Tab…", image: ChatListIcon.symbol("folder.badge.plus")) { _ in
                // Through `clearCovers`: from a search result the search closes first, so the page
                // is not pushed under it (Back used to land on the search with the tab bar gone).
                // On the plain chat list it still pushes at once.
                clearCovers { path.append(ChatFolderRoute.create(prefill: [cid])) }
            }
            // Its own section under the folders, the way a menu sets its "make one" row apart.
            picks.append(UIMenu(title: "", options: .displayInline, children: [create]))
        }
        if !picks.isEmpty {
            out.append(UIMenu(title: "Add to Tab", image: ChatListIcon.symbol("folder.badge.plus"), children: picks))
        }
        if let current = chatFolders.current, current.kind == .custom, current.covers(conv, me: me) {
            out.append(UIAction(title: "Remove from This Tab", image: ChatListIcon.symbol("folder.badge.minus")) { _ in
                chatFolders.remove(chat: conv, from: current.id, me: me)
            })
        }
        return out
    }

    // Batch ops run the per-chat writes CONCURRENTLY (was sequential = N round-trips in series).
    private func archiveSelected() {
        let ids = selection
        closeIfOpen(ids)
        Task {
            let refused = await withTaskGroup(of: Bool.self, returning: Int.self) { g in
                for id in ids { g.addTask { await ChatService.setArchived(id, true) } }
                var n = 0
                for await ok in g where !ok { n += 1 }
                return n
            }
            if refused > 0 { await Self.archiveRefused(refused) }
        }
        exitSelect()
    }

    /// A refused archive (the server said no) puts the chat straight back in the list. It used to do
    /// that with no word, so the swipe looked like it had simply not worked. Offline the write waits
    /// in Firestore's queue and lands later, so only a real refusal reaches this.
    @MainActor private static func archive(_ cid: String) async {
        let ok = await ChatService.setArchived(cid, true)
        if !ok { archiveRefused(1) }
    }
    @MainActor private static func archiveRefused(_ count: Int) {
        let alert = UIAlertController(title: nil,
                                      message: count > 1 ? "\(count) chats couldn't be archived. Try again."
                                                         : "Couldn't archive this chat. Try again.",
                                      preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .cancel))
        WebLink.topViewController()?.present(alert, animated: true)
    }
    // SELECT MODE'S READ BUTTON, that same messenger's rule (the reference implementation).
    //
    // With NOTHING selected it reads "Read All" and clears every unread chat in the list you are
    // looking at — you do not have to select anything first. The moment one chat is selected it
    // becomes "Read" and touches only the selection. Either way it is DISABLED when there is
    // nothing unread to act on, so the button never offers work it would not do. The old version
    // said "Read All" always, was dead until you selected something, and then quietly acted on the
    // selection only: the label and the behaviour disagreed.
    private var readTitle: String { selection.isEmpty ? "Read All" : "Read" }

    /// The chats the button would actually mark. Empty = nothing to do = disabled.
    /// Already-read chats drop out here, which is what makes "Read" ignore a read chat you picked.
    ///
    /// Skips silently-blocked chats, exactly like the tab badge, Mark All Read and the row menu
    /// (audit): markRead writes lastRead, which flips the blocked person's messages to read ticks
    /// and reveals the activity the block is hiding. Their rows show 0 unread, so nothing on
    /// screen even hints they were included.
    private var readTargets: [String] {
        // Nothing selected -> the whole list as it is currently filtered, which is that same messenger scoping
        // Read All to the rendered list. Selected -> resolve out of the repo, so a chat that the
        // filter stopped showing while you were selecting is still honoured.
        let pool = selection.isEmpty ? visible : repo.conversations.filter { selection.contains($0.id) }
        // hasUnreadMark, so Read All also clears the ones you marked unread BY HAND. `unread()`
        // clamps the -1 sentinel to zero, so those chats were invisible to this filter and survived
        // a "mark everything read" untouched.
        return pool.filter { !$0.isBlockedByMe(me) && $0.hasUnreadMark(me) }.map(\.id)
    }

    private func markReadTargets() {
        let ids = readTargets
        guard !ids.isEmpty else { return }
        for id in ids { NotificationCleaner.clear(cid: id) }   // bug hunt K-75
        Task { await withTaskGroup(of: Void.self) { g in for id in ids { g.addTask { await ChatService.resetUnread(id); await ChatService.markRead(id) } } } }
        exitSelect()
    }
    private func deleteSelected() {
        let ids = selection
        closeIfOpen(ids)
        Task { await ChatService.deleteChats(ids) }
        exitSelect()
    }

    // THE BINDINGS AND THE DIALOG BODY LIVE OUT HERE, not inline in the modifier chain.
    //
    // `body` stopped compiling — "unable to type-check this expression in reasonable time" — and an
    // inline `Binding(get:set:)` is one of the most expensive things you can put in a chain that
    // long, because the compiler has to infer the closure types against every overload of the
    // modifier. Naming them costs nothing at runtime and hands the type-checker the answer.
    //
    // The cascade is worth remembering too: the SECOND error was "cannot find 'call' in scope",
    // pointing at a property declared at the top of this very file. It was not a real missing
    // symbol, it was the compiler giving up on the body and losing track of what was in it.

    /// EVERY dial site, including the profile. It used to read `!$0.fromProfile`, so a refusal raised
    /// from a profile fell through to a bottom sheet instead — see the alert for why that is gone.
    /// `fromProfile` is still carried on the value; nothing reads it any more, and it stays only so
    /// the call sites do not all need editing to drop an argument.
    private var restrictedCalleeAlert: Binding<Bool> {
        Binding(get: { CallService.shared.restrictedCallee != nil },
                set: { if !$0 { CallService.shared.restrictedCallee = nil } })
    }

    private var pendingInvite: Binding<InviteCodeItem?> {
        Binding(get: { Flags.groupsEnabled ? inviteItem : nil },
                set: { inviteItem = $0; if $0 == nil { router.pendingInviteCode = nil } })
    }

    private var pendingAdminInviteSheet: Binding<ShareText?> {
        Binding(get: { adminInviteItem },
                set: { adminInviteItem = $0; if $0 == nil { router.pendingAdminInvite = nil } })
    }

    /// A channel admin invite link (bug hunt K-69): like a group invite, its sheet goes up once the
    /// story, the camera, the new-chat sheet and any other sheet are gone. It did nothing on another
    /// tab or under a sheet, then popped up later out of context.
    private func openPendingAdminInvite() {
        guard let code = router.pendingAdminInvite, adminInviteItem?.id != code else { return }
        showNew = false
        StoryCameraDoor.close()
        StoryDoor.dismiss {
            DispatchQueue.main.async {
                clearCovers {
                    guard router.pendingAdminInvite == code else { return }
                    adminInviteItem = ShareText(id: code)
                }
            }
        }
    }

    /// An invite link asked for its Join sheet: it goes up once the list is uncovered.
    private func openPendingInvite() {
        guard Flags.groupsEnabled, let code = router.pendingInviteCode, inviteItem?.code != code else { return }
        showNew = false
        StoryCameraDoor.close()
        StoryDoor.dismiss {
            DispatchQueue.main.async {
                clearCovers {
                    guard router.pendingInviteCode == code else { return }
                    inviteItem = InviteCodeItem(code: code)
                }
            }
        }
    }

    /// ⛔ NOTHING MAY COVER THE LIST WHEN A DOOR CHANGES `path` (audit N1/N2, 2026-10-23). A path
    /// replaced while a sheet was still sliding away, or under the search page, left a half-pushed
    /// stack: the list on screen, blank toolbar, no tab bar (the 10-12, 10-22 and 10-23 reports).
    /// The profile sheet and the story had their own waits; every other sheet (Join, member card,
    /// Forward, QR, New Group) did not. This waits for, or closes, ANY presented controller over
    /// the app window, then the search, and only then runs `then`.
    private func clearCovers(then: @escaping () -> Void) {
        PresentationGate.whenClear {
            if searchPresented {
                NotificationCenter.default.post(name: ChatSearchOverlay.closeRequest, object: nil)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: then)
            } else {
                then()
            }
        }
    }

    /// THE CHAT LIST, AND EVERYTHING THE SCREEN HAS TO HAND IT.
    ///
    /// ⚠️ A PROPERTY OF ITS OWN FOR THE SAME REASON `loadedChatList` IS ONE: this file's type-checker
    /// budget is a known cost, and twenty-odd closures in one expression is exactly the shape that
    /// produced "unable to type-check this expression in reasonable time" before. The explicit
    /// `return` is part of that — a multi-statement body is not a result builder and is not searched
    /// for overloads the same way.
    ///
    /// ⚠️ EVERY CLOSURE HERE IS A LIFT, NOT A REWRITE. Each one is the body the SwiftUI row or menu
    /// already had, moved rather than re-derived, so the behaviour arguments settled over the last
    /// two weeks are not reopened by this migration.
    /// The keyboard edges the list ignores: all of them while a chat is pushed over it, none on the
    /// list itself. Spelled out as a property to keep the body's type-check cheap.
    private var listKeyboardEdges: Edge.Set { path.isEmpty ? Edge.Set() : Edge.Set.all }

    private var chatListTable: some View {
        let split = chatSections
        // D5 (owner 2026-11-12): read so the table's in-place refresh runs when the phone's own
        // summaries change (the rows lay them over in `ChatListTable.content(for:)`).
        _ = repo.localSummaries.isEmpty
        return ChatListTable(
            pinned: split.pinned,
            unpinned: split.rest,
            // Only while searching. Empty at every other moment, which is what makes the third
            // section vanish without anybody deciding it should.
            people: searchTrimmed.isEmpty ? [] : newPeople,
            me: me,
            dark: dark,
            onOpen: { conv in
                openChat(ChatTarget(id: conv.id, name: conv.displayName(me),
                                    photo: conv.displayPhoto(me)))
            },
            onOpenPerson: { openPerson($0) },
            personRow: { AnyView(newPersonRow($0)) },
            onStoryTap: { conv in
                // The ring has its own tap, which beats the row's. In Select mode it must still
                // mean "tick this row" — opening a story from a list you are selecting in is not
                // what the finger meant.
                if selecting { toggleSelection(conv.id); return }
                if let g = storyRing(conv) { openStoryFromRing(conv, g) }
            },
            storySeen: { storySeen($0) },
            onCall: { $0.id == liveCallCid },
            draft: { Drafts.shared.text($0.id) },
            voiceDraftSecs: { AudioRecorder.draftIndex[$0.id] ?? 0 },
            voiceUnplayed: { PlayedVoice.shared.lastVoiceUnplayed($0, me: me) },
            selecting: selecting,
            selection: $selection,
            onToggleRead: { conv in
                // Same two branches the menu has, and the same reason for the test: `hasUnreadMark`
                // rather than `unread(me) > 0`, because a self-marked chat stores −1 and would
                // otherwise be offered "Unread" for ever with no way back.
                if conv.hasUnreadMark(me) {
                    Task { await ChatService.resetUnread(conv.id); await ChatService.markRead(conv.id) }
                    NotificationCleaner.clear(cid: conv.id)
                } else {
                    Task { await ChatService.markUnread(conv.id) }
                }
            },
            onTogglePin: { conv in
                Task { await ChatService.setPinned(conv.id, !conv.isPinned(me)) }
            },
            onArchive: { conv in closeIfOpen([conv.id]); Task { await Self.archive(conv.id) } },
            // Delete raises the screen's own alert rather than acting — the swipe is the question,
            // not the answer. Mute acts at once (Always); the table only calls it for an unmuted chat.
            onDelete: { pendingDelete = $0 },
            onMute: { conv in Task { await ChatService.setMute(conv.id, until: ChatService.muteUntil(nil)) } },
            menuActions: { chatMenuElements($0) },
            // The peek is the same view the SwiftUI `contextMenu(preview:)` showed, in a hosting
            // controller because that is what `UIContextMenuConfiguration` takes.
            //
            // ⛔ CLEAR BACKGROUND AND AN EXPLICIT CONTENT SIZE — his report, 2026-09-05: "the chat
            // wallpaper is missing, preview looks half drawn". Both halves of that come from the
            // hosting controller rather than from the view inside it, which is why reading
            // `ChatPeekPreview` finds nothing wrong: it draws the wallpaper on its first line.
            //
            //   • A `UIHostingController`'s view takes an OPAQUE system background of its own. The
            //     platter shows that, not the SwiftUI content's, wherever the two do not coincide.
            //   • With no `preferredContentSize`, UIKit sizes the platter by asking the view what it
            //     fits, and then lays the fixed-size SwiftUI content inside whatever it decided. The
            //     picture is sized to the SCREEN's width, so a platter even slightly narrower leaves
            //     the flat background showing down the sides — a preview half drawn, with the
            //     wallpaper apparently missing.
            //
            // Telling it the size the view already committed to makes the two agree.
            peek: { chatPeek($0) },
            // 2026-09-24 fix-all #6: the next page of older chats when the list is scrolled to its
            // end. Only under the All filter with no search: a filtered list's last row is not the
            // end of the window, and paging for it would pull pages the person never sees.
            onReachEnd: {
                guard chatFilter == 0, !folderFilterOn, searchTrimmed.isEmpty else { return }
                repo.loadOlder()
            },
            // 2026-09-24 feature-audit: the loading-older row at the end of the list, for a page
            // asked for by scrolling and for a search or filter fetching the whole list.
            loadingMore: repo.loadingOlder || repo.loadingWholeList,
            chatOpen: !path.isEmpty,
            activity: activityRow,
            onOpenActivity: { if !AppFeature.refused(.activityFeed) { path.append(ActivityRoute.page) } },   // panel switch (owner 2026-12-04)
            // Archive and Message Requests at the top (owner 2026-11-24): their doors since the menu lost them.
            doors: listDoors,
            onOpenDoor: { kind in
                switch kind {
                case .archive:  path.append(ArchiveRoute.archive)
                case .requests: path.append(RequestsRoute.requests)
                }
            },
            archiveDoorHidden: archiveDoorHidden,
            archiveDoorCanShow: archiveDoorCanShow,
            onHideArchiveDoor: { withAnimation { archiveDoorHidden = true } },
            onShowArchiveDoor: { withAnimation { archiveDoorHidden = false } },
            activityPinned: ActivityStore.shared.pinned,
            onToggleActivityPin: { ActivityStore.shared.setPinned(!ActivityStore.shared.pinned) },
            // While the folder tabs show, the card is drawn inside their panel instead (owner
            // 2026-11-20, `ChatFolderBar.card`), so the list has none of its own.
            topCard: chatFolders.active ? nil : listTopCard,
            // The Plus folder tabs over the list (owner 2026-11-20): room for them.
            folderBarHeight: folderBarInset,
            // The rows cross-fade when the folder changes (or a menu filter does).
            listKey: (chatFolders.current?.id ?? "") + "|\(chatFilter)"
        )
    }

    /// The Activity row (owner 2026-11-09): like a chat, there whenever I have any activity. On
    /// All; on Unread only while unread; in a search when "Activity" matches the way a chat's
    /// name does. Not on the Groups or Channels filters.
    private var activityRow: ActivitySummary? {
        guard let s = ActivityStore.shared.rowSummary else { return nil }
        if !searchTrimmed.isEmpty, !ChatSearch.namePrefixMatch(query: chatSearch, name: "Activity") { return nil }
        // A Plus chat folder: only an unread-only folder shows it (while unread), like the Unread filter.
        if let folder = folderFilter { return folder.normalized().unreadOnly && s.unread > 0 ? s : nil }
        switch chatFilter {
        case 0: return s
        case 1: return s.unread > 0 ? s : nil
        default: return nil
        }
    }

    /// THE LOADED CHAT LIST: the table, the empty state over it, and every modifier they need.
    /// Lifted out of `body` because the type-checker gave up on it — "unable to type-check this
    /// expression in reasonable time". `body` was already close to the budget and this is the
    /// heaviest part of it by a wide margin; splitting the value out is the documented fix and
    /// costs nothing at runtime.
    private var loadedChatList: some View {
                        ZStack(alignment: .top) {
                          // Selection is ALWAYS bound (a Set only selects in edit mode, so taps still OPEN
                          // the row when not editing). Swapping the binding nil<->$selection reconfigured
                          // the List and made the edit-mode transition POP; a stable binding lets the
                          // native circles-slide-in + rows-shift-right animate smoothly (withAnimation on
                          // `selecting` at the tap sites drives it).
                          // ⛔ THE LIST IS A `UITableView` NOW — his order, 2026-09-05, after the
                          // pin animation had been reported three times. The note that used to hang
                          // on `.animation(.snappy, value: pinnedKey)` a few lines below said both
                          // what was missing and why it could not be fixed from here: "a row leaving
                          // one `ForEach` for another is a delete and an insert to SwiftUI's diff",
                          // so a pinned chat crossfades where theirs flies. It also said the fix was
                          // this list becoming a table and that it was more than he had asked for.
                          // He has now asked for it.
                          //
                          // ⚠️ EVERY MODIFIER THAT USED TO HANG HERE MOVED, NONE WAS DROPPED:
                          //   `.listStyle(.grouped)`       → `UITableView(style: .grouped)`
                          //   `.scrollContentBackground`   → the table's own clear background
                          //   `.listSectionSpacing(0)`     → `leastNormalMagnitude` headers + footers
                          //   `.animation(_, pinnedKey)`   → `beginUpdates`/`endUpdates` + `moveRow`
                          //   `.animation(_, visible)`     → the same transaction
                          //   `listSettled` + its `.onAppear` grace period → `hasEverApplied`
                          //   `.environment(\.editMode)`   → `setEditing` + multiple-selection-while-editing
                          //   the swipes, the menu, the peek, the headings → the table's delegate
                          //
                          // ⚠️ AND THE TWO `.animation` MODIFIERS HAD TO GO RATHER THAN JUST BECOME
                          // REDUNDANT. A SwiftUI animation wrapped around a representable animates
                          // that representable's own updates — a second clock running on top of the
                          // table's transaction. Two clocks over one rearrangement is exactly the
                          // shape of his report that "the Chats text jumps before the chat card
                          // comes down".
                          chatListTable
                          // ⛔ THE LIST RUNS UNDER THE TAB PILL — owner, 2026-09-11: "also bottom I
                          // see black border", with the Calls page beside it where rows show
                          // through the pill's blur.
                          //
                          // ⚠️ IT WAS NOT A BORDER, IT WAS THE END OF THE TABLE. SwiftUI insets a
                          // representable by the bottom safe area, and the table is pinned to its
                          // own view's edges — so the table simply STOPPED above the home
                          // indicator, and what he ringed is the page's background in the strip
                          // below it, with the floating pill sitting on top of that. A `List` does
                          // not do this because SwiftUI runs its content under the bar itself and
                          // insets only the scrolled content.
                          //
                          // Ignoring the container's bottom edge gives the table the full height,
                          // so the rows are behind the pill and its blur has something to blur.
                          // `contentInset.bottom` (see `ChatListTable`) is what still keeps the
                          // LAST row reachable above the pill, and it is unchanged — this moves the
                          // view's edge, not the scrolling clearance.
                          //
                          // ⛔ AND UNDER THE TOP BAR, THE SAME WAY — owner, 2026-09-25: "top header is
                          // using a hard border, use the Apple soft blur". The same mistake at the
                          // other end: the table started where the bar ended and clipped every row
                          // there, a straight hard line with nothing under the bar for iOS 26's soft
                          // scroll-edge blur to work on. With the top edge ignored the rows run under
                          // the bar; UIKit's automatic `adjustedContentInset.top` (bar + search field)
                          // still keeps the first row clear, exactly as `contentInset.bottom` does
                          // for the last one.
                          .ignoresSafeArea(.container, edges: [.top, .bottom])
                          // ⛔ A CHAT'S KEYBOARD NEVER RESIZES THE LIST UNDER IT — owner, 2026-10-06:
                          // open a chat, open the keyboard, swipe back, and the list underneath was
                          // squeezed to the keyboard's height, then jumped to full height when the
                          // keyboard left. SwiftUI's keyboard avoidance reaches every view in the
                          // stack, the hidden list too. The reference app's list keeps its height
                          // while a chat is over it. With no chat open (search typing) the list
                          // still makes room, so the last results stay reachable above the keys.
                          .ignoresSafeArea(.keyboard, edges: listKeyboardEdges)
                          // ⚠️ THE SECTION SPLIT MOVED INTO `chatListTable`, WHICH TAKES THE TWO
                          // HALVES SEPARATELY. The branch that used to flatten them into one
                          // `ForEach` when either was empty is gone and is not missed: an empty
                          // table section draws no rows and, by their own title rule, no heading —
                          // so the flat case falls out of the section machinery instead of needing
                          // a second code path that had to be kept in step with it.
                          // ⚠️ ONE CORRECTION TO THE NOTE THAT USED TO BE HERE, because the next
                          // person to read it would be misled the same way I was. It said their
                          // `applyRowChanges` inserts and deletes the Pinned and Chats SECTIONS.
                          // It does not. `CLVRenderState.makeSection` returns a Section for BOTH of
                          // them unconditionally — only the TITLE is conditional — so pinning never
                          // inserts or deletes a section at all. Their `insertSections` /
                          // `deleteSections` calls are for the reminders, backup-progress, archive
                          // and filter-footer sections, none of which we have. What actually moves
                          // a pinned row is the `moveRow` across two sections that were both there
                          // all along, and what makes the heading appear is a title changing on a
                          // header that is never reloaded. See `ChatListTable.apply`.
                          // ⛔ NO ARCHIVED ROW IN THE LIST AT ALL — owner, 2026-09-02, with it
                          // ringed: "remove it completely from the chat list; when the user wants
                          // archive he clicks the filter button then Archive, never a row in the
                          // chat list".
                          //
                          // ⚠️ THE DOOR IS THE MENU AND IT ALREADY EXISTS, which is what makes this
                          // a removal rather than a loss: the header menu (`avatarMenu`, the filter
                          // button before 2026-09-24) has carried an Archive entry since it was
                          // written, so archived chats stay one tap away from the same menu that
                          // filters them.
                          //
                          // The history, because this row has been moved four times and each move
                          // had a reason that is now spent: above the chats, then below them on
                          // "exactly like the reference app", then gated behind a pull-to-reveal,
                          // then always-on when he reversed that. He is ending the argument by
                          // taking the row out of the list, and a menu entry cannot drift up and
                          // down a page.
                        // ⚠️ THE GROUPED STYLE AND ITS CHROME ARE THE TABLE'S PROBLEM NOW. Every
                        // number that used to be argued for here — grouped so the headings scroll,
                        // no separators, no system background, no inter-section spacing — is set
                        // once on the `UITableView` itself, which is where their own source sets
                        // it. See the file header of `ChatListTable.swift`.
                        // ⚠️ THE `.animation(.snappy, value: pinnedKey)` THAT WAS HERE IS GONE, AND
                        // ITS OWN CLOSING NOTE PREDICTED THIS COMMIT: "matching that last detail
                        // means this list becoming a `UITableView`, which is a much bigger change
                        // than he has asked for and I am not starting it unasked." He asked on
                        // 2026-09-05. The transaction that animation was standing in for is now the
                        // real one, in `ChatListTable.apply`, and leaving a SwiftUI animation
                        // wrapped around the representable would run a second clock over it.
                        //
                        // The section gap went the same way: it was zeroed here because a `List`
                        // adds its own spacing on top of the header's 14, and a `UITableView` adds
                        // none once every titleless header and footer returns `leastNormalMagnitude`.
                        // THE STUCK GREY ROW, real cause. This List carries a `selection` binding for
                        // multi-select, and every row carries a `.tag`. A NavigationLink row does not only
                        // push - it ALSO sets the List's selection - and SwiftUI does not clear that on the
                        // way back, so the row stays SELECTED, and selected renders as a permanent grey fill.
                        // It is not a press highlight at all, which is why removing the custom press style
                        // did not fix it: the highlight was correct, the selection underneath it was not.
                        // Outside edit mode there is no such thing as a selected chat, so say so.
                        .onChange(of: selection) { _, sel in
                            if !selecting, !sel.isEmpty { selection.removeAll() }
                        }
                        .onChange(of: selecting) { _, on in
                            if !on, !selection.isEmpty { selection.removeAll() }   // leaving edit mode clears it
                        }
                        // ⚠️ THE REST OF THE LIST'S MODIFIERS WENT TO THE TABLE, AND TWO OF THEM
                        // CARRY NUMBERS HE CHOSE, so they are named here rather than left to be
                        // rediscovered: the 28pt bottom clearance that keeps rows out from under the
                        // floating tab bar is the table's own `contentInset.bottom`, and the
                        // selection tick's colour — `Theme.defaultBubble(dark)`, because the app's
                        // `.primary` tint drew a white check on a white disc — is the table's
                        // `tintColor`. The top margin stays 0 for the reason it was set to 0: their
                        // heading's 14pt top margin is the only spacing their list allows above a
                        // section, and anything here is added on top of it.
                        //
                        // `listSettled` and its 0.6s grace period are gone. It existed to stop a
                        // cold launch flying every row in from nowhere; the table answers that with
                        // `hasEverApplied`, which is a fact about whether a first render has
                        // happened rather than a timer hoping it has.

                          // ⛔ THE STORIES ROW LEFT THIS PAGE — his call, 2026-08-30, off two
                          // mockups of the app: stories get a tab of their own
                          // (`StoriesTabView`) and the chat list is chats.
                          //
                          // What went with it is worth knowing, because it was most of the
                          // machinery here. The row was drawn OUTSIDE the List (inside one,
                          // the whole row lifts as ONE cell on a long press instead of each
                          // card lifting on its own — build 147), so it had to be slid by
                          // hand against `chatScrollY`, the List had to carry a top content
                          // margin the exact height of the row, and the row had to fade out
                          // over the last stretch of its slide so its blur and the List's
                          // edge blur were never both visible at once. Three mechanisms to
                          // make one view look like it was part of a list it could not be
                          // part of. On a page of its own it is simply the first thing on
                          // the page, and none of that is ported.
                          //
                          // ⚠️ THE RINGED AVATARS IN THE ROWS ARE NOT THIS AND DID NOT MOVE.
                          // A ring belongs to a conversation; see `openStoryFromRing`.
                        }   // ZStack (stories row scrolling in sync above the list)
                        // Empty state sits BELOW the stories row (which stays visible). "No chats yet"
                        // only when truly unfiltered; a filtered empty result says so instead.
                        .overlay(alignment: .top) {
                            emptyStateLayer
                        }
                        // Get Started and the first-chat tip (owner 2026-10-18), each a property of
                        // its own so this chain stays inside the type-checker's budget.
                        .overlay(alignment: .topTrailing) { firstChatCueLayer }
                        .overlay(alignment: .bottom) { getStartedLayer }
                        .overlay(alignment: .bottom) { leaveUndoBar }
                        // owner 2026-10-19: the cards no longer end at the first chat; an X takes a
                        // card away. Five real chats end them (the reference's own number): by then
                        // the list reaches the panel, which would sit over the chats.
                        .onChange(of: realChatCount >= Self.getStartedChatLimit, initial: true) { _, full in
                            if full { getStarted.finish(me) }
                        }
                        // The pen (or the tip itself) opened New Message: the tip has done its job.
                        .onChange(of: showNew) { _, open in
                            if open { withAnimation(.easeOut(duration: 0.2)) { getStarted.dismissTip(me) } }
                        }
    }

    /// The list's empty states (no chats, no results, a filter or folder with nothing in it, the
    /// load failure), over the list. They fade in and out (0.2 s) with the rows' own cross-fade
    /// instead of appearing at full strength in one frame. Its own property so the list's modifier
    /// chain stays inside the type-checker's budget.
    private var emptyStateLayer: some View {
        // `hasLoaded` too, or the quiet window before the skeleton arms would show
        // "No chats yet" to someone who has chats. An empty list is only news once
        // we have actually heard back.
        // ⚠️ `newPeople` TOO, or a username that matches nobody you chat with
        // draws "No results" straight over the person it just found.
        let shown = visible.isEmpty && newPeople.isEmpty && (repo.hasLoaded || repo.freshAccount)
        return Group {
            if shown {
                // A SEARCH THAT FOUND NOTHING IS NOT AN EMPTY INBOX. Without this
                // branch, typing a name nobody has empties the list and the welcome
                // state below tells someone with two hundred chats that they have
                // none and offers to teach them how to start one.
                // 2026-09-24 feature-audit: NOT EMPTY YET. Older chats are still
                // coming (see `olderChatsPending`). The table's loading row shows;
                // this asks for the next page each time one lands and it is still
                // empty, which is what the All list's scroll trigger cannot do
                // with no row on screen to reach.
                if olderChatsPending, !repo.loadFailed {
                    Color.clear
                        .allowsHitTesting(false)
                        .task(id: repo.conversations.count) { repo.loadOlder() }
                } else if !chatSearch.trimmingCharacters(in: .whitespaces).isEmpty {
                    NoSearchResults(query: chatSearch)
                        .allowsHitTesting(false)
                } else if repo.loadFailed {
                    // 2026-09-24 audit: the listener failed and nothing was cached.
                    // Without this branch someone with chats on the server was shown
                    // the first-run welcome below. Wording reused from the app's
                    // other load-failure states.
                    ContentUnavailableView {
                        Label("Couldn't load your chats. Check your connection and try again.", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("Check your connection and try again.")
                    } actions: {
                        // The fill is the app's tint, white at night, and the system
                        // label is white too: white on white (audit M22).
                        Button("Try Again") { repo.start() }.buttonStyle(.borderedProminent)
                            .tint(Color.fariinAction).foregroundStyle(Color.onFariinAction)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if chatFilter == 0 && !folderFilterOn {
                    // First run: an empty list must TEACH the next step, not dead-end
                    // (big-app pattern) — find people, share your QR, invite friends.
                    // The stories row used to be cleared here as well, and getting
                    // that clearance wrong floated this ~175pt too low whenever
                    // stories were switched off. There is no row on this page now.
                    // + the archive row when it is showing: archive every chat you
                    // have and the list is "empty", so this overlay would otherwise
                    // land on top of the one row still standing (and eat its taps).
                    // ⛔ CENTRED IN THE LIST AREA — owner, 2026-09-11, with the
                    // block and the space under it circled: "make it centre".
                    //
                    // ⚠️ THE OVERLAY IS `alignment: .top`, WHICH IS RIGHT FOR ITS
                    // OTHER TWO BRANCHES AND WRONG FOR THIS ONE. Both of those are
                    // `ContentUnavailableView`, which fills whatever space it is
                    // given and centres its own content — so the alignment never
                    // mattered to them. `emptyWelcome` is a plain `VStack` that
                    // hugs its content, so under a top alignment it parked 24
                    // points below the search field with the rest of the screen
                    // empty beneath it.
                    //
                    // Filling the overlay makes it centre itself the same way the
                    // system view does, rather than changing the overlay's
                    // alignment and moving the other two branches with it.
                    emptyWelcome
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // Per-filter copy — the Groups filter was showing the Unread text.
                    Group {
                        if let folder = folderFilter {
                            // A Plus chat folder with nothing in it right now (owner
                            // 2026-11-20, tabs redesign): one centred line and the way
                            // to change the folder. The tabs above are the way back.
                            VStack(spacing: 20) {
                                Text("No chats in this tab right now.")
                                    .font(.subheadline)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    .multilineTextAlignment(.center)
                                Button("Edit Tab") { path.append(ChatFolderRoute.edit(folder)) }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.fariinAction)
                            }
                            .padding(.horizontal, 32)
                            .padding(.vertical, 40)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        } else if chatFilter == 2 {
                            // The owner's group icon (2026-10-21), as the Groups filter.
                            ContentUnavailableView {
                                Label {
                                    Text("No groups yet")
                                } icon: {
                                    Image("ic_gs_group_type").renderingMode(.template)
                                        .resizable().scaledToFit().frame(width: 52, height: 52)
                                }
                            } description: {
                                Text("Groups you join will appear here.")
                            } actions: {
                                // One next step (owner 2026-10-31).
                                Button("New Group") { showNew = true }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.fariinAction)
                            }
                        } else if chatFilter == 3 {
                            ContentUnavailableView {
                                Label("No channels yet", systemImage: "megaphone")
                            } description: {
                                Text("Channels you follow or run will appear here.")
                            } actions: {
                                Button("Find Channels") { showFindChannelsFromEmpty = true }
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(Color.fariinAction)
                            }
                        } else {
                            ContentUnavailableView("No unread chats", systemImage: "checkmark.circle",
                                                   description: Text("You're all caught up."))
                        }
                    }
                        .padding(.top, 24)
                        // No archive row under a filter (see showsArchivedRow), so
                        // this branch needs no clearance for it. Touchable only where
                        // it has a button (a folder, Groups, Channels).
                        .allowsHitTesting(folderFilterOn || chatFilter == 2 || chatFilter == 3)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: shown)
    }

    // MARK: Get Started (owner 2026-10-18, see GetStartedBanner.swift)

    /// A conversation that is a real chat: a message in it (or a group), not the Fariin channel,
    /// not cleared. Archived ones count, as the reference counts its archived chats. Five end Get
    /// Started for good (owner 2026-10-19 reversed "one"); the tip only shows on an empty list.
    private var realChatCount: Int {
        repo.conversations.filter { c in
            !OfficialChannel.isOfficial(c.id) && !c.isCleared(me)
                && (Flags.groupsEnabled || !c.isGroup)
                && (c.isGroup || !c.lastMessageCipher.isEmpty)
        }.count
    }
    private var hasRealChat: Bool { realChatCount > 0 }
    private static let getStartedChatLimit = 5

    /// The plain chat list with nothing typed, no filter and no selection, after the first answer.
    /// Shows through the first few chats (owner 2026-10-19); see `getStartedChatLimit`.
    private var getStartedContext: Bool {
        (repo.hasLoaded || repo.freshAccount) && !repo.loadFailed && chatFilter == 0 && !folderFilterOn && !selecting
            && chatSearch.trimmingCharacters(in: .whitespaces).isEmpty
            && accountIsNew
            && realChatCount < Self.getStartedChatLimit && !getStarted.isFinished(me)
    }

    /// ⛔ A NEW ACCOUNT ONLY (review 2026-10-18): an empty list is not proof of a new person. A slow
    /// first load (the 3 s safety net marks it loaded with nothing in it), a new phone, or every chat
    /// cleared would show the cards to someone who has used the app for months. Joined in the last
    /// 7 days, and the profile must say so: unknown means no.
    private var accountIsNew: Bool {
        // `createdAt` is not written on every profile (review pass C), so the sign-in record's own
        // creation date (server time) is the fallback.
        guard let joined = profile.me?.joinedAt ?? Auth.auth().currentUser?.metadata.creationDate else { return false }
        return Date().timeIntervalSince(joined) < 7 * 86_400
    }

    /// The card's X: hidden at once, with five seconds to take it back.
    private func hideGetStarted() {
        withAnimation(.smooth(duration: 0.3)) { getStarted.finish(me); getStartedUndo = true }
        getStartedUndoTask?.cancel()
        getStartedUndoTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.3)) { getStartedUndo = false }
        }
    }

    private var getStartedCards: [GetStartedCard] {
        guard getStartedContext, profile.me != nil else { return [] }
        return getStarted.cards(me, hasPhoto: profile.me?.photoUrl?.isEmpty == false,
                                groups: Flags.groupCreateEnabled)
    }

    /// "You left the group. Undo" (owner 2026-10-25), for the 5 s before the leave really runs; and a
    /// failed leave says so, so it is never silent. See `LeaveUndoBar` (LeaveGroupAlert.swift).
    private var leaveUndoBar: some View { LeaveUndoBar(notice: chatFolders.notice) }

    @ViewBuilder private var getStartedLayer: some View {
        let cards = getStartedCards
        // A skipped Backup PIN restore (owner 2026-11-12): the card shows for it on any account,
        // even one whose card was closed before, with Restore leading the row.
        let keyOffer = KeyBackupOffer.shared
        let restore = keyOffer.bar != nil
        let backupLeads = ChatRestoreOffer.shared.leads   // chat backup circles (2026-11-12)
        ZStack(alignment: .bottom) {
            if !cards.isEmpty || restore || !backupLeads.isEmpty {
                GetStartedBanner(cards: cards, onTap: openGetStarted, onRemove: { card in
                    withAnimation(.smooth(duration: 0.3)) { getStarted.remove(card, me) }
                }, onHideAll: {
                    if restore { withAnimation(.smooth(duration: 0.3)) { keyOffer.hideBar() } }
                    if !backupLeads.isEmpty { withAnimation(.smooth(duration: 0.3)) { ChatRestoreOffer.shared.hideAll() } }
                    if !cards.isEmpty { hideGetStarted() }
                },
                onRestore: restore ? { keyOffer.reopen() } : nil,
                onHideRestore: { withAnimation(.smooth(duration: 0.3)) { keyOffer.hideBar() } },
                leads: backupLeads)
                .transition(.opacity.animation(.easeInOut(duration: 0.5)))
            }
            // A stray tap on the X must not lose the card for good (owner 2026-10-19).
            if getStartedUndo {
                Button {
                    getStartedUndoTask?.cancel()
                    withAnimation(.smooth(duration: 0.3)) { getStartedUndo = false; getStarted.reopen(me) }
                } label: {
                    HStack(spacing: 10) {
                        Text("Card hidden").foregroundStyle(.secondary)
                        Text("Undo").fontWeight(.semibold).foregroundStyle(Color.fariinAction)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 18).padding(.vertical, 12)
                    .liquidGlass(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 24)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        // Add Photo goes for good once there is a photo, so it does not come back if it is removed.
        .onChange(of: profile.me?.photoUrl?.isEmpty == false, initial: true) { _, has in
            if has { getStarted.remove(.addPhoto, me) }
        }
    }

    /// The tip shows while the empty welcome does, as theirs shows with their empty inbox.
    @ViewBuilder private var firstChatCueLayer: some View {
        if getStartedContext, visible.isEmpty, newPeople.isEmpty, !olderChatsPending, !getStarted.isTipDismissed(me) {
            FirstChatCue(anchorX: composeMidX) { showNew = true }
                .transition(.opacity)
        }
    }

    private func openGetStarted(_ card: GetStartedCard) {
        switch card {
        case .newGroup: getStartedSheet = .newGroup
        case .inviteFriends: InviteShare.present()
        case .addPhoto: getStartedSheet = .editProfile
        case .chatColor: path.append(GetStartedRoute.chatColor)
        }
    }

    /// The list's own stack, exactly as it always was: the whole screen when narrow, the left-hand
    /// pane when wide.
    private var chatListStack: some View {
        NavigationStack(path: $path) {
            // ⚠️ TYPE-ERASED, AND THAT IS NOT DECORATION. This body is one of the two in the app
            // that the compiler has given up on before ("unable to type-check this expression in
            // reasonable time" — three CI rounds in one day, recorded in the build notes), and adding
            // the archive's destination to the chain was enough to tip it again. AnyView resets the
            // complexity the stack has to solve, exactly the way the messages chain in ThreadView is
            // erased at its own boundary. No behaviour changes; the same views render.
            AnyView(homeStackC)
                .voiceNoteBarSlot()   // under the search field (owner, 2026-09-29)
        }
    }

    /// Narrow: the list's stack and nothing else, which is every iPhone. Wide: two panes, the list's
    /// stack on the left (archive, requests, Explore, public group pages all stay in it) and the
    /// chat on the right.
    @ViewBuilder private var chatsColumns: some View {
        if wide {
            NavigationSplitView(columnVisibility: $splitColumns) {
                chatListStack
            } detail: {
                splitDetail
            }
            // Side by side wherever both fit, an iPad upright included: the list never hides
            // behind the chat. The system's sidebar button can still hide it (`splitColumns`).
            .navigationSplitViewStyle(.balanced)
        } else {
            chatListStack
        }
    }

    /// The right-hand pane: the chosen chat at the root of its own stack (so a profile it opens
    /// pushes inside this pane), remade per chat so no chat inherits another's state. No back
    /// button and the tab bar stays (`inSplitDetail`).
    private var splitDetail: some View {
        NavigationStack {
            if let t = selectedChat {
                splitChat(t)
                    .environment(\.inSplitDetail, true)
                    // A chat that closes itself (a declined request) empties the pane, since there is
                    // nothing under it for `dismiss()` to pop back to. Only for the chat shown here.
                    .environment(\.closeSplitDetail, { id in
                        guard selectedChat?.id == id else { return false }
                        selectedChat = nil
                        return true
                    })
            } else {
                Text("Select a chat")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .id(selectedChat?.id ?? "")
    }

    /// The same two screens the list's `ChatTarget` destination shows.
    @ViewBuilder private func splitChat(_ t: ChatTarget) -> some View {
        if OfficialChannel.isOfficial(t.id) {
            OfficialChatView().id(t.id)
        } else {
            ThreadView(cid: t.id, title: t.name, photoUrl: t.photo)
                .id(t.id)
        }
    }

    /// The columns plus what keeps the open chat on screen across a fold, an unfold or a resize.
    private var chatsRoot: some View {
        chatsColumns
            .onChange(of: wide) { _, isWide in wideChanged(isWide) }
            .onReceive(NotificationCenter.default.publisher(for: OrientationLock.screenOwnerChanged)) { _ in
                guard UIDevice.current.userInterfaceIdiom == .phone else { heldWide = nil; return }
                heldWide = OrientationLock.screenOwnsLandscape ? (heldWide ?? liveWide) : nil
            }
            // The noted push is gone once the stack is shallower than where it landed.
            .onChange(of: path.count) { _, n in
                if let l = lastPushedChat, n < l.depth { lastPushedChat = nil }
            }
            // A chat left from the right-hand pane: the pane empties (narrow, the stack does it).
            .onChange(of: LeaveGroupUndo.shared.hiddenIds) { old, new in
                guard wide, let s = selectedChat, new.subtracting(old).contains(s.id) else { return }
                selectedChat = nil
            }
    }

    /// ⛔ FOLDING KEEPS THE OPEN CHAT ON SCREEN (owner 2026-11-16). Folding (wide → narrow): the
    /// right-hand chat is pushed on the list's stack, on top of whatever page the list was on.
    /// Unfolding (narrow → wide): the chat `openChat` (or a notification) pushed moves to the
    /// right-hand pane, and whatever was pushed over it (a profile) comes off with it; a chat opened
    /// by a door that keeps no note stays where it is. No animation either way: it is the same chat.
    /// The chat view is rebuilt in its new column either way (a different container), so anything
    /// held only in that view's memory (a half-picked attachment) does not survive the turn; the
    /// typed draft is kept by `Drafts`.
    private func wideChanged(_ isWide: Bool) {
        var tx = Transaction()
        tx.disablesAnimations = true
        if isWide {
            // ⛔ THE CHAT MOVES EVEN WITH A PAGE OVER IT (2026-11-17: turning a Plus or Pro Max
            // iPhone sideways with a profile open over the chat left the chat squeezed into the
            // list column). The chat and anything pushed over it come off the list's stack and the
            // chat alone goes to the right-hand pane; the pages over it are the one loss.
            guard let l = lastPushedChat, l.depth >= 1, path.count >= l.depth else { return }
            lastPushedChat = nil
            withTransaction(tx) {
                path.removeLast(path.count - l.depth + 1)
                selectedChat = l.target
            }
        } else {
            guard let s = selectedChat else { return }
            withTransaction(tx) {
                selectedChat = nil
                openChat(s)   // narrow now, so this is the push
            }
        }
    }

    var body: some View {
        chatsRoot
        // Both stores seeded from disk on the SAME line, synchronously, before the first frame.
        // The stories row had a persisted copy all along; it just could not reach the screen in
        // time, because every path to it went through `await load(force:)`. See `seedRowFromDisk`.
        .onAppear {
            repo.start(); StoriesRepository.shared.seedRowFromDisk(); openPendingChat(); openPendingPublicGroup()
            openPendingInvite(); openPendingAdminInvite()
            // The attach grid's recents and their first thumbnails, fetched now rather than when
            // the sheet opens (owner 2026-10-14: blank for seconds after a relaunch). No-op once warm.
            RecentsCache.prewarm()
        }
        .onChange(of: router.pendingChatId) { _, _ in openPendingChat() }
        // A story's "View post": the channel pushed under the story viewer (StoryUnderPush).
        .onChange(of: router.pendingUnderStory) { _, _ in
            StoryUnderPush.take(tab: 2, blocked: searchPresented) { openChat($0) }
        }
        .onChange(of: repo.conversations.count) { _, _ in openPendingChat() }   // retry once chats load
        .onChange(of: router.pendingPublicGroup) { _, _ in openPendingPublicGroup() }
        .onChange(of: router.pendingInviteCode) { _, _ in openPendingInvite() }
        .onChange(of: router.pendingAdminInvite) { _, _ in openPendingAdminInvite() }
    }

    /// A public group's page goes on `path` like a chat: the tab bar hides, Back and the edge swipe
    /// return to the list.
    /// One main-queue turn first, as `openPendingChat` waits, so the tab switch made for the same
    /// intent is on screen before the path changes.
    private func openPendingPublicGroup() {
        guard Flags.groupsEnabled, let t = router.pendingPublicGroup else { return }
        // Everything covering the list goes first, as for a chat (audit N2): the new-chat sheet,
        // the camera, the story, any sheet, the search.
        showNew = false
        StoryCameraDoor.close()
        StoryDoor.dismiss {
            DispatchQueue.main.async {
                clearCovers {
                    guard router.pendingPublicGroup == t else { return }
                    router.pendingPublicGroup = nil
                    path.append(t)
                    chatSearch = ""
                }
            }
        }
    }

    /// SLICE ONE of the chat list's chain. ⚠️ THE CHAIN IS CUT INTO THREE AND EACH JOIN IS AN
    /// `AnyView`, because the whole of it in one expression is what the compiler gives up on
    /// ("unable to type-check this expression in reasonable time", twice tonight, and three CI
    /// rounds in one day before that — it is in the build notes). ThreadView's picker chain is cut
    /// the same way for the same reason. Nothing renders differently; the compiler just gets three
    /// small problems instead of one it cannot finish.
    private var homeStackA: some View {
            Group {
                if !repo.hasLoaded && repo.expectsChats && repo.skeletonArmed {
                    // Shimmer placeholders on a cold load — ONLY for an account that has ever had
                    // chats here. A fresh sign-up skips the fake rows and lands on the real empty
                    // state directly (its chats, if any ever come, still pop in via the listener).
                    ChatListSkeleton()
                } else {
                    // NOTE: the empty state is an OVERLAY inside this ZStack (below), not a separate
                    // branch — a separate branch replaced the whole view incl. the Stories row, so
                    // filtering to Unread with nothing unread made all stories vanish + showed a
                    // wrong "No chats yet". The row now always stays; only the list area goes empty.
                    loadedChatList
                }
            }
            // Plus chat folder chips (owner 2026-11-19): an empty layer for everyone without folders.
            // A scroll-edge BAR on iOS 26 (owner 2026-11-20): the system's soft top edge reaches
            // down under the tabs, so rows fade as they pass the bar AND the tabs, not crisp up to
            // a hard edge above them. The bar is a clear band; the tabs float over it, never inside
            // it (2026-11-21). See `folderTabsEdgeBar`.
            .folderTabsEdgeBar(bandHeight: folderBandHeight) { folderBarLayer }
            .navigationTitle("Chats")
            .navigationBarTitleDisplayMode(.inline)   // one row: avatar · Chats · camera · compose
            // ⛔ THE BAR SAYS WHICH APPEARANCE IT IS IN — owner, 2026-09-28, light mode: Edit, the
            // capsule and the search field drawn dark (white glyphs on pale glass). The profile a chat
            // pushes pins this SAME bar to `.dark` over its photo (`ContactInfoView.barScheme`), and
            // a page that declares nothing does not take it back when it is on top again, so the
            // dark stayed on the chat list after Back. This names the phone's own appearance, which
            // is what "stock" means here; it is not an appearance object and changes nothing in dark
            // mode.
            // ⚠️ 2026-09-28, evening: asked of the PHONE (`PhoneScheme`), not of `scheme`, which is
            // inherited and can be an override; and only while the chat list itself is on top. A
            // bar scheme set here stays in force for pages pushed over it (the same lesson as the
            // profile over All Media), and the filter pages came up dark.
            // ⛔ 2026-09-29, two reports from this one line: the search field's grey went blank for
            // the whole Back swipe and came back only when it ended, and the header's buttons and
            // search field did not change smoothly with light ↔ dark.
            //   · `path.isEmpty` flipped nil → scheme at the END of the swipe (the path empties
            //     only when the pop completes), so the bar re-resolved its scheme right then and
            //     redrew the field. Held through the first push now: the chat on top follows the
            //     phone as well (wallpapered chats are no longer pinned dark, 2e38476f), so it is
            //     the same value underneath and nothing flips when the swipe finishes. Deeper pages
            //     (the profile, which sets its own) still get nil.
            //   · `PhoneScheme.current` is a static read nobody observes, so the bar learnt of a
            //     light ↔ dark switch on some later redraw. `scheme` is this root view's own
            //     environment (nothing above the chat list overrides it) and changes in the same
            //     pass as everything else on screen.
            .toolbarColorScheme(path.count <= 1 ? scheme : nil, for: .navigationBar)
    }

    /// SLICE ONE AND A HALF: the search field and what hangs off it. See homeStackA.
    ///
    /// ⛔ THIS CUT IS ALSO FOR THE PHONE, NOT ONLY THE COMPILER (2026-12-01, build 1290 closed itself
    /// two seconds after opening, "Thread stack size exceeded"). Each modifier wraps the type in one
    /// more layer, and the phone reads that whole nested type name back one layer per call when the
    /// list first draws. Four search modifiers made slice one too deep for the main thread's stack.
    /// An `AnyView` ends the nesting, so keep every slice short: add a new slice, never a long tail.
    private var homeStackA2: some View {
        AnyView(homeStackA)
            // ⛔ THE BAR IS STOCK — owner, 2026-09-24: the header is the reference app's on iOS 26,
            // and theirs sets nothing on the bar. No `toolbarBackground`, no
            // `UINavigationBarAppearance` on this page's item (see `ChatListTableController
            // .reassertNavChrome`, which used to write three), no shadow or tint tweaks. The system
            // draws the glass, the scroll-edge change, the hairline and the title; this page sets
            // the title text, the items and the search field, and registers the table as the bar's
            // content scroll view so the bar can see rows go under it.
            //
            // ⚠️ AT REST THERE IS NOTHING BEHIND THE BAR, AND THAT IS ACCEPTED. On 2026-09-23 the
            // same state was reported as "no blur" and answered with a forced material on all three
            // appearance slots. It is the reference app's own at-rest state: their bar is clear at
            // the top of the list and takes the system blur only as rows scroll under it. Kept on
            // the owner's 2026-09-24 instruction to match them; the 09-11 to 09-23 history of this
            // band (five reports, four overrides) is in the memory notes, not here.
            //
            // ⚠️ THE TITLE IS PLAIN. The 2026-09-09 title menu (Message Requests, Chat Key) is gone
            // with the chevron it drew; both entries live in the avatar menu, `avatarMenu`, which
            // is the one menu this header has, as the reference app's is.
            // ⛔ SEARCH IS BACK ON THE PAGE — his call, 2026-08-30: "settings does not need search at
            // all, calls has one inside so the chat also will be like the one in the call page".
            // The detached search circle in the tab bar is gone with it. It was one control standing
            // in for three different searches depending on which tab you had come from, which is why
            // the shell had to remember where you had been; a page that knows what it searches needs
            // none of that.
            // ⛔ "chats, users, new users" — his word, so the prompt says so. It used to promise
            // only chats, which was accurate before and would be a lie now.
            // ⛔ ONE WORD — owner, 2026-09-05, with the placeholder ringed: "make it search only, no
            // more text". It said "Search chats and people", which was describing the feature rather
            // than labelling the field. What it searches has not changed: chats, and people you have
            // never chatted with, who still arrive under "Other people".
            // ⛔ FOCUSING SEARCH OPENS A PAGE OF ITS OWN — owner, 2026-09-09, with a screenshot of
            // what it did instead: "When I click search button, Chatlist page and search page they
            // are different, because search page has Recent". Ours left the whole chat list — Pinned
            // and Chats headings, every row — sitting under a keyboard. The reference app's field
            // belongs to a `UISearchController` whose results controller is a SEPARATE table put
            // over the inbox the instant the field is focused; `ChatSearchOverlay` is that, in the
            // one place `\.isSearching` can be read.
            //
            // ⚠️ IT GOES BEFORE `.searchable`, WHICH IS THE WHOLE TRICK. The overlay has to be
            // INSIDE the searchable scope to see `\.isSearching` at all, and it covers only the
            // content — the field itself stays where the system draws it.
            //
            // ⚠️ `visible` AND `newPeople` ARE PASSED AS CLOSURES, NOT ARRAYS. Both sort and filter
            // the whole conversation list on every read (see `visible`'s own note); handed as values
            // they would be computed on every pass of this body whether anyone is searching or not.
            // The page calls them only when it actually has results to draw.
            // VoiceOver reads the search page only while it is up, never the list under it (the
            // reference app hides the inbox from accessibility while searching).
            .accessibilityHidden(searchPresented)
            .overlay { chatSearchOverlay }
            // ⛔ APPLE'S FIELD, IN THE TOP BAR, THE SAME CALL STORIES AND CALLS MAKE — owner,
            // 2026-09-26, with a screenshot of the in-list field: "not native, it does not hide when
            // I scroll like the Stories search; make it exactly like that". Defaults only: the field
            // folds into the bar on scroll and comes back at the top, and the system draws the glass
            // and the Cancel button. The 2026-09-25 in-list placeholder, the slide-away bar, the ✕
            // and the frozen insets are gone with it.
            //
            // ⚠️ THE TWO REPORTS THAT DROVE THE 09-25 MOVE ARE BOTH ABOUT THIS LIST BEING A HOSTED
            // `UITableView` (Stories and Calls are SwiftUI lists, which SwiftUI compensates itself):
            // the field folded on Back, and the list moved on Cancel. `ChatListTableController`
            // carries the two answers that existed for them — the reveal on arrival and the footer
            // hold while search opens and closes — and nothing else. If either comes back, the
            // history is in the memory notes; do not add an offset correction (see `ChatListCell`).
            .searchable(text: $chatSearch, prompt: "Search")
            // Names and @usernames, not prose: no autocorrect, no capitals. Return is Search and
            // puts the keyboard away, the results staying as they are (the reference app's field).
            .autocorrectionDisabled(true)
            .textInputAutocapitalization(.never)
            .onSubmit(of: .search) {
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
            // ⚠️ `.task(id:)` RATHER THAN `.onChange`. It cancels the previous lookup when the query
            // moves on, so a slow answer to an abandoned query cannot land after a fast answer to
            // the current one — which is the classic search-race and shows as the wrong person.
            .task(id: searchTrimmed) { await lookUpPeople(searchTrimmed) }
            // 2026-09-24 feature-audit: search text or a filter other than All fetches the whole list.
            .task(id: needsWholeList) { repo.needWholeList("chats", needsWholeList) }
            // 2026-09-25: warm the top chats' saved messages off the main thread, so the first tap
            // on a chat after launch does not read and decode them inside the tap. See `prewarm`.
            .task(id: repo.conversations.prefix(12).map(\.id).joined(separator: ",")) {
                guard !Task.isCancelled else { return }
                let count = ProcessInfo.processInfo.isLowPowerModeEnabled ? 3 : 12
                let top = repo.conversations.prefix(count)
                ThreadMessageCache.shared.prewarm(top.map(\.id))
                // ⛔ CHANNELS TOO (owner 2026-11-28, two screenshots: "when I open a channel the posts
                // appear after it opened"). A channel opens from its own store, not the cache above
                // (ThreadRepository init): memory seeds the first frame, but a store still on disk is
                // read only after the tap, so the push slid in an empty chat. The top channels' stores
                // are read into memory here, off the main thread, as the chats' caches are. Any
                // other channel's store is read when its row appears (ChatListTable `willDisplay`).
                if let uid = AuthService.shared.uid {
                    for c in top where c.isChannel {
                        ChannelHistoryStore.shared.prewarm(uid: uid, cid: c.id, maxInFlight: 3)
                    }
                }
            }
            // 2026-09-27: the wallpaper blur's one-time setup, paid here and not in the first chat.
            .task { WallpaperBlurWarmup.run() }
            // 2026-11-11: Explore's lists fetched a few seconds after the chat list shows, at low
            // priority (at most every 10 minutes), so opening Explore finds them ready. Kept out of
            // cold start's first seconds on purpose.
            .task {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled else { return }
                ExploreCache.warm()
            }
            // 2026-09-25 photo audit: repair my own photo entry in any chat whose copy is missing or
            // older than my profile (a skipped fan-out, a group I was added to). Newer-only.
            .task(id: "\(repo.conversations.count)|\(ProfileStore.shared.me?.photoUrl ?? "")|\(ProfileStore.shared.me?.posterUrl ?? "")") {
                await ProfileStore.shared.healMyMirrors()
                LastAccount.remember()   // 2026-09-25: the saved-account row on Log In
                // Audit 2026-11-26 (A43): this account is alive (a restore drops its entry); any
                // other account's purged leftovers go.
                PendingAccountPurge.sweep(signedIn: AuthService.shared.uid)
                await DeviceSessionKeys.ensureIssued()   // and its one-tap sign-in key
            }
            .toolbar { homeToolbar }
            // Hide the header icons whenever a chat is on the stack (incl. the swipe-back
            // drag); reveal them only when we're fully back at the root list.
            .onChange(of: path.count) {
                showHeaderIcons = path.isEmpty
            }
            // ⛔ LEAVING A GROUP OR CHANNEL LANDS ON THE CHAT LIST IN ONE MOVE (owner 2026-10-29: after
            // Leave on a channel's page he stayed on that page). The chat's own dismiss is ignored by
            // SwiftUI while its info page is pushed on top of it, so the stack is emptied here instead:
            // one pop, chat and info page together. Only a NEW hidden id counts (a reopen removes one).
            // Except a chat opened from Explore (owner 2026-11-11): Explore closes it itself and stays,
            // so the stack is left as it is (Explore on top). Opened anywhere else: the chat list.
            .onChange(of: LeaveGroupUndo.shared.hiddenIds) { old, new in
                // Wide: the left chat is in the right-hand pane, and `chatsRoot` empties that. The
                // list column holds pages (Archive, Requests, Explore), not the chat, so it stays.
                guard !wide else { return }
                let gone = new.subtracting(old)
                guard !gone.isEmpty, !path.isEmpty else { return }
                if let at = exploreAt, path.count == at + 1,
                   let open = ExploreStack.openCid, gone.contains(open) { return }
                path = NavigationPath()
            }
            // Explore popped (Back, tab reselect, a leave elsewhere): forget it.
            .onChange(of: path.count) { _, n in
                if let at = exploreAt, n <= at { exploreAt = nil; ExploreStack.openCid = nil }
            }
            // Add Story opens the CAMERA, full screen (owner 2026-08-03). It was a bottom sheet
            // holding a picker; a camera in a card with the chat list showing behind it is not a
            // camera, and the sheet's own drag-to-dismiss would fight the preview.
            //
            // ⛔ THE COVER IS GONE — owner, 2026-08-24: it came up from the bottom, and a
            // `fullScreenCover` has no other move. The camera is mounted on the tab shell now and
            // arrives from the left on Apple's push metrics, mirrored — `StoryCameraDoor` presents
            // it with a real `UIViewControllerAnimatedTransitioning`, so UIKit owns the animation.
            // Opening is `StoryCameraDoor.open()`, from `composeStory`.
            // ⛔ THE ANSWER ARRIVES BEFORE THE CAMERA DOES (owner, 2026-08-20). Told at Upload
            // instead, a person has already opened the picker, chosen twenty photos, waited for
            // them to resolve and pressed the button — all of it spent on a post the database was
            // always going to refuse. See `composeStory`.
            // ⛔ AT THE TAP, BEFORE THE PICKER (owner, 2026-08-21: "the user must be informed before
            // selecting a photo or video … Show this message immediately when they tap Add Story").
            // His sentence, and no reason given with it: the reason is ours, it changes, and "the
            // server says no" is not something to put in front of somebody who only wants to know
            // whether to keep tapping.
            .alert(AppLimits.storiesOffMessage, isPresented: $storiesOff) {
                Button("OK", role: .cancel) {}
            }
            .alert("That's today's limit", isPresented: $storyLimitReached) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("You've posted \(StoriesService.dailyStoryLimit) stories today. You can post again in \(storyBudget.dailyLimitWaitText).")
            }
            // Ask once when the row appears, so the button already knows the answer when it is
            // pressed. Posting keeps the count moving from there without another read.
            .task { await storyBudget.refreshDailyBudget() }
            // ONE ANSWER, EVERYWHERE, and it is this alert.
            //
            // A profile used to get a bottom sheet with the person's avatar on it while every other
            // dial site got this. The owner asked for the sheet gone: "no bottom sheet should ever be
            // shown". He is right that two presentations for one refusal was the wrong shape — the
            // sheet was a whole screen of furniture to say a sentence, and it made the same tap
            // behave differently depending on which screen you happened to be standing on.
            .alert("Can't Call", isPresented: restrictedCalleeAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("This person restricts who can call them.")
            }
    }

    /// SLICE TWO: the presentations and the two navigation destinations. See homeStackA.
    private var homeStackB: some View {
        AnyView(homeStackA2)
            // Plus chat folders (owner 2026-11-19): this account's folders, once Plus says the
            // feature exists for it (cached on the phone, asked again at most every 5 minutes).
            // owner 2026-11-28: keyed on what the server may do for this account (the tabs no longer
            // wait for it: they come from the phone's copy on the first frame).
            .task(id: chatFolders.syncKey) { chatFolders.refresh() }
            // And on coming back to the app, so a change made on another phone shows sooner (G10).
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                chatFolders.refresh(maxAge: 60)
            }
            // The folder pages, from a chip's menu, the empty folder and a chat's "New Folder…".
            .navigationDestination(for: ChatFolderRoute.self) { r in
                Group {
                    switch r {
                    case .manage: ChatFoldersPage()
                    case .edit(let f): ChatFolderEditor(original: f)
                    case .create(let prefill): ChatFolderEditor(original: nil, prefill: prefill)
                    }
                }
                .barFollowsPhone()
            }
            // A folder tab and a menu filter never both narrow the list: another tab puts the menu
            // back to All, and a menu filter that has just become a tab (a folder with its rule
            // was added) goes back to All as well. See `menuFilterSection`.
            .onChange(of: chatFolders.selectedId) { _, id in
                if id != ChatFolder.allChats.id { chatFilter = 0 }
            }
            .onChange(of: chatFolders.menuFiltersTaken, initial: true) { _, taken in
                if taken.contains(chatFilter) { chatFilter = 0 }
            }
            .sheet(item: $profileGroup, onDismiss: {
                // ⛔ A CHAT ASKED FOR FROM THIS SHEET OPENS ONCE THE SHEET HAS GONE (owner,
                // 2026-10-12, third report: story > profile > the chat button > a page with the
                // big title, the tab bar still up and no messages). `openPendingChat` takes the
                // sheet down and stops; the push happens from HERE, after the dismissal, so the
                // chat is pushed onto a settled stack and gets its own appearance pass.
                if router.pendingChatId != nil { openPendingChat() }
            }) { g in
                NavigationStack {
                    // .story source: no chat underneath → no Search/Wallpaper dead buttons (audit).
                    ContactInfoView(cid: storyCid(g.authorUid), name: g.name, photoUrl: g.photoUrl,
                                    source: .story)
                }
            }
            // ONE destination type for every chat (list taps AND search results),
            // keyed by cid via .id(...) so each conversation gets a fresh ThreadView
            // identity — a new chat can never inherit the previous chat's @State
            // (repo/cid), which was the cross-routing bug.
            // THE ARCHIVE IS A PAGE OF THIS STACK, not a sheet over it (owner 2026-08-13: "make it
            // like a sub page"). It rides the same path as a chat, so the back chevron is the system's
            // and a chat opened from inside the archive lands on top of it — back returns to the
            // archive, which is what both references do and what a sheet could never do.
            // The three pages behind the filter menu name the phone's appearance for their bar
            // (`barFollowsPhone`): owner, 2026-09-28, all three came up with a dark bar in light mode.
            .navigationDestination(for: ArchiveRoute.self) { _ in
                ArchivedChatsView(pushed: true, onOpenChat: { t in openChat(t) },
                                  onChatsGone: { ids in closeIfOpen(ids) })
                    .barFollowsPhone()
            }
            // MESSAGE REQUESTS rides that same path, for the same reason (owner, 2026-09-09). A chat
            // opened from inside it lands ON TOP of it, so Back returns to the requests page instead
            // of dropping you at the chat list — which is what makes it a place in the app rather
            // than a detour, and is the whole argument the archive's note above makes.
            //
            // ⚠️ IT DECLARES NO DESTINATION OF ITS OWN. It is inside this stack, which already
            // answers for `ChatTarget`; the page hands the tap back up here through `onOpenChat`.
            .navigationDestination(for: RequestsRoute.self) { _ in
                MessageRequestsView(onOpenChat: { t in openChat(t) })
                    .barFollowsPhone()
            }
            // Replies and reactions to my comments (owner 2026-11-09). A tap on an item opens its
            // channel on top of this page through the push route (`ActivityStore.open`).
            .navigationDestination(for: ActivityRoute.self) { _ in
                ActivityFeedView()
                    .barFollowsPhone()
            }
            .navigationDestination(for: ChatPinRoute.self) { _ in
                ChatPinPage()
                    .barFollowsPhone()
            }
            .navigationDestination(for: GetStartedRoute.self) { _ in
                ChatColorPage()
                    .barFollowsPhone()
            }
            .navigationDestination(for: ChatTarget.self) { t in
                // The official channel gets its own screen. ThreadView is built around a composer and
                // an encrypted message pipeline, neither of which exists here.
                if OfficialChannel.isOfficial(t.id) {
                    OfficialChatView().id(t.id)
                } else {
                    ThreadView(cid: t.id, title: t.name, photoUrl: t.photo)
                        .id(t.id)
                }
            }
            .task {
                guard DemoMode.storeShotsChannels else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                showFindChannelsFromEmpty = true
            }
            // ⛔ PUSHED, NOT A COVER (owner 2026-11-10: "use slide right, don't use bottom"): the page
            // slides in from the right in the chat list's own stack, with the system Back; a channel
            // opened from it pushes on top, so Back returns to the list.
            .onChange(of: showFindChannelsFromEmpty) { _, on in
                guard on else { return }
                showFindChannelsFromEmpty = false
                exploreAt = path.count
                path.append(DiscoverChannelsView.Route())
            }
            .navigationDestination(for: DiscoverChannelsView.Route.self) { _ in
                DiscoverChannelsView(onOpen: { cid, handle in
                    path.append(PublicGroupTarget(cid: cid, name: handle))
                }, opensInPlace: true, embedded: true)
                // A channel left from Explore shows its Undo here, where it was followed (owner
                // 2026-11-19), not only on the chat list under it. Same bar, same state.
                .overlay(alignment: .bottom) { leaveUndoBar }
            }
            .sheet(isPresented: $showNew) {
                NewChatView(onOpenPublic: { t in
                    // A channel from Find Channels: the same, its page behind the sheet.
                    path.append(t)
                    showNew = false
                }) { t in
                    // Push behind the sheet, then dismiss — no flash back to the list.
                    openChat(t)
                    showNew = false
                }
            }
    }

    /// SLICE THREE: the alerts and the last of the sheets. See homeStackA.
    private var homeStackC: some View {
        AnyView(homeStackB)
            // Native alert (the confirmationDialog rendered as an anchored popover bubble on iOS 26,
            // which read as non-native). A destructive-action confirmation as an alert with a red
            // Delete button is the textbook Apple HIG pattern.
            // A group asks in its own card instead, with its photo (LeaveGroupAlert, owner 2026-10-27).
            .onChange(of: pendingDelete?.id) { _, _ in
                guard let c = pendingDelete, c.isGroup else { return }
                pendingDelete = nil
                LeaveGroupAlertDoor.show(c)
            }
            .alert("Delete this chat?",
                   isPresented: Binding(get: { pendingDelete.map { !$0.isGroup } ?? false },
                                        set: { if !$0 { pendingDelete = nil } })) {
                Button("Delete Chat", role: .destructive) {
                    if let c = pendingDelete { closeIfOpen([c.id]); Task { await ChatService.deleteForMe(c.id) } }
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("This removes the chat from your list. It comes back if you get a new message.")
            }
            // The phone-nearly-full sheet, from the chat list (LowStorage, owner 2026-10-27).
            .onAppear { LowStorage.start() }
            // The list asks for the tab bar itself, from the stack's path (owner 2026-10-21: after
            // leaving a chat the bar came back late). `.automatic` waited for the pop to finish
            // before the pushed page's `.hidden` let go; the path empties as Back starts, so the
            // bar now slides in with the pop.
            // ⚠️ `.automatic` AT THE ROOT, NEVER `.visible` (owner 2026-10-21, same day: a quick
            // Search + Cancel left the tab bar gone and the top buttons empty). Forcing it visible
            // fought the system hiding it for the search field.
            // ⛔ HIDDEN WHILE SEARCH IS UP (owner 2026-11-02, screenshot): the system hides the bar
            // only while the field has the keyboard, so a tap off the field (ChatSearchPage's
            // keyboard dismiss) brought Stories / Calls / Chats / Settings back over the results.
            // The reference apps keep the tabs away until search is closed. `.hidden`, still never
            // `.visible`: when search closes this falls back to `.automatic` (see the note above).
            // ⛔ BUT NOT WHILE A PAGE IS POPPING BACK HERE (owner 2026-12-02, Back swipe: bar late,
            // then a glass pop). During a swipe the path empties only once the swipe is done, so this
            // rule re-hid the bar as the list appeared. `TabBarPop` is up from the start of the pop;
            // the chat's `hidesBottomBarWhenPushed` slides the bar in with the list (TabBarReturnsWithPop).
            .toolbar(selecting || (!path.isEmpty && !TabBarPop.shared.toRoot) || searchPresented ? .hidden : .automatic, for: .tabBar)
            // Second tap on Chats (TabReselect): close the open chat first; on a folder tab, go back
            // to All Chats (owner 2026-11-29), and the same from a menu filter (Unread / Groups /
            // Channels), which narrows the list just as a tab does; on All Chats, scroll to the top.
            .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { note in
                guard (note.object as? Int) == 2 else { return }
                if !path.isEmpty { path = NavigationPath() }
                else if folderFilterOn || chatFilter != 0, !selecting, !searchPresented { chatFilter = 0; chatFolders.select(ChatFolder.allChats.id) }
                else { TabReselect.popOrScrollToTop() }
            }
            // (The archive is PUSHED now — see `archiveRoute` on the navigationDestination above.)
            .sheet(isPresented: $showMyQR) { MyQRView() }
            // Get Started's New Group and Add Photo (owner 2026-10-18).
            .sheet(item: $getStartedSheet) { s in
                switch s {
                case .newGroup:
                    NewGroupView { t in getStartedSheet = nil; openChat(t) }
                case .editProfile:
                    EditProfileView()
                }
            }
            .sheet(item: pendingInvite) { item in
                // owner 2026-10-18: the sheet sizes itself to what it holds (its own detent).
                JoinGroupSheet(code: item.code)
            }
            // A channel admin invite link (2026-10-29): Accept / Decline, or Revoke for its admins.
            // Bug hunt K-69: shown once the list is uncovered (`openPendingAdminInvite`), not at once.
            .sheet(item: pendingAdminInviteSheet) { t in
                AdminInviteSheet(code: t.id)
            }
            // 2026-10-19 groups v2: a public group from global search or a fariin.com/<name> link.
            // Pushed from the right like any page (owner 2026-10-20: it came up from the bottom).
            // ⛔ ON `path`, LIKE A CHAT (owner 2026-10-22: swipe back stuck, tab bar still up). An
            // item destination pushed beside the path while search was still closing; the path stayed
            // empty, so the stack treated the page as the root list. See `openPendingPublicGroup`.
            .navigationDestination(for: PublicGroupTarget.self) { PublicGroupSheet(target: $0, pushed: true) }
            .confirmationDialog("Delete \(selection.count) chat\(selection.count == 1 ? "" : "s")?",
                                isPresented: $showDeleteSelected, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { deleteSelected() }
                Button("Cancel", role: .cancel) {}
            } message: {
                // A group is left, not hidden (owner 2026-11-02), so say so before it happens.
                let n = ChatService.groupsLeftBy(selection)
                if n > 0 { Text(n == 1 ? "You will leave the group you selected." : "You will leave the \(n) groups you selected.") }
            }
    }

    /// ⛔ ONE DOOR TO THE COMPOSER, AND THE DAY'S LIMIT IS CHECKED ON THE WAY THROUGH IT.
    ///
    /// Two places open it — the menu's Add Story and the "+" on the story row — and both went
    /// straight to opening the camera. The refusal then arrived from the database at Upload, after the
    /// picker had been opened, photos chosen and resolved and the button pressed, all of it spent
    /// on a post that was never going to land. He asked for the answer at the tap instead.
    ///
    /// The database is still the enforcement and this is not a second one: `dailyLimitReached` is
    /// false whenever the count is unknown, so nothing here can lock somebody out on its own.
    private func composeStory() {
        // THE FEATURE FIRST, THE ALLOWANCE SECOND. Being told "that is today's limit" when stories
        // are switched off for everybody would be a true sentence about the wrong thing.
        guard AppLimits.shared.storiesEnabled else { storiesOff = true; return }
        if storyBudget.dailyLimitReached {
            storyLimitReached = true
            // The cached count said full — confirm it against the server, so a window that rolled
            // while the app sat open opens the composer on the next tap instead of a day later.
            Task { await storyBudget.refreshDailyBudget() }
        } else {
            // The door, not a cover binding — it presents the camera itself, so nothing needs to be
            // mounted on this screen or on the tab shell for it.
            StoryCameraDoor.open()
        }
    }

    // Open a chat from a notification tap. Stays pending until the chat list loads
    // so we can resolve name/photo, then routes straight to it.
    private func openPendingChat() {
        guard let cid = router.pendingChatId else { return }
        // A Scratch Card open over another chat goes before this one is pushed over it (2026-11-30):
        // it sits on the window, so the pushed chat would come up under it. Unrevealed, nothing kept.
        if let open = ScratchSessionView.openCid, open != cid { ScratchSessionView.dismiss(cid: open) }
        // ⛔ FORWARD / QUOTE ONE-CHAT TAP (owner 2026-11-15): the chat goes on the stack NOW, with no
        // animation, under the picker sheet that is still up, and the sheet is told to slide down a
        // turn later, so it reveals the chat already open. No cover wait: the only cover is that
        // sheet, and it is the one leaving. This stack is not inside the sheet, so the push lands.
        // Only when the picker is the ONE thing over the source chat (review 2026-11-15): a chat
        // on screen, no search, no other sheet or cover (the video viewer) under or over it.
        // Otherwise the sheet closes normally and the old path below waits for the covers.
        if let want = router.pendingChatImmediateCid {
            let thenDismiss = router.takeImmediate()
            if want == cid, router.activeChatId != nil, !searchPresented,
               PresentationGate.onlyOneSheetUp() {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { openPendingChatTarget(cid) }
                DispatchQueue.main.async { thenDismiss?() }
                return
            }
            if want != cid {
                // Another writer (a notification tap) replaced the picker's chat: what was staged
                // for it goes, so it does not turn up later when that chat is opened by hand.
                if router.pendingForward?.cid == want { router.pendingForward = nil }
                if router.pendingQuote?.cid == want { router.pendingQuote = nil }
            }
            thenDismiss?()
        }
        // CLOSE WHATEVER IS COVERING THIS STACK FIRST (audit). The chat is pushed onto the path
        // underneath, so with the Archive sheet, a story cover, the compose sheet or a profile sheet
        // up, a notification tap looked like it did nothing — and the intent is consumed below, so
        // it never healed. This file's own comment already treats "opens somewhere hidden" as the
        // failure to prevent.
        // (No archive sheet to close any more: it is a page of this stack, and the chat is pushed
        // on top of it — see the ArchiveRoute destination.)
        showNew = false
        // The camera is not a cover any more, so a binding cannot take it away — the door does.
        StoryCameraDoor.close()
        // ⛔ THE PROFILE SHEET COMES DOWN FIRST, AND THE PUSH WAITS FOR IT (owner, 2026-10-12,
        // third report of the blank chat with the big title). The 2026-10-11 fix waited for the
        // STORY to leave, but by the time this profile is up the story has already gone (the door
        // opens it in the stage's dismiss completion), so that wait returned at once and the path
        // was rebuilt in the same update as `profileGroup = nil` — a chat pushed under a sheet that
        // was still sliding away, which never got its toolbar preferences or its appearance. The
        // sheet's `onDismiss` (see `homeStackB`) calls back here once it is really gone.
        if profileGroup != nil {
            profileGroup = nil
            return
        }
        // ⛔ AND THE CHAT OPENS ONCE THE STORY HAS GONE (owner, 2026-10-11): on iOS 26 the stage is
        // still leaving a tick after a non-animated dismissal, and a chat pushed under it never got
        // its appearance. The viewer's own profile sheet rides down with the stage. One more turn
        // after that, so the tab switch made for this same id (`tab = 2`, on the shell) is on
        // screen before the path changes under it. When nothing is up this is one hop, as before.
        StoryDoor.dismiss {
            DispatchQueue.main.async { clearCovers { openPendingChatTarget(cid) } }
        }
    }

    private func openPendingChatTarget(_ cid: String) {
        // The intent may have been taken by another path while the story was leaving.
        guard router.pendingChatId == cid else { return }
        // 2026-09-24 audit: a notification for the chat that is ALREADY open (left on screen, then
        // the app went to the background) rebuilt the path to the same chat, remounting it and
        // throwing away its scroll position and composer state. The foreground-banner path already
        // asks this same question (PushManager, `activeChatId`); the covers above still close.
        let push = router.pendingChatPush
        router.pendingChatPush = false
        let replaceTop = router.pendingChatReplaceTop
        router.pendingChatReplaceTop = false
        if cid == router.activeChatId {
            router.pendingChatId = nil
            router.pendingChatName = nil
            router.pendingChatPhoto = nil
            // The open chat starts the recorder itself (bug hunt K-70).
            if router.pendingVoiceNoteCid == cid { NotificationCenter.default.post(name: .voiceNoteStaged, object: nil) }
            // Audit 2026-11-26 (A36): the chat on screen (wide layout, an Activity row for the
            // channel in the right-hand pane) will not appear again to spend what the caller left
            // for it, so it is handed over now, as the alert path does (PushManager, audit X5).
            // The Replies / Quotes sheet: ThreadView reads and clears the intent itself.
            if router.pendingRepliesPost?.cid == cid {
                NotificationCenter.default.post(name: .openPendingReplies, object: nil)
            }
            // The jump to a quoting message, the same one ChannelPostLink uses for an open channel.
            if let o = router.pendingOpenMid, o.cid == cid {
                router.pendingOpenMid = nil
                NotificationCenter.default.post(name: .goToMessage, object: GoToMessage(cid: cid, messageId: o.mid))
            }
            return
        }
        // Navigate even if the conv isn't cached yet (e.g. a brand-new 1:1 opened from a
        // group member sheet) — fall back to the name/photo the caller supplied.
        let conv = repo.conversations.first(where: { $0.id == cid })
        // ⛔ A NAMELESS OPEN OF A PUBLIC CHANNEL I AM NOT IN (owner 2026-11-21: VE3 drew as "Chat"
        // with the placeholder photo, a Follow bar and its posts). The player and voice bars hand over
        // only the id of the chat whose post is playing, and a visitor's song plays from the visitor
        // page, so this built the member's chat for a channel I do not follow. Its visitor page
        // opens instead, at the same post (`pendingMessageId` stays for it).
        let known = conv == nil && !cid.contains("_") ? GroupDirectory.cachedPreview(name: nil, cid: cid) : nil
        let followed = conv == nil ? ChannelFollows.shared.conversations.first(where: { $0.id == cid }) : nil
        if let known, !known.isMember, followed == nil, router.pendingChatName == nil {
            router.pendingChatId = nil
            router.pendingChatPhoto = nil
            router.pendingPublicGroup = PublicGroupTarget(cid: cid, name: nil)
            return
        }
        let name = conv?.displayName(me) ?? router.pendingChatName ?? followed?.title ?? known?.title ?? "Chat"
        let photo = conv?.displayPhoto(me) ?? router.pendingChatPhoto ?? followed?.avatarUrl ?? known?.photoUrl
        if wide {
            // Two panes: the chat goes in the right-hand pane; the list column keeps its pages,
            // except the public group's visitor page that just asked for its chat (Join, Open):
            // that one is done, so it comes off the list column, as narrow swaps it for the chat.
            selectedChat = ChatTarget(id: cid, name: name, photo: photo)
            if replaceTop, !path.isEmpty { path.removeLast() }
        } else if replaceTop, !path.isEmpty {
            // Audit N3: the public group's page is swapped for its chat; the pages under it stay.
            var p = path
            p.removeLast()
            p.append(ChatTarget(id: cid, name: name, photo: photo))
            path = p
        } else if push {
            // Owner, 2026-09-30: swapping the stack put the new chat on screen with no transition.
            // Appending is the system push, so it slides in from the right and Back returns to
            // the chat the card was in.
            path.append(ChatTarget(id: cid, name: name, photo: photo))
        } else {
            var p = NavigationPath()
            p.append(ChatTarget(id: cid, name: name, photo: photo))
            path = p
        }
        // Narrow: the chat now on top is the one an unfold moves to the right-hand pane (`wideChanged`),
        // never an older note whose depth the new stack happens to match. Bookkeeping only.
        if !wide {
            lastPushedChat = PushedChat(target: ChatTarget(id: cid, name: name, photo: photo), depth: path.count)
        }
        router.pendingChatId = nil
        router.pendingChatName = nil
        router.pendingChatPhoto = nil
    }
}

// Archived chats (reached from the avatar menu). Swipe to unarchive.
struct ArchivedChatsView: View {
    /// PUSHED, NOT PRESENTED (owner 2026-08-13, ours beside both references: "make it like a sub
    /// page"). Both of them push the archive onto the chat list's own stack — back chevron top left,
    /// the list sliding in from the right — and a drawer that slides up from the bottom reads as a
    /// detour instead of a place inside the app.
    ///
    /// ⚠️ WHEN PUSHED IT MUST NOT BUILD ITS OWN NavigationStack, and it must not declare a
    /// `navigationDestination` for ChatTarget either: it is INSIDE the chat list's stack, which
    /// already has one, and two registrations for the same type in one stack is a fight over who
    /// answers. So a pushed archive hands the tap up to its parent instead.
    var pushed = false
    var onOpenChat: ((ChatTarget) -> Void)? = nil
    /// Chats this page removed from the list (deleted, left), so a wide window's right-hand pane can
    /// let go of one it shows. Nil everywhere narrow-only.
    var onChatsGone: (([String]) -> Void)? = nil
    /// ⚠️ SPELLED OUT, because the synthesised one cannot be called from here. Every other stored
    /// property below is `private`, so the memberwise initializer is synthesised private too — and
    /// `private` reaches this type and its own extensions, NOT the view next door that presents it,
    /// even in the same file. Without this, `ArchivedChatsView(pushed:)` resolves to the no-argument
    /// init and the compiler says the call takes no arguments.
    init(pushed: Bool = false, onOpenChat: ((ChatTarget) -> Void)? = nil,
         onChatsGone: (([String]) -> Void)? = nil) {
        self.pushed = pushed
        self.onOpenChat = onOpenChat
        self.onChatsGone = onChatsGone
    }
    private var repo = ConversationsRepository.shared
    private var storiesRepo = StoriesRepository.shared   // archived (hidden) stories appear at the top
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var path = NavigationPath()
    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var showDeleteSelected = false
    @State private var pendingDelete: Conversation?     // one chat, from the swipe or the row menu
    @State private var prefsTick = 0              // re-render after Unhide
    /// Open Profile, from a story card's long press. The same sheet the chat list puts behind that
    /// action, so one menu entry does not mean two different things on two screens.
    @State private var profileGroup: StoryGroup?
    /// The strip floats over the list and travels with it — see the ZStack in `content`. Its own
    /// pair, not the chat list's: a different strip, a different height, a different List.
    /// The long press's ramp, read by the archive cards so a held one squeezes and dims. Shared, and
    /// harmless where it is not read — see `StoryPressVisual`.
    @ObservedObject private var pressVisual = StoryPressVisual.shared
    @State private var archiveScrollY: CGFloat = 0
    @State private var archiveStripHeight: CGFloat = 0
    /// What is typed in the bar at the bottom of the page. Empty = every archived chat.
    @State private var archiveQuery = ""

    private var me: String { AuthService.shared.uid ?? "" }
    /// D5 (owner 2026-11-12): a private chat's row with the phone's own preview, time and unread.
    private func shownRow(_ c: Conversation) -> Conversation { repo.shown(c, me: me) }
    private var dark: Bool { scheme == .dark }
    /// ⛔ EMPTY ON PURPOSE (owner, 2026-10-11: "archive page never add hidden stories"). Hidden
    /// people's stories live in the Stories tab's Hidden Stories list now, which is also where they
    /// are unhidden. Kept as an empty list so the strip and everything keyed to it stand down.
    private var archivedStories: [StoryGroup] { [] }
    /// ⛔ FROM THE PAGE'S OWN WIDTH ON A WIDE WINDOW. There this page sits in the list column, a
    /// third of the window or less, and four cards sized off the whole window ran off its edge.
    /// Narrow (every iPhone) reads the window exactly as before, measured width or not.
    private var storyCardW: CGFloat {
        let w = (wideLayout && pageWidth > 0) ? pageWidth : AppWindow.bounds.width
        return (w - 24 - 30) / 4
    }
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// The same test as `ChatsView.wide`: this page is in the list column only then.
    private var wideLayout: Bool { hSizeClass == .regular && Flags.splitViewEnabled }
    /// This page's width, measured; read only while `wideLayout`.
    @State private var pageWidth: CGFloat = 0

    /// The archived row's long-press menu. Deliberately short: this is a drawer you visit to take
    /// something OUT of, so the actions are the ones that belong to that, and every one of them is
    /// real. It does not reuse the chat page's `chatMenu` because half of that menu (Archive, Pin)
    /// makes no sense on a chat that is already archived.
    @ViewBuilder private func archivedMenu(_ conv: Conversation) -> some View {
        Button { Task { await ChatService.setArchived(conv.id, false) } } label: {
            Label { Text("Unarchive") } icon: { MenuIcon("ic_archive", ink: .label) }
        }
        if conv.hasUnreadMark(me) {
            Button {
                Task { await ChatService.resetUnread(conv.id); await ChatService.markRead(conv.id) }
            } label: {
                Label { Text("Read") } icon: { MenuIcon("ic_menu_unread", ink: .label) }
            }
        } else {
            Button { Task { await ChatService.markUnread(conv.id) } } label: {
                Label { Text("Unread") } icon: { MenuIcon("ic_menu_unread", ink: .label) }
            }
        }
        // Through the same confirmation the swipe uses, and the same one the chat list has always
        // had. This one deleted on the spot, which made the archive the only place in the app where
        // a chat could go with one tap and no question.
        Button(role: .destructive) { pendingDelete = conv } label: {
            Label { Text("Delete") } icon: { MenuIcon(system: "trash.fill", ink: .systemRed) }
        }
    }

    /// ⛔ THE SEARCH IS THE SYSTEM'S OWN BOTTOM BAR (owner 2026-11-29: "use safe area ... system
    /// positioned UI"). It was our glass pill laid over the list by hand, with chats showing through
    /// it. Now `.searchable` with the search item in the bottom toolbar, as the member picker and the
    /// people list already do: iOS places it above the home bar, gives it its own edge blur, and moves
    /// it up with the keyboard.
    /// A search that found nothing has to say so. Without this the page just empties, which reads as
    /// the archive having been cleared rather than as a query matching no one.
    @ViewBuilder private var archiveNoResults: some View {
        if archived.isEmpty, !archiveQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            Text("No chats found.")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .padding(.top, archiveStripHeight + 40)
                .frame(maxWidth: .infinity, alignment: .center)
        }
    }

    /// Is the story strip on screen at all — asked in two places (the strip itself and the top
    /// content margin that makes room for it), so it is one answer rather than two that can drift.
    private var archiveStripShowing: Bool {
        !archivedStories.isEmpty && archiveQuery.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// The story strip, floating over the list and travelling with it.
    ///
    /// ⛔ LIFTED OUT OF `content` FOR THE TYPE-CHECKER, which gave up on that expression the moment
    /// this was inlined into it ("unable to type-check this expression in reasonable time"). This
    /// file's budget is a known cost and the documented answer is to split values out; it costs
    /// nothing at runtime. The same reason `loadedChatList` exists.
    @ViewBuilder private var archivedStripOverlay: some View {
        // ⛔ THE STRIP GOES WHILE SEARCHING (his order): a search on this page is a question about
        // CHATS, and leaving a row of story cards above the answer is the same clutter the chat
        // list's own filters already refuse. `archiveQuery` empty = not searching.
        if archiveStripShowing {
            VStack(spacing: 0) {
                archivedStoriesRow
                // ⚠️ TEMPORARY — comes out with `StoryPressDebug.on`. See the note above it.
                StoryPressDebugReadout()
            }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { archiveStripHeight = $0 }
            // Travels with the content. Negative, because a list scrolled DOWN has a positive
            // offset and the strip has to move UP by the same amount.
            .offset(y: -archiveScrollY)
        }
    }

    // Horizontal cards of hidden people; tap to view, long-press to Unhide.
    private var archivedStoriesRow: some View {
        // ⛔ A SCROLL VIEW WE OWN, NOT ONE THE PRESS HAS TO GO LOOKING FOR (his order, 2026-08-21:
        // "make the archive stories row use the same UIKit"). This was a SwiftUI `ScrollView` with
        // `StoryRowLongPress` hung off it as a `.background`, which had to CLIMB to find the scroller
        // and install a recogniser on whatever it found. Four reports, three fixes, all of them
        // patches on that climb. See `ArchiveStripScroller` for the whole account.
        //
        // ⚠️ THE CARDS BELOW ARE UNTOUCHED. Only the scroller changed hands.
        ArchiveStripScroller(target: archivedMenuTarget,
                             onTap: openArchivedStory,
                             // The card, its label, and the strip's own vertical padding — the same
                             // numbers the card's frame two dozen lines down is built from.
                             height: storyCardW * 1.46 + 6 + 16 + 20) {
            HStack(alignment: .top, spacing: 10) {
                // KEYED ON `authorUid`, THE SAME THING THE `.id()` BELOW SETS, and that mismatch is
                // his "long press the first story and it opens the second".
                //
                // `ForEach` was keying on `StoryGroup.id` while the row then re-declared its identity
                // as `authorUid`. Two different answers to "which view is this", so when SwiftUI
                // rebuilt the row it could hand a card's context menu to the neighbour it thought was
                // the same view. One key, declared once, and there is nothing left to disagree.
                ForEach(archivedStories, id: \.authorUid) { g in
                    // ⛔ NO BUTTON. THE TAP IS A RECOGNISER ON THE STRIP NOW (owner 2026-08-22, third
                    // time asking: "use the real one, the one the main chat list uses").
                    //
                    // A SwiftUI Button is backed by a gesture recogniser that BEGINS ON TOUCH-DOWN to
                    // drive its pressed state, and a recogniser that begins cancels the exclusive ones
                    // analysing the same touches — so the strip's long press was killed at touch-down
                    // and never reached its threshold. Four fixes shipped against that and every one
                    // left the Button in place.
                    //
                    // The chat list's cards are UIKit controls, which take input by touch DELIVERY
                    // rather than through a recogniser, so nothing competes with its press and it has
                    // never failed. Removing the Button is that same property. The tap now lives
                    // beside the press on the scroll view and is resolved by the same point lookup,
                    // so the two cannot disagree about which card was meant.
                    Group {
                        VStack(spacing: 6) {
                            ZStack(alignment: .bottomLeading) {
                                StoryImage(url: g.stories.last?.previewUrl ?? "")
                                    .frame(width: storyCardW, height: storyCardW * 1.46)
                                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))   // match home cards
                                AvatarView(name: g.name, photoUrl: g.photoUrl, size: 32)
                                    .overlay(StoryRingView(seen: StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt), lineWidth: 2)   // watermark: match the stories row
                                        .frame(width: 37, height: 37))
                                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                                    .padding(8)
                            }
                            Text(g.name.isEmpty ? "User" : g.name)
                                .font(.system(size: 12)).lineLimit(1).frame(width: storyCardW)
                        }
                    }
                    // ⛔ THE LONG-PRESS RAMP. WITHOUT THESE TWO LINES THE PRESS HAS NO ANIMATION AT ALL.
                    //
                    // His report the moment the press itself started working: "now long press is
                    // working but there's no animation". There never was one here. The chat list's
                    // cards are UIKit `UIControl`s, so they get `isHighlighted` on touch-down for
                    // free and the row springs them to 0.92 from it; these are plain SwiftUI views,
                    // which have no pressed state of their own at all — the press drives this one.
                    //
                    // 0.92 on a 0.28/0.7 spring, which is the CHAT ROW'S dip and not the reference
                    // app's ramp — his order after seeing the two side by side. The same row on two
                    // screens has to press the same way; see `StoryPressVisual.fingerDown`.
                    //
                    // No `.animation` modifier on purpose: the spring lives in that setter, so the
                    // press and the release cannot drift apart from each other here.
                    .scaleEffect(pressVisual.squeezedKey == MediaOpenRects.key(.storyRow, "arch-\(g.id)")
                                 ? StoryPressVisual.dipScale : 1)
                    // The flight's source. Same 24 the card is actually drawn with, so the story
                    // lands as a CARD here rather than the circle a ringed avatar gets — the shape
                    // is read from this number and nowhere else.
                    .modifier(MediaRectReporter(id: "arch-\(g.id)", scope: .storyRow, cornerRadius: 24))
                    // NO `.contextMenu` HERE ANY MORE (his 2026-08-08: "in archive page story when i
                    // long press is using native plz use my custom longpress"). Apple's menu did not
                    // lift this card, it rebuilt a second one from a `preview:` closure — the same
                    // thing the stories row was moved off in `4d1e02f`. The press below lifts the
                    // card's own pixels into the app's menu, so the two screens now feel the same.
                    // No `.id()` here any more: the ForEach above keys on `authorUid`, so the identity
                    // is already stable. Declaring it twice was the whole problem.
                }
            }
            // ONE recogniser for the whole strip, never one per card: a recogniser that lives on a
            // card has to be hit-testable, and then the card's own Button never sees the tap. It is
            // installed by `ArchiveStripScroller` on the scroll view it owns — the `.background`
            // that used to sit here is gone with the climb it depended on.
            .padding(.horizontal, 12).padding(.vertical, 10)
        }
    }

    /// Which archived card is under the finger, and what its menu says. The rectangles come from the
    /// same registry the story flight flies to, so the lift and the flight cannot disagree about
    /// where a card is — the rule the stories row's own `menuTarget` is built on.
    ///
    /// THE PICTURE ALONE IS LIFTED. The reported rect here covers the whole button, name included,
    /// because that is what the flight was given; but the card is rounded and the name is not, so
    /// cutting the pair under one 24pt radius would round the label's bottom. The card's height is
    /// known exactly (`storyCardW * 1.46`, the frame two lines up from the reporter), so the strip
    /// that is lifted is the top of that rect and nothing else.
    /// Opening one by tap, resolved from the SAME rectangles the long press asks about.
    ///
    /// ⚠️ ONE LOOKUP FOR BOTH GESTURES, which is the point of doing it here rather than leaving a
    /// Button on the card. The press already answers "which card is under this finger" through
    /// `MediaOpenRects`; asking the same registry for the tap means a press and a tap can never
    /// disagree about which story was meant — the mismatch that produced "long press the first story
    /// and it opens the second" when two different things each had their own opinion.
    private func openArchivedStory(at p: CGPoint) {
        for g in archivedStories {
            let key = MediaOpenRects.key(.storyRow, "arch-\(g.id)")
            guard let r = MediaOpenRects.liveRect(key), r.contains(p) else { continue }
            // Archived stories are a drawer of ONE person each — no paging out of the card you
            // tapped into somebody else's, which the row does and this must not.
            StoryDoor.open(g, from: "arch-\(g.id)", deliveredToMe: true,
                           onClosed: { prefsTick += 1 })
            return
        }
    }

    /// The 1:1 conversation id for a person, built the way the chat list builds it: both uids
    /// sorted, joined. A story card knows an author, not a chat.
    private func storyCid(_ other: String) -> String {
        // A group's ring (owner 2026-10-23) opens the group chat itself.
        if other.hasPrefix(StoryGroup.groupKeyPrefix) { return String(other.dropFirst(StoryGroup.groupKeyPrefix.count)) }
        return [me, other].sorted().joined(separator: "_")
    }

    /// Send Message, from a story card's long press. Routed exactly like an archived chat ROW is:
    /// handed up to the parent stack when this page is pushed, onto our own path when it is not.
    /// Anything else would push a chat onto a stack that is not the one on screen.
    private func openStoryChat(_ g: StoryGroup) {
        let t = ChatTarget(id: storyCid(g.authorUid), name: g.name, photo: g.photoUrl)
        if let onOpenChat { onOpenChat(t) } else { path.append(t) }
    }

    private func archivedMenuTarget(at p: CGPoint) -> StoryMenuTarget? {
        for g in archivedStories {
            let key = MediaOpenRects.key(.storyRow, "arch-\(g.id)")
            guard let r = MediaOpenRects.liveRect(key), r.contains(p) else { continue }
            // THE HIT USES THE MODEL RECT, THE LIFT USES THE DRAWN ONE — the same split the chat
            // list's `menuTarget` makes, and for the same reason: a card mid-press-dip has already
            // committed 0.92 to the model while its pixels are still nearer 0.96, so a window crop
            // taken at the model rectangle lifts a magnified card (his 2026-08-09 zoom report). The
            // finger test stays on `liveRect`, which is what the flight flies to.
            let drawn = MediaOpenRects.drawnRect(key) ?? r
            // ⚠️ THE CARD'S HEIGHT IS READ OFF THE DRAWN WIDTH, NEVER OFF `storyCardW` (owner
            // 2026-08-22: the white border round a long-pressed archive card). `storyCardW * 1.46`
            // is the card at REST, but `drawn` is the card mid-press-dip — so the clamp was ~8%
            // taller than the thing on screen, and the strip it photographed below the card was
            // archive-page background, which is near-white in light mode. Under the image view's own
            // 24pt corner mask that came out as an outline.
            //
            // The button is exactly one card wide, so `drawn.width` carries whatever the dip is
            // currently worth and `× 1.46` turns it into that same card's height. Self-correcting
            // mid-spring, where any fixed factor would only be right at one instant.
            let cardRect = CGRect(x: drawn.minX, y: drawn.minY, width: drawn.width,
                                  height: min(drawn.height, drawn.width * 1.46))
            // ⛔ THE STORIES ROW'S OWN MENU, ONE SWAPPED LINE (owner 2026-08-25: "why is it
            // different, use the long press like it does the regular time"). It held Unhide alone,
            // so pressing a card here answered a different question than pressing the same person's
            // card on the home row — and Send Message and Open Profile, the two that have nothing to
            // do with hiding, were missing for no reason. Only the last entry differs, because a
            // card that is already hidden has nothing to hide. Keep the order: the destructive-ish
            // one stays at the bottom on both screens.
            // A group's ring (owner 2026-10-23) has no profile to view.
            return StoryMenuTarget(key: key, rect: cardRect, actions: [
                CMAction(title: "Send Message", icon: "message") { openStoryChat(g) },
            ] + (g.groupConvId != nil ? [] : [
                CMAction(title: "View Profile", icon: "person.crop.circle") { profileGroup = g },
            ]) + [
                CMAction(title: "Unhide Story", icon: "tray.and.arrow.up") {
                    StoryPrefs.toggleHidden(g.authorUid)
                    prefsTick += 1
                },
            ])
        }
        return nil
    }

    private var hasAnyArchived: Bool {
        repo.conversations.contains { $0.isArchived(me) && !$0.isCleared(me) && (Flags.groupsEnabled || !$0.isGroup) }
    }
    private var archived: [Conversation] {
        // The official channel can be archived like any other chat, so it has to be findable here or
        // archiving it would look like deleting it.
        let all = (repo.conversations + [OfficialChannelStore.shared.listEntry].compactMap { $0 })
            .filter { $0.isArchived(me) && !$0.isCleared(me) }
            .filter { Flags.groupsEnabled || !$0.isGroup }
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
        let q = archiveQuery.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.displayName(me).lowercased().contains(q) }
    }

    var body: some View {
        // Pushed: no stack of its own, and no ChatTarget destination — the parent owns both. See the
        // note on `pushed`.
        if pushed { measuredContent } else { NavigationStack(path: $path) { measuredContent } }
    }

    /// `content` plus its width, which `storyCardW` reads on a wide window.
    private var measuredContent: some View {
        content
            // Written only while wide, so a narrow page never re-renders for it.
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in
                if wideLayout { pageWidth = w }
            }
    }

    private var content: some View {
            Group {
                if !hasAnyArchived && archivedStories.isEmpty && repo.loadingWholeList {
                    // 2026-09-24 feature-audit: older chats are still arriving and may hold archived
                    // ones; "Nothing archived" is only true once they have.
                    // Chat rows on their way, as the chat list shows them (owner 2026-10-31).
                    ChatListSkeleton()
                } else if !hasAnyArchived && archivedStories.isEmpty {
                    // ⛔ THE MESSAGE REQUESTS EMPTY PAGE'S TYPE — owner 2026-10-16: "just update the
                    // font size, exactly like the message requests page". Title 17 semibold, line 15
                    // secondary (MessageRequestsView `emptyLine`); the archive icon stays as it was.
                    VStack(spacing: 10) {
                        Image(systemName: "archivebox")
                            .font(.system(size: 40))
                            .foregroundStyle(.secondary)
                            .padding(.bottom, 4)
                        Text("Nothing archived")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("Chats you archive and stories you hide will show here.")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    // ⛔ THE STRIP FLOATS OVER THE LIST AND MOVES WITH IT (his 2026-08-21: "when i
                    // scroll up archive chats is entering under story, story never moving").
                    //
                    // It was a VStack, so the strip was a SIBLING of the List: pinned, while the
                    // chats scrolled underneath it and disappeared behind it. This is the same
                    // arrangement the main chat list has used since its own stories row landed — a
                    // ZStack, a top content margin the height of the strip so the first chat starts
                    // below it, and the strip offset by the negative scroll so it travels with the
                    // content and leaves the top of the screen with it.
                    //
                    // ⚠️ IT STAYS OUTSIDE THE LIST. Inside one, a long press lifts the WHOLE CELL as
                    // a single preview and every card in the strip rises together — the note above
                    // the main row has said so since build 147. The offset is what makes an outside
                    // view behave like an inside one.
                    ZStack(alignment: .top) {
                        // THE STORIES ROW SITS OUTSIDE THE LIST, exactly as it does on the main
                        // chat page, and for the reason written there since build 147: inside a
                        // List a long press lifts the WHOLE CELL as one preview, so every card in
                        // the row rises together and the menu belongs to the row rather than to the
                        // story you pressed. That is what he is seeing. Out here each card carries
                        // its own menu, and `.id(authorUid)` keeps that menu bound to its person.
                        List(selection: $selection) {   // stable binding (Set selects only in edit mode) -> smooth edit transition
                            ForEach(archived) { conv in
                                // ⛔ THE CHAT LIST'S OWN SHAPE, NOT A SECOND ONE (owner 2026-08-22,
                                // third report: "a tap only highlights it, I have to tap again", and
                                // "only sometimes, not all the time").
                                //
                                // This row used to carry the select branch INSIDE the button, which
                                // is the arrangement `chatListRow` was deliberately moved away from
                                // and its note explains why: SwiftUI disables a Button in a List's
                                // edit mode, so a row that routes selection through its own button
                                // is routing it through the one thing that has been switched off.
                                // The chat list keeps the button permanently and lays a tap-catcher
                                // over it instead, so one structure serves both modes and the row's
                                // identity never changes underneath a finger — which is exactly the
                                // "sometimes" in his report: an intermittent fault is a race, and
                                // the race is a press whose button is rebuilt mid-touch.
                                //
                                // Same three lines, same order, same reasons. If this ever needs
                                // changing again, change `chatListRow` and copy it here — or better,
                                // make them one function.
                                Button {
                                    let t = ChatTarget(id: conv.id, name: conv.displayName(me),
                                                       photo: conv.displayPhoto(me))
                                    if let onOpenChat { onOpenChat(t) } else { path.append(t) }
                                } label: {
                                    ChatRow(conv: shownRow(conv), me: me, dark: dark,
                                            draft: Drafts.shared.text(conv.id),
                                            voiceDraftSecs: AudioRecorder.draftIndex[conv.id] ?? 0,
                                            voiceUnplayed: PlayedVoice.shared.lastVoiceUnplayed(conv, me: me))
                                        // ⛔ THE OTHER TWO LINES FROM `chatListRowLabel`, AND THEY ARE WHAT
                                        // MADE THIS ROW OPEN ONLY WHERE THE TEXT IS (owner 2026-08-25,
                                        // screenshot: the empty band between the preview and the date was
                                        // dead to a finger). A Button's target is its label's shape, and a
                                        // bare ChatRow is only as wide as its content, so half the row was
                                        // never in it. The chat list has carried both lines all along.
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())   // whole row tappable (incl. empty space)
                                }
                                .buttonStyle(.plain)
                                .allowsHitTesting(!selecting)
                                .overlay {
                                    if selecting {
                                        Color.clear.contentShape(Rectangle())
                                            .onTapGesture { toggleTick(conv.id, in: $selection) }
                                    }
                                }
                                .moveDisabled(true)
                                .tag(conv.id)
                                .listRowInsets(EdgeInsets())
                                .listRowSeparator(.hidden)
                                // Native swipe platter (grey) — no white listRowBackground override
                                // that painted over the row content on swipe.
                                //
                                // Unarchive stays FIRST, which is both the outermost button and the
                                // one a full swipe fires: taking something out is what this drawer is
                                // for, and it is what the reference app puts under the same finger.
                                // Delete was menu-only, so the one action people reach for by swiping
                                // on every other list was missing here (owner 2026-08-13).
                                .swipeActions(edge: .trailing) {
                                    Button { Task { await ChatService.setArchived(conv.id, false) } } label: {
                                        Label("Unarchive", systemImage: "tray.and.arrow.up")
                                    }.tint(.indigo)
                                    // `.tint(.red)`, not left to `role: .destructive`. The role only
                                    // colours a swipe action while the app has not tinted itself,
                                    // and this one tints `.primary` app-wide — so the button took
                                    // WHITE at night and drew a white glyph on it (owner 2026-08-16,
                                    // screenshot: an empty white pill beside a purple Unarchive).
                                    // The chat list's own Delete already forces red for this reason.
                                    Button(role: .destructive) { pendingDelete = conv } label: {
                                        Label { Text("Delete") } icon: { MenuIcon(system: "trash.fill") }
                                    }
                                    .tint(.red)
                                }
                                // THERE WAS NO LONG-PRESS MENU HERE AT ALL, and that is both of his
                                // reports about this list. The chat page has carried one since it was
                                // built; this list only ever had swipe actions, so a long press had
                                // nothing to open — AND nothing to hand the press to. A List row with
                                // no menu keeps the press highlight it lit on touch-down, which is the
                                // grey that never went away. Giving the row a menu takes the gesture
                                // and takes the highlight with it.
                                // AND THE SAME PEEK THE CHAT LIST HAS (his question, 2026-08-14: does
                                // the archive not have the preview?). It did not — menu only, while
                                // the chat list showed the conversation's real last messages above
                                // it. Same card, same builder; an archived chat is still a chat and
                                // the whole point of the peek is reading it without opening it.
                                .contextMenu {
                                    archivedMenu(conv)
                                } preview: {
                                    ChatPeekPreview(cid: conv.id, me: me)
                                }
                            }
                            // 2026-09-24 fix-all #6: the chat list is a window of the newest chats
                            // now, so an archived chat older than it arrives with the next page. A
                            // spinner at the end asks for pages while it is on screen; `.task(id:)`
                            // asks again each time a page lands and it is still showing.
                            // 2026-09-24 feature-audit: the paging itself is the repository's now
                            // (`needWholeList("archive")` below, one page per server answer, capped),
                            // so this row is only the loading state. It used to page only once the
                            // spinner scrolled into view, and never when the page opened empty.
                            if repo.loadingWholeList {
                                HStack { Spacer(); ProgressView(); Spacer() }
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                            }
                        }
                        .listStyle(.plain)
                        // ⛔ THE GREY THAT SURVIVES A ROUND TRIP (owner 2026-08-22: "I click a chat,
                        // open it, press back, and the highlight is still there").
                        //
                        // The row's Button pushes the chat — but the tap ALSO sets this List's
                        // selection, and SwiftUI does not clear that on the way back. The row is then
                        // genuinely SELECTED, and selected renders as a permanent grey fill. It is not
                        // a press highlight at all, which is why it outlives the press.
                        //
                        // Outside edit mode there is no such thing as a selected chat, so say so.
                        // These are the chat list's own two handlers, verbatim, added there for this
                        // exact report and never copied here — the same gap as the row structure was.
                        .onChange(of: selection) { _, sel in
                            if !selecting, !sel.isEmpty { selection.removeAll() }
                        }
                        .onChange(of: selecting) { _, on in
                            if !on, !selection.isEmpty { selection.removeAll() }   // leaving edit mode clears it
                        }
                        .environment(\.editMode, .constant(selecting ? .active : .inactive))
                        // The selection tick, same as the calls list. See the note there.
                        .tint(Theme.defaultBubble(dark))
                        // Room for the strip, so the first chat starts under it rather than behind
                        // it. The height is measured rather than guessed — the card is sized off the
                        // screen width and the label under it wraps.
                        // ⚠️ THE SAME CONDITION THE STRIP ITSELF USES. Searching hides the strip, so
                        // reserving its height would leave a band of nothing above the results.
                        .contentMargins(.top, archiveStripShowing ? archiveStripHeight : 0,
                                        for: .scrollContent)
                        .onScrollGeometryChange(for: CGFloat.self,
                                                of: { $0.contentOffset.y + $0.contentInsets.top },
                                                action: { _, y in archiveScrollY = y })

                        archiveNoResults
                        archivedStripOverlay
                    }
                }
            }
            .navigationTitle("Archived")
            .navigationBarTitleDisplayMode(.inline)
            // The system's bottom search bar (see the note above `archiveNoResults`). Not while
            // SELECTING, which owns the bottom of the screen, and not on an empty archive.
            .searchable(text: $archiveQuery, prompt: "Search")
            .toolbar {
                if !selecting && hasAnyArchived {
                    DefaultToolbarItem(kind: .search, placement: .bottomBar)
                }
            }
            // 2026-09-24 feature-audit: the archive needs every chat, not the newest page of them.
            .onAppear { repo.needWholeList("archive", true) }
            .onDisappear { repo.needWholeList("archive", false) }
            // THE TAB BAR HAS NO BUSINESS HERE (owner 2026-08-19, screenshot). The archive is a
            // PUSHED page of the chats stack, so it inherited the shell's tab bar and the floating
            // Chats/Calls/Settings pill sat under a sub page. Every other pushed page in the app
            // already hides it (ThreadView, ContactInfoView). Only when pushed: presented as a
            // sheet this view lives outside the TabView and there is nothing to hide.
            .toolbar(pushed ? .hidden : .automatic, for: .tabBar)
            // NO SEARCH BAR (his call, 2026-08-13, first thing he caught on 571). It has been here
            // since June and neither reference has one: the archive is the short list you put things
            // in on purpose, and a permanent search field over a handful of rows is furniture. The
            // app's own search tab still finds these chats — archiving hides a chat from the list,
            // it does not hide it from search.
            // ⚠️ ONLY WHEN THIS VIEW OWNS THE STACK. Pushed, the chat list's stack already answers
            // for ChatTarget, and a second registration for the same type in one stack is two views
            // claiming the same destination.
            .navigationDestination(for: ChatTarget.self) { t in
                if pushed {
                    EmptyView()
                } else if OfficialChannel.isOfficial(t.id) {
                    OfficialChatView().id(t.id)
                } else {
                    ThreadView(cid: t.id, title: t.name, photoUrl: t.photo).id(t.id)
                }
            }
            // (No story cover here any more: the archived card opens through `StoryDoor`, which is
            // the same presentation, the same flight and the same drag-down close as every other
            // door in the app. See the Button above.)
            // ⛔ ONE WAY OUT OF SELECT MODE, NOT TWO (his screenshot: the chevron and the ✕ side by
            // side). The ✕ is added as a leading item while selecting, but the system back button is
            // still there underneath it, so both drew — and they do different things: one leaves the
            // mode, the other leaves the page with a selection still made. Same line the media
            // gallery already carries for the same reason.
            .navigationBarBackButtonHidden(selecting)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { exitSelect() } label: { Image(systemName: "xmark") }.tint(.primary)
                    }
                    ToolbarItem(placement: .principal) {
                        Text(selection.isEmpty ? "Select Chats" : "\(selection.count) Selected").font(.headline)
                    }
                    // Native bottom toolbar, same as the main chat list selection mode.
                    ToolbarItemGroup(placement: .bottomBar) {
                        // ⛔ OUR OWN ICON, THE ONE THE CHAT LIST ALREADY USES (his order, 2026-08-21).
                        // It was `tray.and.arrow.up`, an Apple symbol, sitting in the same position as
                        // the chat list's `ic_archive` and drawn in a different hand — two bottom bars
                        // that do the opposite halves of one action, looking like two different apps.
                        // Same asset, same 22pt, same template rendering as the chat list's.
                        // ⛔ NO BULK MUTE HERE — owner 2026-10-16, circled on the Archived page:
                        // "remove that button". (It was added 2026-09-24 fix-all #57; the main chat
                        // list's bar keeps its own.) This page's copy of the menu is deleted with it.
                        Button { unarchiveSelected() } label: {
                            Image("ic_archive").renderingMode(.template).resizable().scaledToFit()
                                .frame(width: 22, height: 22)
                        }
                            .tint(.primary).disabled(selection.isEmpty)
                            .accessibilityLabel("Unarchive")
                        Spacer()
                        Button(readTitle) { markReadTargets() }.tint(.primary).disabled(readTargets.isEmpty)
                        Spacer()
                        Button(role: .destructive) { showDeleteSelected = true } label: { Image(systemName: "trash") }
                            .disabled(selection.isEmpty)
                    }
                } else {
                    // Select is named outright here rather than hidden behind a "…" — see
                    // `archiveSelectButton`. Done stays exactly where it was.
                    if hasAnyArchived {
                        ToolbarItem(placement: .topBarTrailing) { archiveSelectButton }
                    }
                    // Pushed, the back chevron is the way out and a Done beside it is a second one.
                    if !pushed {
                        ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                    }
                }
            }
            .confirmationDialog("Delete \(selection.count) chat\(selection.count == 1 ? "" : "s")?",
                                isPresented: $showDeleteSelected, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { deleteSelected() }
                Button("Cancel", role: .cancel) {}
            } message: {
                // A group is left, not hidden (owner 2026-11-02), so say so before it happens.
                let n = ChatService.groupsLeftBy(selection)
                if n > 0 { Text(n == 1 ? "You will leave the group you selected." : "You will leave the \(n) groups you selected.") }
            }
            // Word for word the chat list's own delete alert — one question, asked the same way
            // wherever a chat can go.
            // A group asks in its own card instead, with its photo (LeaveGroupAlert, owner 2026-10-27).
            .onChange(of: pendingDelete?.id) { _, _ in
                guard let c = pendingDelete, c.isGroup else { return }
                pendingDelete = nil
                LeaveGroupAlertDoor.show(c)
            }
            .alert("Delete this chat?",
                   isPresented: Binding(get: { pendingDelete.map { !$0.isGroup } ?? false },
                                        set: { if !$0 { pendingDelete = nil } })) {
                Button("Delete Chat", role: .destructive) {
                    if let c = pendingDelete { onChatsGone?([c.id]); Task { await ChatService.deleteForMe(c.id) } }
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: {
                Text("This removes the chat from your list. It comes back if you get a new message.")
            }
            // Open Profile, from the story card's menu. `.story` source, same as the chat list's:
            // there is no chat under this sheet, so Search and Wallpaper would be dead buttons.
            .sheet(item: $profileGroup) { g in
                NavigationStack {
                    ContactInfoView(cid: storyCid(g.authorUid), name: g.name, photoUrl: g.photoUrl,
                                    source: .story)
                }
            }
            .onAppear { repo.start() }
    }

    /// ⛔ A "SELECT" BUTTON, NOT A "…" MENU, AND THE MENU IS GONE ENTIRELY.
    ///
    /// His question, 2026-08-21, and it answers itself: "why is there a 3-dot button now when the
    /// only option inside it is Select?" A disclosure control exists to hold a CHOICE. Archive
    /// settings and How does it work were removed from here earlier the same day (both circled by
    /// him), which left one entry behind a control whose entire job is to say there are several —
    /// so every tap cost a menu, an animation and a second tap to reach the one thing it could do.
    ///
    /// Named outright now. The label is the action, one tap performs it, and the note that used to
    /// stand here about never shipping an EMPTY "…" is moot: there is no menu left to be empty.
    ///
    /// Still gated on `hasAnyArchived` at the call site, for the reason that gate has always had —
    /// nothing to select in an empty archive — but now the gate hides a button that would be dead
    /// rather than one that would open onto nothing.
    private var archiveSelectButton: some View {
        Button {
            withAnimation(.smooth(duration: 0.35)) { selecting = true }
        } label: {
            Text("Select")
        }
        .tint(.primary)
    }

    private func exitSelect() { withAnimation(.smooth(duration: 0.35)) { selecting = false; selection = [] } }
    private func unarchiveSelected() {
        let ids = selection
        Task { for id in ids { await ChatService.setArchived(id, false) } }
        exitSelect()
    }
    // Identical rule to the main chat list's Read button — see the long note on `readTargets`
    // there. "Read All" here means every unread chat in the ARCHIVE, which is the list this
    // screen renders; that same messenger scopes Read All the same way, to the rendered list.
    private var readTitle: String { selection.isEmpty ? "Read All" : "Read" }

    private var readTargets: [String] {
        let pool = selection.isEmpty ? archived : repo.conversations.filter { selection.contains($0.id) }
        // Same blocked exclusion as the main list's version (audit) — the archived list can hold
        // silently blocked chats too, and markRead there leaks read receipts just the same.
        // hasUnreadMark, so Read All also clears the ones you marked unread BY HAND. `unread()`
        // clamps the -1 sentinel to zero, so those chats were invisible to this filter and survived
        // a "mark everything read" untouched.
        return pool.filter { !$0.isBlockedByMe(me) && $0.hasUnreadMark(me) }.map(\.id)
    }

    private func markReadTargets() {
        let ids = readTargets
        guard !ids.isEmpty else { return }
        for id in ids { NotificationCleaner.clear(cid: id) }   // bug hunt K-75
        Task { await withTaskGroup(of: Void.self) { g in for id in ids { g.addTask { await ChatService.resetUnread(id); await ChatService.markRead(id) } } } }
        exitSelect()
    }
    private func deleteSelected() {
        let ids = selection
        onChatsGone?(Array(ids))
        Task { await ChatService.deleteChats(ids) }
        exitSelect()
    }
}

// Grey press highlight while a chat row is held (before the context menu lifts it).
// Drives the stories-row overlay: the sentinel reports its top (scroll offset), the row reports its height.
private struct StoryHeaderOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
private struct StoryRowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}


// (`RowStoryAnchor` is gone with the zoom it fed. The ringed avatar registers itself with
// `MediaOpenRects` instead — see the ChatRow avatar — which is what the flight actually reads.)

// Adds a high-priority tap ONLY when the avatar has a story, so it opens the story instead of the
// chat; otherwise the row's normal open-chat tap is untouched.
private struct StoryAvatarTap: ViewModifier {
    let active: Bool
    let action: () -> Void
    func body(content: Content) -> some View {
        // ONE STRUCTURE, ALWAYS. This used to be `if active { content.gesture } else { content }`,
        // which gives an avatar WITH a story a different view tree from one without. Structure is
        // identity to SwiftUI, so when Select mode slid the checkbox in and indented every row, a
        // ringed avatar was rebuilt rather than moved — it snapped to its new place while the plain
        // ones slid, which is exactly the row that stood out of line in his screenshot.
        //
        // `including:` carries the same meaning without the branch: `.subviews` leaves the
        // recogniser present but unreachable, so a story-less avatar still passes its taps through
        // to the row. Same fix, and same reason, as the view-once bubble's double tap.
        content.highPriorityGesture(TapGesture().onEnded(action),
                                    including: active ? .all : .subviews)
    }
}

/// The timer badge on a chat's photo while disappearing messages are on. The ring is the list's own
/// background, so it reads as a notch in the photo in both appearances; the fill is one step up from
/// the background in dark (the reference's dark grey disc) and white in light.
struct DisappearingAvatarBadge: View {
    static let side: CGFloat = 20   // 24 → 22 → 20, owner 2026-09-29: "a little smaller" (twice)
    /// How far the badge hangs past the photo's circle at the lower right (the call site's offset).
    static let overhang: CGFloat = 5

    var body: some View {
        // ⛔ owner, 2026-09-29, on 803: "light mode: white badge, black icon; dark mode: white icon",
        // and "the icon a bit bigger". Then, with the reference beside ours: "make it exactly like
        // this, don't change my icon" — the badge hangs past the photo's edge, and in dark mode the
        // ⛔ AND THE DISC IS THE PAGE — owner, 2026-09-29, a second reference side by side: the disc is
        // the list's own background (black at night, white by day), so the badge reads as a notch
        // cut out of the photo with the grey clock in it. Not the dark grey tried in `98b0f323`.
        // Icon and its grey unchanged.
        // ⛔ LIQUID GLASS (owner 2026-10-28, "make that badge liquid glass"): the disc is real glass
        // over the photo now, not a notch in the page's colour. Same size, same grey clock.
        Image(systemName: "timer")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color(uiColor: .systemGray))   // grey again in both modes (owner, 2026-09-29)
            .frame(width: Self.side + 4, height: Self.side + 4)
            .liquidGlass(Circle())
            .accessibilityLabel("Disappearing messages on")
    }
}

struct ChatRow: View, Equatable {
    let conv: Conversation
    let me: String
    let dark: Bool
    var onCall: Bool = false        // a call with this chat is running right now → green "Active call" line
    var storySeen: [Bool] = []      // per-segment seen flags for this person's stories ([] = no active story)
    var onStoryTap: (() -> Void)? = nil   // tap the ringed avatar → open their story (not the chat)
    var draft: String = ""          // unsent composer text (local-only) → "Draft:" preview
    var voiceDraftSecs: Double = 0  // parked voice recording (local-only) → "Draft: 🎤 0:05" preview
    var voiceUnplayed: Bool = false // newest incoming voice note not played yet → accent mic

    /// ⛔ THE RINGED AVATAR'S TWO NUMBERS, AND THEY MOVE TOGETHER — owner, 2026-09-11. The ring's
    /// outer circle and the photo inside it are one measurement: the 2pt gap between the arc's inner
    /// edge and the face is his, settled on 2026-09-02, and changing either of these alone would
    /// close or open it. Named here rather than typed at the two use sites for that reason. The
    /// reasoning, and what this reverses, is on `photoSize` in the row's body.
    ///
    /// A plain row's photo stays a flat 56 and is NOT written here — it is the layout slot, shared
    /// with the official channel's avatar and with the frame the ring overhangs, and giving it a
    /// name beside these two would invite somebody to "keep them in step".
    private static let ringedSide: CGFloat = 58
    private static let ringedPhotoSide: CGFloat = 50

    /// What the ring last drew, and for whom. A ring changing for the SAME person (a story posted,
    /// one expiring, one watched) animates over 0.3s like the stories strip's; a reused cell taking a
    /// DIFFERENT person paints in one frame, so scrolling never animates. A reference type in
    /// `@State` so reading and noting it in `body` never schedules another render.
    private final class RingMemo {
        var convId: String?
        var seen: [Bool] = []
    }
    @State private var ringMemo = RingMemo()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The animation for this render's ring change, or nil when there is nothing to animate.
    private func ringAnimation() -> Animation? {
        defer { ringMemo.convId = conv.id; ringMemo.seen = storySeen }
        guard ringMemo.convId == conv.id, ringMemo.seen != storySeen else { return nil }
        return .easeInOut(duration: 0.3)
    }

    // The 15s self-clear the THREAD's typing already had, applied to the row (audit HIGH: a sender
    // whose app died mid-typing/recording labeled this row "typing…"/"recording…" FOREVER, across
    // restarts, hiding the real preview). task(id: typingRawKey) restarts the window whenever the
    // raw map changes — recording's 10s refresh changes its value string, so a live recording
    // stays labeled; a stuck flag ages out like it does inside the chat.
    @State private var activityExpired = false

    // Time-driven repaint (audit): `muted` and `timeStr` read the clock at render, and this row is
    // Equatable on conv alone — so a lapsed 1-hour mute kept its bell-slash indefinitely and a row
    // from yesterday kept showing "14:03" instead of "Yesterday". The tick task below sleeps to the
    // nearest deadline (mute expiry or just past midnight), flips this, and re-arms.
    @State private var clockTick = false

    /// Bumped when a custom emoji still this row missed has been drawn off the main thread
    /// (`withCustomEmoji`), so the row repaints with the picture.
    @State private var emojiTick = 0
    /// The custom emoji stills this row already asked to have drawn, for the words it shows
    /// (`withCustomEmoji`). A reference, so the body can note a key without a state write.
    @State private var emojiAsked = EmojiAsked()
    final class EmojiAsked {
        var words = ""
        var keys = Set<String>()
        /// When each key's still last came in (system uptime), so one the cache drops later is
        /// asked for again, at most once every 2 s per key.
        var drawnAt: [String: TimeInterval] = [:]
    }

    // Skip re-rendering a row whose conversation is unchanged, even when the parent body re-runs on
    // every snapshot (typing/unread/presence on OTHER chats). Conversation is Equatable → covers
    // lastMessage/unread/updatedAt/pinned/muted/etc.; decryption/avatars/time only recompute on change.
    static func == (l: ChatRow, r: ChatRow) -> Bool {
        l.conv == r.conv && l.me == r.me && l.dark == r.dark
            && l.onCall == r.onCall   // ⚠️ without this the row keeps its old preview for the whole call
            && l.storySeen == r.storySeen
            && l.draft == r.draft && l.voiceDraftSecs == r.voiceDraftSecs
            && l.voiceUnplayed == r.voiceUnplayed
    }

    /// A person's chat whose photo shows and who has a video picture on: whose, and which clip.
    /// Reads `AvatarVideoIndex` (observable), so the row redraws when the answer lands. Same rule as
    /// the chat header: only while a photo shows (the clip has the photo's own audience).
    private var rowVideo: (uid: String, video: AvatarVideo)? {
        guard !conv.isGroup, !conv.isChannel, !OfficialChannel.isOfficial(conv.id),
              !conv.leaksBlocked(me),
              let photo = conv.displayPhoto(me), !photo.isEmpty else { return nil }
        let uid = conv.otherUid(me)
        guard !uid.isEmpty, let video = AvatarVideoIndex.shared.playable(uid) else { return nil }
        return (uid, video)
    }

    private var voiceDraftLabel: String {
        let s = Int(voiceDraftSecs)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// The opened line without the forward mark (owner 2026-11-14): a sealed line carries the mark
    /// inside, so it is only seen here, after opening. Every marker test below reads this.
    private var decodedLast: String {
        let raw = decodedLastRaw
        return Conversation.stripForwardMark(raw) ?? raw
    }
    /// The newest message is a forward: a clear line's mark (read by the model) or a sealed one's.
    private var lastForwarded: Bool {
        conv.lastForwarded || Conversation.stripForwardMark(decodedLastRaw) != nil
    }
    private var decodedLastRaw: String {
        // Demo previews are stored plaintext, so they must skip the decryptor or the row comes back
        // blank. THE TEST IS THIS CONVERSATION, not a global flag: demo chats now sit in the real
        // list beside real ones, and a global test would send every real preview down this branch
        // and render the whole list as ciphertext.
        if DemoMode.isDemoConversation(conv.id) { return conv.lastMessageCipher }
        // The official channel is a public broadcast, so its preview is already plaintext — there is
        // no key and nothing to decrypt. Running it through the decryptor would return an empty
        // string and the row would show a blank line.
        if OfficialChannel.isOfficial(conv.id) { return conv.lastMessageCipher }
        // Suspended or disabled by Fariin: the reason, never its last message (owner 2026-10-26).
        if conv.fariinLocked { return conv.isChannel ? "This channel is unavailable" : "This group is unavailable" }
        if conv.leaksBlocked(me) { return "" }   // don't leak a blocked person's message into the list
        if let shown = HiddenLast.text(cid: conv.id, at: conv.updatedAtMillis) { return shown }   // newest deleted for me
        // Group last-message is sealed by its sender → decrypt with the sender's key, not the cid pair.
        if conv.isGroup {
            // 2026-09-26 block rebuild: a member I blocked is hidden in the group itself, so their
            // message is not previewed here either.
            if BlockList.snapshot.hides(author: conv.lastSender, atMillis: conv.updatedAtMillis) { return "" }
            let text = Crypto.shared.decryptGroupCached(conv.lastMessageCipher, cid: conv.id, authorId: conv.lastSender)   // memoized
            // A channel never shows an admin's wallpaper line (owner 2026-11-07); older builds still write one.
            if conv.isChannel, ThreadRepository.isWallpaperNotice(text) { return "" }
            return oldSealPreview(text)
        }
        return oldSealPreview(Crypto.shared.decryptCached(conv.lastMessageCipher, cid: conv.id))   // memoized: no re-decrypt per render
    }
    /// ⛔ NO LOCK IN THE LIST FOR HISTORY FROM BEFORE THIS PHONE (owner 2026-11-10). A newest message
    /// sealed before this phone's keys existed never opens here (`Crypto.predatesThisDevice`); the row
    /// stays and says so in plain words. A lock on a newer message can still heal and is left as it was.
    static let olderNotOnThisDevice = "Older messages aren't on this device"
    private func oldSealPreview(_ text: String) -> String {
        guard text == "🔒", conv.updatedAtMillis > 0,
              Crypto.shared.predatesThisDevice(Date(timeIntervalSince1970: conv.updatedAtMillis / 1000)) else { return text }
        return Self.olderNotOnThisDevice
    }
    /// Group-only per-member hide check for every OTHER preview surface, the same test
    /// `decodedLast` above already runs for the group text preview (2026-09-26 block rebuild). A
    /// member I have blocked stays hidden everywhere in the row, not just decrypted text: their
    /// photo/video thumbnail, media/call badge, sender-name prefix, reaction and typing/recording
    /// name all route through this before showing anything of theirs. 1:1 chats are unaffected;
    /// `leaksBlocked`/`isBlockedByMe` already cover those (audit L1/L2/L6/L7).
    private func lastEventHiddenByBlock(author: String, atMillis: Double) -> Bool {
        conv.isGroup && BlockList.snapshot.hides(author: author, atMillis: atMillis)
    }
    // Stored plaintext markers → an SF Symbol + clean label (native look, no emoji).
    /// `mine` = I placed the call this marker describes (`lastSender` is the caller's uid on a call
    /// record). It only ever changes the UNANSWERED cases: a call I placed that nobody picked up is
    /// an outgoing call, not a missed one, and the red belongs to the person who tried to reach me.
    private func previewBadge(_ s: String, mine: Bool = false) -> (String, String)? {
        // A blocked group member's voice note/file/GIF/call/deleted-message marker is hidden the
        // same as their text (audit L2) — checked first, before any marker below can match.
        if lastEventHiddenByBlock(author: conv.lastSender, atMillis: conv.updatedAtMillis) { return nil }
        // Newer voice markers carry the length ("🎤 Voice message · 0:53") — prefix match
        // keeps old plain markers working and surfaces the duration when present.
        if s.hasPrefix("🎤 Voice message") {
            return ("mic.fill", "Voice message" + String(s.dropFirst("🎤 Voice message".count)))
        }
        // ⛔ THE TWO ONE-TIME MARKERS, AND BOTH WERE FALLING THROUGH THIS WHOLE FUNCTION.
        //
        // "🎤 One-time voice message" does NOT start with "🎤 Voice message", and unlike 🎥/📷/🎬
        // there was no generic 🎤 catch below it. "View-once photo" carries no emoji at all, so
        // nothing here could recognise it either. Both then reached the plain-text branch — and
        // decryption returns a non-cipher string UNCHANGED — so the row printed the marker verbatim:
        // the voice one with its raw 🎤 showing, which is the exact thing every other case in here
        // exists to prevent, and the photo one as bare grey words with no icon while every other
        // photo preview had one.
        //
        // `1.circle` is the app's own one-time mark, the same glyph the composer and the story tray
        // wear, so the list agrees with the place the thing was sent from.
        if s == "🎤 One-time voice message" { return ("1.circle.fill", "One-time voice message") }
        if s == "View-once photo"          { return ("1.circle.fill", "View-once photo") }
        // A deleted newest message writes plain words too, for the same reason and with the same
        // result: no icon, while everything around it had one.
        // ⛔ "You deleted this message" ON MY OWN, AND APPLE'S `nosign` — owner, 2026-09-26, with the
        // reference app's list: theirs says whose deletion it was, and its mark slants the other
        // way from `slash.circle`.
        if s == "This message was deleted" {
            return ("nosign", mine ? "You deleted this message" : "This message was deleted")
        }
        if s.hasPrefix("🎥 Video") {   // video MESSAGE (🎥) — distinct from 📹 call markers
            return ("video.fill", "Video" + String(s.dropFirst("🎥 Video".count)))
        }
        // Generic media markers ("🎥 2 Videos", "📷 Photos", "📷 3 Photos"…): same native icon+label
        // treatment as single photos/videos — never raw emoji text in the preview.
        if s.hasPrefix("🎥 ") { return ("video.fill", String(s.dropFirst("🎥 ".count))) }
        if s.hasPrefix("📷 ") { return ("photo.fill", String(s.dropFirst("📷 ".count))) }
        // Mixed photo+video albums ("🎬 3 Media") — same icon+label treatment, never raw emoji.
        if s.hasPrefix("🎬 ") { return ("photo.on.rectangle.angled", String(s.dropFirst("🎬 ".count))) }
        // The 🎤 catch that was never here. Every other media emoji has one, and its absence is what
        // let the one-time voice marker reach the screen with its emoji intact. Anything new starting
        // 🎤 now lands as icon + words rather than leaking.
        if s.hasPrefix("🎤 ") { return ("mic.fill", String(s.dropFirst("🎤 ".count))) }
        switch s {
        case "📄 File":              return ("doc.fill", "File")
        // Our own GIF mark, the one the composer button wears. `sparkles` was standing in for a
        // symbol Apple does not ship, and it says "magic" rather than "GIF" (his 573 screenshot).
        case "GIF":                  return ("ic_gif_fill", "GIF")   // filled (owner 2026-10-16)
        // ⛔ AN UNANSWERED CALL IS "MISSED" ONLY FOR THE PERSON WHO WAS CALLED. The same marker
        // string reaches both phones — one conversation document, two readers — so the direction is
        // read from `lastSender` and applied here. The Calls tab has always drawn it this way; the
        // list is the surface that could not, and his own outgoing call sat in it in red.
        // ⛔ AN UNANSWERED CALL I PLACED SAYS "Voice call" / "Video call", FILLED ICON — owner,
        // 2026-09-26, with the reference app's row: "Outgoing call" and the outline phone read
        // wrong beside it. The up-right arrow already says it went out.
        case "📞 Missed call":         return mine ? ("phone.arrow.up.right.fill", "Voice call")
                                                  : ("phone.arrow.down.left.fill", "Missed voice call")
        // "Voice call", not "Call" — owner, 2026-09-26: the answered row names its kind, as the
        // video one always has.
        case "📞 Call":                return ("phone.fill", "Voice call")
        // Legacy markers from before declines were removed from the log (2026-08-12): old
        // conversations may still hold the string, but it must not SAY declined to anyone.
        case "📞 Declined call":       return mine ? ("phone.arrow.up.right.fill", "Voice call")
                                                  : ("phone.arrow.down.left.fill", "Missed voice call")
        case "📹 Missed video call":   return mine ? ("arrow.up.right.video.fill", "Video call")
                                                  : ("arrow.down.left.video.fill", "Missed video call")
        case "📹 Video call":          return ("video.fill", "Video call")
        case "📹 Declined video call": return mine ? ("arrow.up.right.video.fill", "Video call")
                                                  : ("arrow.down.left.video.fill", "Missed video call")
        default: return nil
        }
    }
    /// "ic_" names one of OUR drawings; anything else is an SF Symbol — the same convention the
    /// composer's attachment tiles use. It exists here because of the GIF row: SF Symbols has no GIF
    /// glyph at all, which is why that preview wore `sparkles` and read as anything but a GIF.
    private func previewRow(_ icon: String, _ text: String, iconTint: Color? = nil,
                            textTint: Color? = nil, weight: Font.Weight = .regular,
                            iconSize: CGFloat = 13) -> some View {
        HStack(spacing: 5) {
            Group {
                if icon.hasPrefix("ic_") {
                    Image(icon).renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: icon).font(.system(size: iconSize, weight: weight))
                }
            }
            .foregroundStyle(iconTint ?? Color.secondary)
            // The icon carries the row's VoiceOver label (audit L22): a custom "ic_" asset has no
            // built-in one at all, and it reads the same words as the text beside it either way.
            // The text is hidden from accessibility so the row speaks it once, not twice.
            .accessibilityLabel(text)
            senderStyled(text, tint: textTint ?? .secondary).font(.subheadline.weight(weight))
                .lineLimit(1)
                .accessibilityHidden(true)
        }
    }

    /// ⛔ THE SENDER'S NAME IN THE TEXT COLOUR, THE MESSAGE IN GREY — owner 2026-10-19: in a group
    /// row "kream: Photo" was all one grey. Only the "Name: " that `lastSenderPrefix` puts in front
    /// changes; the rest keeps the colour it had.
    private func senderStyled(_ text: String, tint: Color) -> Text {
        let p = lastSenderPrefix
        guard !p.isEmpty, text.hasPrefix(p) else { return Text(text).foregroundStyle(tint) }
        // owner 2026-10-23: and BOLD, as the reference (signal) chat list draws "Name: " (its
        // groupSnippet prefix is StyleOnlyMessageBody style .bold); the colour stays his 10-19 choice.
        return Text(p).bold().foregroundStyle(.primary) + Text(String(text.dropFirst(p.count))).foregroundStyle(tint)
    }

    /// ⛔ CUSTOM EMOJI IN THE PREVIEW (owner 2026-11-29: the row showed a line of ⭐, their alt emoji).
    /// The words carry no record of which ⭐ is a custom one; the phone's own copy of the newest
    /// message does (`LocalMessageDB.Summary.customEmoji`), when its words are the ones shown here.
    /// Otherwise (the newest message is not on this phone yet, owner 2026-11-29) the notification
    /// extension's note of the same words (`NotifEmoji.last`, from the push's sealed fmt). Neither:
    /// the alt emoji stays, as no one can tell a custom one from a ⭐ the person typed.
    private var lastCustomEmoji: [TextLink] {
        let words = decodedLast
        guard words.contains(CustomEmojiText.alt) else { return [] }
        // The phone's own copy covers these words: it decides, even with no custom emoji (a ⭐ typed).
        // Each answer is also kept for the next launch (`ListCustomEmoji.remember`, owner 2026-11-30:
        // after a cold start the summaries come in after the first frame, which showed ⭐).
        if let s = ConversationsRepository.shared.localSummaries[conv.id], s.text == words {
            ListCustomEmoji.shared.remember(cid: conv.id, words: words, links: s.customEmoji)
            return s.customEmoji
        }
        let noted = NotifEmoji.last(cid: conv.id, text: words).map { CustomEmojiText.link(at: $0.location, key: $0.key) }
        if !noted.isEmpty {
            ListCustomEmoji.shared.remember(cid: conv.id, words: words, links: noted)
            return noted
        }
        // Neither (owner 2026-11-29, a channel row of ⭐: a post this phone never stored and got no
        // push for): the chat's newest message, read once and kept in memory (`ListCustomEmoji`).
        // The row repaints when the read is done (`emojiTick`, read here so the bump redraws it).
        guard !DemoMode.isDemoConversation(conv.id), !conv.fariinLocked, !conv.leaksBlocked(me) else { return [] }
        _ = emojiTick
        let tick = _emojiTick
        return ListCustomEmoji.shared.links(cid: conv.id, words: words) { tick.wrappedValue &+= 1 } ?? []
    }

    /// `senderStyled`, with each custom emoji in the words drawn as its still picture.
    private func senderStyled(_ text: String, tint: Color, emoji: [TextLink]) -> Text {
        guard !emoji.isEmpty else { return senderStyled(text, tint: tint) }
        let p = lastSenderPrefix
        let named = !p.isEmpty && text.hasPrefix(p)
        let body = withCustomEmoji(named ? String(text.dropFirst(p.count)) : text, links: emoji)
            .foregroundStyle(tint)
        return named ? Text(p).bold().foregroundStyle(.primary) + body : body
    }

    /// The words with each custom emoji (positions in `words`) as a picture the size of an emoji
    /// glyph in `.subheadline`, centred on the capitals as the bubbles place theirs. One whose
    /// picture is not here yet shows its stand-in (`NotifEmoji.standIn`, owner 2026-11-29: the same
    /// words the banner used, never a ⭐) until its still is drawn.
    /// ⚠️ NEVER DRAWN HERE: only the cache is read (nothing draws them ahead of this row). A miss
    /// shows the stand-in now, and its still is drawn off the main thread, then this row repaints
    /// (`emojiTick`). rlottie in this body hitched the chat list's scroll.
    /// ⛔ NO ENDLESS REDRAW (deep check 2026-11-29): every span of the whole message was asked for,
    /// and each finished draw bumped `emojiTick`. When the stills needed on screen were more than
    /// the still cache held, each draw pushed out ones another pass needed: miss, draw, tick, miss,
    /// for as long as the row lived. Now only the spans the one-line preview can show are laid out
    /// (`previewSpans`, `previewUnits`), and a key is asked for once per words (`emojiAsked`); an
    /// uploaded one is asked for again when its file lands (the row's `UploadedEmoji.landed` watch),
    /// and one whose still came in but later missed (dropped from the cache) is asked for again
    /// once more than 2 s after it last came in, so it does not keep its alt emoji for good.
    private static let previewSpans = 20
    private static let previewUnits = 200
    private func withCustomEmoji(_ words: String, links: [TextLink]) -> Text {
        _ = emojiTick
        let ns = words as NSString
        let font = UIFont.preferredFont(forTextStyle: .subheadline)
        let side = CustomEmojiText.side(for: font)
        var out = Text(verbatim: "")
        var at = 0
        var missing: [String] = []
        let shown = CustomEmojiText.spans(links)
            .filter { $0.range.location < Self.previewUnits }
            .sorted(by: { $0.range.location < $1.range.location })
            .prefix(Self.previewSpans)
        for e in shown {
            let r = e.range
            guard r.location >= at, NSMaxRange(r) <= ns.length else { continue }
            if r.location > at { out = out + Text(verbatim: ns.substring(with: NSRange(location: at, length: r.location - at))) }
            if let img = CustomEmojiText.cachedStill(e.key, side: side) {
                out = out + Text(Image(uiImage: img)).baselineOffset((font.capHeight - side) / 2)
            } else {
                missing.append(e.key)
                out = out + Text(verbatim: NotifEmoji.standIn(e.key))
            }
            at = NSMaxRange(r)
        }
        if at < ns.length { out = out + Text(verbatim: ns.substring(from: at)) }
        let asked = emojiAsked
        if asked.words != words { asked.words = words; asked.keys.removeAll(); asked.drawnAt.removeAll() }
        let now = ProcessInfo.processInfo.systemUptime
        for k in missing {
            if let t = asked.drawnAt[k], now - t > 2 { asked.keys.remove(k); asked.drawnAt[k] = nil }
        }
        let fresh = missing.filter { asked.keys.insert($0).inserted }
        if !fresh.isEmpty {
            let tick = _emojiTick
            CustomEmojiText.renderStills(fresh, side: side) { [weak asked] in
                if let asked, asked.words == words {
                    let t = ProcessInfo.processInfo.systemUptime
                    for k in fresh { asked.drawnAt[k] = t }
                }
                tick.wrappedValue &+= 1
            }
        }
        return out
    }

    /// An uploaded custom emoji (cu_) in the preview whose file just landed: ask for its still again
    /// and repaint (before, the row kept its alt emoji until something else changed it).
    private func uploadedEmojiLanded(_ note: Notification) {
        guard let id = note.object as? String else { return }
        let key = "cu_" + id
        guard lastCustomEmoji.contains(where: { CustomEmojiText.key($0.url) == key }) else { return }
        emojiAsked.keys.remove(key)
        emojiTick &+= 1
    }
    /// The emoji shown as the row's trailing badge — the same fresh-reaction test the preview text
    /// uses, so the badge and the words always agree. Only when it was aimed at ME in a 1:1 (a badge
    /// for my own reaction, or for two other people's in a group, is noise).
    private var freshReactionEmoji: String? {
        // Aimed at ME everywhere, groups included — the old `isGroup ||` escape badged Alice
        // reacting to Bob on MY row, exactly the noise this comment forbids (audit).
        guard conv.freshReaction(me), conv.lastReactionBy != me,
              conv.lastReactionToAuthor == me,
              let enc = conv.lastReactionEnc,
              // A blocked group member's reaction is hidden the same as their text (audit L6).
              !lastEventHiddenByBlock(author: conv.lastReactionBy, atMillis: conv.lastReactionAtMillis)
        else { return nil }
        let emoji = conv.isGroup
            ? Crypto.shared.decryptGroupCached(enc, cid: conv.id, authorId: conv.lastReactionBy)
            : Crypto.shared.decryptCached(enc, cid: conv.id)
        return emoji.isEmpty ? nil : emoji
    }

    /// The reaction line in two halves, for the row that draws the reacted-to pictures between them:
    /// "You reacted ❤️" and the words it was on, without the quote marks or the leading emoji the
    /// words carry ("📷 Photos" → "Photos"). Nil when the plain line should be used.
    private var reactionWithPictures: (lead: String, words: String)? {
        guard !conv.lastReactionToImages.isEmpty, let line = reactionPreview,
              let range = line.range(of: " to \"") else { return nil }
        let lead = String(line[..<range.lowerBound])
        var words = String(line[range.upperBound...])
        if words.hasSuffix("\"") { words.removeLast() }
        // The quote label opens with its own emoji; the picture replaces it.
        // `isEmojiPresentation`, not `isEmoji`: digits count as emoji and "1 day" must stay whole.
        if let first = words.unicodeScalars.first, first.properties.isEmojiPresentation,
           let space = words.firstIndex(of: " ") {
            words = String(words[words.index(after: space)...])
        }
        return (lead: lead, words: words)
    }

    /// The reaction line with a REAL ICON where the quote's emoji was — owner, 2026-10-03, two
    /// screenshots: 'to "🎤 Voice message"' and 'to "📄 Archive.zip"' wore emoji. The same symbols the
    /// list already draws for those messages themselves (`previewBadge`), and a file's by its kind.
    /// Nil for plain text, which keeps its quote marks.
    private var reactionWithIcon: (lead: String, icon: String, words: String)? {
        guard conv.lastReactionToImages.isEmpty, let line = reactionPreview,
              let range = line.range(of: " to \"") else { return nil }
        let lead = String(line[..<range.lowerBound])
        var quoted = String(line[range.upperBound...])
        if quoted.hasSuffix("\"") { quoted.removeLast() }
        if quoted == "GIF" { return (lead: lead, icon: "ic_gif_fill", words: "GIF") }
        let marks: [(String, String)] = [("🎤 ", "mic.fill"), ("🎥 ", "video.fill"), ("📷 ", "photo"),
                                         ("📹 ", "video.fill"), ("📞 ", "phone.fill"),
                                         ("🎬 ", "photo.on.rectangle.angled")]
        for (mark, icon) in marks where quoted.hasPrefix(mark) {
            return (lead: lead, icon: icon, words: String(quoted.dropFirst(mark.count)))
        }
        if quoted.hasPrefix("📄 ") {
            let name = String(quoted.dropFirst("📄 ".count))
            let ext = (name as NSString).pathExtension.lowercased()
            let icon: String
            switch ext {
            case "zip", "rar", "7z", "gz", "tar": icon = "doc.zipper"
            case "pdf", "doc", "docx", "pages", "txt", "rtf": icon = "doc.richtext"
            case "mp3", "m4a", "wav", "aac": icon = "music.note"
            default: icon = "doc.fill"
            }
            return (lead: lead, icon: icon, words: name)
        }
        return nil
    }

    // "Reacted 🙏" preview when the newest event in the chat is a reaction.
    private var reactionPreview: String? {
        guard conv.freshReaction(me), let enc = conv.lastReactionEnc,
              // A blocked group member's reaction is hidden the same as their text (audit L6).
              !lastEventHiddenByBlock(author: conv.lastReactionBy, atMillis: conv.lastReactionAtMillis)
        else { return nil }
        let emoji = conv.isGroup
            ? Crypto.shared.decryptGroupCached(enc, cid: conv.id, authorId: conv.lastReactionBy)   // sealed by the reactor
            : Crypto.shared.decryptCached(enc, cid: conv.id)
        guard !emoji.isEmpty else { return nil }
        // ⛔ AND WHAT IT WAS ON — owner, 2026-09-26, the reference app's row: 'You reacted 😎 to
        // "Voice message"'. Sealed by the reactor beside the emoji (`setReaction`); older reactions
        // carry none and read as before.
        let on: String = {
            guard let t = conv.lastReactionToEnc else { return "" }
            let words = conv.isGroup
                ? Crypto.shared.decryptGroupCached(t, cid: conv.id, authorId: conv.lastReactionBy)
                : Crypto.shared.decryptCached(t, cid: conv.id)
            return words.isEmpty || words == "…" || words == "🔒" ? "" : " to \"\(words)\""
        }()
        if conv.lastReactionBy == me { return "You reacted \(emoji)" + on }
        if conv.isGroup {
            let n = conv.names[conv.lastReactionBy] ?? "Someone"
            let first = n.split(separator: " ").first.map(String.init) ?? n
            return "\(first) reacted \(emoji)" + on
        }
        if !on.isEmpty { return "Reacted \(emoji)" + on }
        return conv.lastReactionToAuthor == me ? "Reacted \(emoji) to your message" : "Reacted \(emoji)"
    }
    // Live "recording…" for the list — the voice-note flavour of typingLabel, same synced field.
    private var recordingLabel: String? {
        guard !conv.isBlockedByMe(me) else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        // A blocked group member's own "recording…" is hidden the same as their text (audit L7):
        // filtered by uid, not by the 1:1-only check above, which is always false for groups.
        let recs = conv.others(me).filter { conv.recording[$0] == true && conv.activityFresh($0) && !lastEventHiddenByBlock(author: $0, atMillis: now) }
        guard !recs.isEmpty else { return nil }
        if !conv.isGroup { return "recording…" }
        let n = conv.names[recs[0]] ?? "Someone"
        let first = n.split(separator: " ").first.map(String.init) ?? n
        return "\(first) is recording…"
    }
    // Live "sending a photo…" for the list (owner 2026-11-14), after typing and recording.
    private var sendingLabel: String? {
        guard !conv.isBlockedByMe(me) else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        let senders = conv.others(me).filter { conv.sending[$0] != nil && conv.activityFresh($0) && !lastEventHiddenByBlock(author: $0, atMillis: now) }
        guard !senders.isEmpty else { return nil }
        let what = ChatService.sendingWhat(Set(senders.compactMap { conv.sending[$0] }))
        if !conv.isGroup { return "sending \(what)…" }
        let names = senders.map { u in
            let n = conv.names[u] ?? "Someone"
            return n.split(separator: " ").first.map(String.init) ?? n
        }
        return names.count == 1 ? "\(names[0]) is sending \(what)…" : "\(names.joined(separator: ", ")) are sending \(what)…"
    }
    // Live "typing…" for the list — the conv doc already syncs the typing map, so this is free.
    private var typingLabel: String? {
        guard !conv.isBlockedByMe(me) else { return nil }
        let now = Date().timeIntervalSince1970 * 1000
        // Same block filter as recordingLabel above (audit L7).
        let typers = conv.others(me).filter { conv.typing[$0] == true && conv.activityFresh($0) && !lastEventHiddenByBlock(author: $0, atMillis: now) }
        guard !typers.isEmpty else { return nil }
        if !conv.isGroup { return "typing…" }
        let names = typers.map { u in
            let n = conv.names[u] ?? "Someone"
            return n.split(separator: " ").first.map(String.init) ?? n
        }
        return names.count == 1 ? "\(names[0]) is typing…" : "\(names.joined(separator: ", ")) are typing…"
    }
    // "Alice: " prefix for group previews so you can tell who sent the last message.
    // Only for real messages (ciphertext or media markers) — NOT system events like "X added Y".
    /// Is the newest event in this chat a CALL RECORD? Two places need the answer and they need the
    /// same one: the preview, which reads `lastSender` as the caller, and the tick, which must not
    /// draw for a call at all.
    ///
    /// The two call emoji are the whole test. 📹 is a call marker and 🎥 is a video MESSAGE — a
    /// distinction the badge function above already turns on, and the reason this is not a
    /// `hasPrefix("🎥")` away from marking every sent video as a call.
    private var lastIsCall: Bool {
        let c = conv.lastMessageCipher
        return c.hasPrefix("📞 ") || c.hasPrefix("📹 ")
    }

    private var lastSenderPrefix: String {
        // A channel speaks as itself (2026-10-28): no "Name: " before its posts.
        guard conv.isGroup, !conv.isChannel, !conv.lastSender.isEmpty, conv.lastSender != me else { return "" }
        // A blocked member's name is hidden along with their message (audit L2) — otherwise a
        // hidden plain-text message (an "enc" cipher, so the badge branch below never runs) still
        // named its sender in front of the now-empty preview.
        guard !lastEventHiddenByBlock(author: conv.lastSender, atMillis: conv.updatedAtMillis) else { return "" }
        let c = conv.lastMessageCipher
        // ⚠️ THE TEST IS "DOES THE ROW RECOGNISE THIS", not a second hand-kept list of prefixes.
        //
        // It used to be its own literal list — enc / 📷 / 🎤 Voice message / 🎥 / 🎬 — which meant a
        // group whose newest message was a FILE, a GIF, a one-time note or a deleted message showed
        // the preview with nobody's name on it, while a photo one line above said "Ayaan: Photo".
        // Every marker the badge knows is a real message from a real person, so asking the badge is
        // both shorter and impossible to fall behind: add a marker there and the name follows.
        //
        // System events ("X added Y") stay bare, which is the whole point of the guard: they are
        // plain words nobody "sent", the badge does not recognise them, and a name in front of one
        // would read as somebody saying it. Call rows are already out — they write an empty
        // lastSender on purpose.
        // 2026-10-19 groups v2: a member's words sent in the clear are plain too; their tag says so.
        guard c.hasPrefix("enc") || previewBadge(c) != nil || conv.lastIsPlainText else { return "" }
        let n = conv.names[conv.lastSender] ?? "Someone"
        return "\(n.split(separator: " ").first.map(String.init) ?? n): "
    }
    private var unread: Int { conv.isBlockedByMe(me) ? 0 : conv.unread(me) }   // silent block: no badge
    /// The last message is from before my Clear Chat (`clearedAt`), so the row does not preview it.
    private var clearedByMe: Bool {
        conv.updatedAtMillis > 0 && conv.updatedAtMillis <= (conv.clearedAt[me] ?? 0)
    }
    private var muted: Bool { conv.isMuted(me, now: Date().timeIntervalSince1970 * 1000) }

    // The last message is media we can thumbnail (ANY 📷/🎥 marker — single, album, or multi-video —
    // and not a frozen blocked-chat row). 📹 call markers are unaffected.
    /// The title of a channel's newest post when it is an article: the server writes that line as
    /// "Article: <title>" (old apps show it as it is).
    private var articleTitle: String? {
        guard conv.isChannel, !conv.lastMessageCipher.isEmpty,
              !lastEventHiddenByBlock(author: conv.lastSender, atMillis: conv.updatedAtMillis) else { return nil }
        // A follower's row carries the server's own answer (postPreview.kind): only "article" is one.
        // The "Article: " prefix alone is kept for an admin's row (lastMessage), which has no kind.
        if let kind = conv.postPreviewKind, kind != "article" { return nil }
        return ArticleEntry.titleFromLastLine(decodedLast)
    }

    private var isPhotoPreview: Bool {
        !conv.leaksBlocked(me)
            // A blocked group member's photo/video thumbnail is hidden the same as their text (audit L1).
            && !lastEventHiddenByBlock(author: conv.lastSender, atMillis: conv.updatedAtMillis)
            && (conv.lastMessageCipher.hasPrefix("📷") || conv.lastMessageCipher.hasPrefix("🎥") || conv.lastMessageCipher.hasPrefix("🎬"))
            && (conv.lastImageUrl?.isEmpty == false)
    }
    // "Photo" / "Photos" / "Video · 0:12" / "2 Videos" next to the little thumbnail (emoji stripped).
    private var photoPreviewLabel: String {
        let c = conv.lastMessageCipher
        if c.hasPrefix("🎥 ") { return String(c.dropFirst("🎥 ".count)) }
        if c.hasPrefix("📷 ") { return String(c.dropFirst("📷 ".count)) }
        if c.hasPrefix("🎬 ") { return String(c.dropFirst("🎬 ".count)) }   // mixed album → "3 Media"
        return "Photo"
    }
    /// Which kind of line `previewContent` is showing, as one small number: the call line, the
    /// blocked line, recording / typing / sending, the two drafts, or the message itself (0). The
    /// preview cross-fades when this changes and only then, so a new message's words still swap in
    /// place, as before. The same order as `previewContent`; keep the two in step.
    private var previewKind: Int {
        if onCall { return 1 }
        if conv.leaksBlocked(me) { return 2 }
        if !activityExpired {
            if recordingLabel != nil { return 3 }
            if typingLabel != nil { return 4 }
            if sendingLabel != nil { return 5 }
        }
        if voiceDraftSecs > 0 { return 6 }
        if !draft.isEmpty { return 7 }
        return 0
    }

    // Preview area, in priority order: live call → blocked freeze → live typing → 2+ unread count →
    // unsent draft → photo thumbnail → media/call badge → say-hello → decrypted text.
    /// ⛔ THE "N NEW MESSAGES" BRANCH IS DELETED, AND IT WAS HIS OWN ORDER BOTH TIMES. He asked for
    /// it on 2026-08-23 ("when user send one message its shows what is saying, but when its one and
    /// more must count") and asked for it out on 2026-08-29, having put our list beside the
    /// reference: every large messenger shows the newest message whatever the unread count is, and
    /// lets the badge do the counting. A row that hides the words tells you less than the row above
    /// it that shows them.
    ///
    /// Do not restore it from the older instruction. The badge beside the preview is the count.
    @ViewBuilder private var previewContent: some View {
        if onCall {
            // FIRST, above everything — a call in progress outranks typing, a draft, the last
            // message, all of it. Green because that is what "live" reads as everywhere else in
            // the app (the minimized call bar, the answer button), not a colour picked here.
            // owner 2026-10-27: the kind of call in bold green, then " · In call" in grey (his
            // picture), instead of a plain "Active call".
            let video = CallService.shared.isVideoCall
            HStack(spacing: 5) {
                Image(systemName: video ? "video.fill" : "phone.fill")
                    .font(.system(size: 13)).foregroundStyle(.green)
                (Text(video ? "Video call" : "Voice call").fontWeight(.semibold).foregroundColor(.green)
                    + Text(" · In call").foregroundColor(.secondary))
                    .font(.subheadline).lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(video ? "Video call, in call" : "Voice call, in call")
        } else if conv.leaksBlocked(me) {
            previewRow("hand.raised.fill", "Blocked")
        } else if let r = recordingLabel, !activityExpired {
            (Text(Image(systemName: "mic.fill")).font(.system(size: 12)) + Text(" \(r)"))
                .font(.subheadline).foregroundStyle(Theme.accent(dark)).lineLimit(1)
        } else if let t = typingLabel, !activityExpired {
            Text(t).font(.subheadline).foregroundStyle(Theme.accent(dark)).lineLimit(1)
        } else if let t = sendingLabel, !activityExpired {
            Text(t).font(.subheadline).foregroundStyle(Theme.accent(dark)).lineLimit(1)
        } else if voiceDraftSecs > 0 {
            // A parked voice recording (his reference screenshots): the same red "Draft:" the text
            // draft below wears, then the mic and the note's length. Wins over a text draft — the
            // recording is the thing most in danger of being forgotten.
            (Text("Draft: ").foregroundStyle(.red)
             + Text(Image(systemName: "mic.fill")).font(.system(size: 12))
             + Text(" " + voiceDraftLabel).foregroundStyle(.secondary))
                .font(.subheadline).lineLimit(1)
        } else if !draft.isEmpty {
            (Text("Draft: ").foregroundStyle(.red) + Text(draft).foregroundStyle(.secondary))
                // 2 lines is the design, but the first layout pass can offer almost no width, and
                // without a cap the text stacks one letter per line. See the note on timeStr.
                .font(.subheadline).lineLimit(2).truncationMode(.tail)
        } else if let r = reactionWithPictures {
            // ⛔ THE REAL PICTURES — owner, 2026-10-03: 'reacted ❤️ to "📷 Photos"' with an icon
            // became the photo itself; an album shows up to three, overlapping, like a group's
            // faces. Each sits on a hairline of the row's own background so the edges read.
            HStack(spacing: 5) {
                Text(r.lead + " to").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .layoutPriority(1)
                HStack(spacing: -8) {
                    ForEach(Array(conv.lastReactionToImages.enumerated()), id: \.offset) { i, t in
                        SecureImageView(imageUrl: t.url, enc: t.enc, cid: conv.id)
                            .frame(width: 20, height: 20)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .strokeBorder(Color(.systemBackground), lineWidth: 1.5))
                            .zIndex(Double(3 - i))   // the first picture on top
                    }
                }
                Text(r.words).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        } else if let r = reactionWithIcon {
            HStack(spacing: 5) {
                Text(r.lead + " to").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    .layoutPriority(1)
                Group {
                    if r.icon.hasPrefix("ic_") {
                        Image(r.icon).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: r.icon).font(.system(size: 13))
                    }
                }
                .foregroundStyle(.secondary)
                Text(r.words).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            }
            .accessibilityElement(children: .combine)
        } else if let r = reactionPreview {
            Text(r).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)   // the quoted words may wrap
        } else if clearedByMe {
            // Clear Chat in a group I am still in (audit H3): the row stays, its last message does
            // not, the same as inside the chat. A message after the clear shows again.
            EmptyView()
        } else if lastForwarded && !lastEventHiddenByBlock(author: conv.lastSender, atMillis: conv.updatedAtMillis) {
            // A FORWARDED NEWEST MESSAGE (owner 2026-11-14, reference photo): the forward arrow
            // first, before the thumbnail, icon, "Name: " and words. The long-press Forward's arrow.
            HStack(spacing: 4) {
                Image(systemName: "arrowshape.turn.up.right")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                    .accessibilityLabel("Forwarded")
                messagePreview
            }
        } else {
            messagePreview
        }
    }

    /// The newest message itself: thumbnail, media/call badge, say-hello, or the opened words.
    @ViewBuilder private var messagePreview: some View {
        if let title = articleTitle {
            // A channel article (2026-12-01, SPEC 2.2): our glyph and its title, not "Article: ".
            previewRow(ArticleEntry.listGlyph, lastSenderPrefix + title)
        } else if isPhotoPreview {
            HStack(spacing: 5) {
                // ⛔ AN ALBUM IS A STACK — owner, 2026-10-04: "send 2, show 2 overlapping; send 10,
                // show 3, the limit is 3". Only while the stack's first picture IS the current
                // thumbnail, so a later single photo never shows an old album's stack.
                let stack = conv.lastImages.first?.url == conv.lastImageUrl ? conv.lastImages : []
                if stack.count > 1 {
                    ZStack(alignment: .leading) {
                        // Back to front: the first picture in front on the right, the others
                        // peeking out to its left, the same way the pinned bar stacks an album.
                        ForEach(Array(stack.enumerated()).reversed(), id: \.offset) { i, t in
                            SecureImageView(imageUrl: t.url, enc: t.enc, cid: conv.id)
                                .frame(width: 20, height: 20)
                                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                                .allowsHitTesting(false)   // the row opens, see below
                                .padding(1)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                                .offset(x: CGFloat(stack.count - 1 - i) * 8)
                        }
                    }
                    .frame(width: 22 + CGFloat(stack.count - 1) * 8, height: 22, alignment: .leading)
                } else {
                    SecureImageView(imageUrl: conv.lastImageUrl ?? "", enc: conv.lastImageEnc, cid: conv.id)
                        .frame(width: 20, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        // ⛔ THE ROW'S TAP, NEVER THE THUMBNAIL'S (owner 2026-11-09: tapping VE3
                        // sometimes did nothing). A thumbnail that failed to load (a deleted post's
                        // picture, "⚠") turns on its own tap-to-retry and swallowed the row's tap.
                        .allowsHitTesting(false)
                }
                senderStyled(lastSenderPrefix + photoPreviewLabel, tint: .secondary).font(.subheadline).lineLimit(1)
            }
        } else if let badge = previewBadge(conv.lastMessageCipher,
                                           mine: (lastIsCall || conv.lastMessageCipher == "This message was deleted")
                                               && conv.lastIsMine(me)) {
            // A MISSED CALL IS THE ONE PREVIEW THAT IS BAD NEWS, and it was the same grey as
            // "Photo" (owner, 2026-08-23). Red now, icon and words together — the Calls tab has
            // always drawn its missed rows red and the list disagreed with it.
            //
            // ⚠️ RED FOR THE CALLS THAT CAME IN, exactly as the Calls tab does. This used to redden
            // BOTH directions, and the reasoning written here was that a call record wrote an empty
            // `lastSender` so the list had no direction to read. It carries the caller's uid now
            // (see `recordCall`), so the excuse is gone and so is the bug behind it: he placed a
            // call nobody answered and his own list called it missed.
            //
            // ⛔ ONLY THE ICON IS RED NOW — owner, 2026-09-26, with the reference app's row beside
            // ours: a red incoming-arrow phone (or camera) and the words in the normal grey,
            // regular weight, saying which kind of call it was. The red words and the semibold
            // above are reversed by that.
            let missed = badge.1.hasPrefix("Missed")
            // Unheard voice note = accent mic (like an unread badge, but for your ears).
            previewRow(badge.0, lastSenderPrefix + badge.1,
                       iconTint: missed ? .red : (voiceUnplayed ? Theme.accent(dark) : nil),
                       // ⛔ THE MIC AT THE TEXT'S OWN SIZE — owner, 2026-09-26: "voice message icon
                       // looks tiny, use the Apple icon". It is Apple's `mic.fill` already; at the
                       // shared 13pt its narrow shape reads as a speck beside the words.
                       iconSize: badge.0 == "mic.fill" ? 15 : 13)
        } else if conv.lastMessageCipher.isEmpty, !conv.lastSender.isEmpty {
            // ⛔ A BLANK SUMMARY ON A CHAT THAT HAS MESSAGES IS NOT A NEW CHAT — owner, 2026-10-04,
            // "Say hello is not a message I sent or received". Repaired from the newest message
            // (once per launch); the line stays empty for the moment that takes.
            Color.clear.frame(height: 1)
                .onAppear { ChatService.repairBlankSummary(conv.id) }
        } else if conv.lastMessageCipher.isEmpty, conv.isChannel || conv.isGroup {
            // "Say hello" is a 1:1's invitation (owner 2026-11-17: a new channel read "Say hello").
            // An empty group or channel says what it is instead.
            Text(conv.isChannel ? "Channel created" : "Group created")
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        } else if conv.lastMessageCipher.isEmpty {
            previewRow("hand.wave.fill", "Say hello")
        } else if decodedLast == Self.olderNotOnThisDevice {
            // Not the sender's words, so no "Name: " in front (owner 2026-11-10, see `oldSealPreview`).
            Text(decodedLast).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        } else if decodedLast.isEmpty {
            // A hidden-by-block last message (audit L17): there IS a message, just not one this
            // row may show, so it gets an empty preview line, not "Say hello" — that text belongs
            // to a brand-new empty chat, not to this.
            EmptyView()
        } else if decodedLast.hasPrefix(Message.contactMarker) {
            // Shared-contact card → native icon + "Contact", never the raw marker text.
            previewRow("person.crop.circle.fill", lastSenderPrefix + "Contact")
        } else if decodedLast.hasPrefix(Message.locationMarker) {
            previewRow("mappin.circle.fill", lastSenderPrefix + "Location")
        } else if decodedLast.hasPrefix(Message.liveMarker) {
            previewRow("location.fill", lastSenderPrefix + "Live location")
        } else if decodedLast.hasPrefix(Message.pinMarker) {
            // Pin notice — a marker THIS build fully supports. It must render as a friendly preview, NOT
            // the "newer version" fallback below (user report: both users on the latest build saw
            // "Message from a newer version" for a pin because pin had no case here and fell through to
            // the generic feature-marker catch-all). Every KNOWN marker (contact/location/pin) is handled
            // explicitly above; only genuinely-unknown markers reach the fallback.
            previewRow("pin.fill", lastSenderPrefix + "Pinned a message")
        } else if decodedLast.hasPrefix(Message.pollMarker) {
            previewRow("chart.bar.fill", lastSenderPrefix + "Poll")
        } else if decodedLast.hasPrefix(Message.stickerMarker) {
            // ⛔ OWNER 2026-12-04: a sticker I made (a video sticker in a channel) carries the old-build
            // marker in its text, and the channel's preview line is that text. This build knows
            // stickers: "Sticker", never "Message from a newer version".
            senderStyled(lastSenderPrefix + StickerSend.label(emoji: nil), tint: .secondary, emoji: [])
                .font(.subheadline)
                .foregroundStyle(.secondary).lineLimit(2)
        } else if decodedLast.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil {
            // A newer-version feature this build doesn't recognize → never show the raw marker.
            previewRow("arrow.up.circle.fill", "Message from a newer version")
        } else {
            senderStyled(lastSenderPrefix + decodedLast, tint: .secondary, emoji: lastCustomEmoji)
                // ⛔ `.subheadline`, like every other preview branch and like the hidden two-line
                // label that reserves this row's height. A fixed 15 and a semantic 15 are the same
                // size at the default text setting and diverge at every other one — which would
                // have left the reserve measuring one thing and the words another.
                // ⛔ SAME GREY, SAME WEIGHT READ OR UNREAD — owner, 2026-09-26, with the reference
                // app's row beside ours: an unread preview went bold and black, and he wants it to
                // look as it does after opening. The count badge and the time say "unread".
                .font(.subheadline)
                .foregroundStyle(.secondary).lineLimit(2)
        }
    }

    // Delivery ticks for MY last message — 2026-09-25, the standard three: one grey = sent (the
    // server has it), two grey = delivered (it reached their phone), two BLUE = read. Blue here and
    // not in the bubble: this row sits on the plain list background, where the brand blue always
    // reads; inside a coloured bubble it would vanish on the blue one (see `BubbleText.meta`).
    /// The tick's state as one number, for the row's animation: none (not my message), sent,
    /// delivered, read.
    private var tickState: Int {
        guard conv.lastIsMine(me) else { return 0 }
        if conv.lastReadByOther(me) { return 3 }
        return conv.lastDeliveredToOther(me) ? 2 : 1
    }

    @ViewBuilder private var ticksView: some View {
        let read = conv.lastReadByOther(me)
        let delivered = read || conv.lastDeliveredToOther(me)
        // ⛔ HIS SVGs HERE TOO — owner, 2026-09-27: "double tick in the chat list, use my custom
        // SVG I sent before". The same drawn marks the bubbles use (`BubbleTicks`), scaled up to
        // sit beside the list's 15pt time.
        // A ZStack and an id on the mark: one tick becoming two cross-fades in place (the two
        // marks overlap while it runs) rather than swapping in one frame. See the animation on
        // `tickState` at the end of the row.
        ZStack {
            if let mark = BubbleTicks.image(delivered ? .read : .sent) {
                // At its own drawn size, not stretched to 11pt — owner, 2026-09-27, "still looks
                // big". A stretched bitmap also thickened and blurred the stroke.
                Image(uiImage: mark)
                    .renderingMode(.template)
                    .id(delivered)
                    .transition(.opacity)
            }
        }
        // ⛔ `.caption` (12pt), UP FROM A FIXED 10 — owner, 2026-09-02, off build 725: "the one
        // tick or 2 tick now looks small". The 10 was tuned against a 12pt timestamp; the match
        // pass took the row's text to 15 and left the ticks behind, so they shrank by comparison
        // without changing at all. 12 is the old proportion against the new text (10 × 15⁄12), and
        // a semantic style so the ticks now scale with the phone's text size like the rest of the
        // row does.
        .font(.caption.weight(.bold))
        .foregroundStyle(read ? Color(hex: 0x0A84FF) : Color.secondary)
        // VoiceOver label for the tick glyph (audit L22): the drawn mark carries no text of its
        // own, so without this it is a silent stop in the row. One element: the ZStack around
        // the mark is a container, which a label alone would not make readable.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(read ? "Read" : (delivered ? "Delivered" : "Sent"))
        // Sent, delivered, read: the tick's grey-to-blue and one-to-two ease (0.2 s), as the
        // reference app's status mark moves between states on the same row. On the ticks only,
        // so a sent message does not animate the row's preview, time or draft with it.
        .animation(.easeInOut(duration: 0.2), value: tickState)
    }

    /// Audit 2026-11-26 (A11): one copy of the chat list's format, `ActivityTime.listTime` (which
    /// already names itself as this row's format), so the two cannot drift again. It counts
    /// calendar days; this copy counted 24-hour blocks and put today's weekday on a 6-day-old row.
    /// The year rule for an earlier year (audit L16) lives there too.
    private var timeStr: String {
        ActivityTime.listTime(conv.displayUpdatedAt(me))   // frozen at block time for blocked chats
    }

    var body: some View {
        // 56pt avatar; up to 2 preview lines; mute/pin/tick indicators inline.
        HStack(spacing: 12) {
            let _ = clockTick   // dependency: the tick task's flip must re-evaluate muted/timeStr
            // ⛔ ONE OUTER CIRCLE FOR EVERY ROW, AND THE PHOTO SHRINKS TO PAY FOR THE RING — owner,
            // 2026-09-02, with the ringed run of rows circled: "story users and non-story users look
            // different sizes; when a user uploads a story make the avatar small, the same as
            // non-story users; now story users are bigger".
            //
            // ⚠️ THIS IS THE THIRD SETTING AND IT REVERSES HIS OWN 2026-08-29 RULE, deliberately and
            // on his newer word. There are only two ways to draw a ring and they cannot both be had:
            //
            //   equal FACES  → the ring must live outside 56, so a ringed row's outer circle is 66
            //                  and reads as a bigger avatar. That was here, and it is what he just
            //                  circled.
            //   equal CIRCLES → the ring is the 56, so the photo inside it is 46 and ringed faces
            //                  are smaller. That is this, and it is what he asked for.
            //
            // The arithmetic: the arc is drawn inset by its own stroke, so a 56pt ring's inner edge
            // sits at 28 − 2 = 26, and a 46pt photo leaves the same 3pt of breathing room all round
            // that the 66/56 pair had. Nothing else about the row moves — the slot below is still a
            // flat 56, so the text column, the row height and the 16pt margin are untouched.
            // ⛔ 48, NOT 46 — owner, 2026-09-02: "the story circle and the avatar have more space,
            // fix". He has now bracketed this from both sides, which is what makes the number
            // findable rather than a guess: at a 0pt gap (ring 60 over a 56pt photo) he asked for
            // space; at 3 (ring 56 over 46) he says it is too much. 48 puts the photo's edge at 24
            // against the arc's inner edge at 26 — a 2pt gap, the midpoint of his own two reports.
            //
            // ⛔ THE RINGED CIRCLE IS 58 NOW, TWO POINTS PROUD OF A PLAIN ROW — owner, 2026-09-11,
            // his FOURTH setting of this and it reverses the equal-circles rule above: "make the
            // avatars that have a Story ring slightly larger than normal… very subtle, about 1–2
            // pixels, just enough to make the Story ring clearly visible".
            //
            // ⚠️ WHAT MOVED AND WHAT DID NOT. The ring went 56 → 58 and the photo inside it 48 → 50,
            // both by the same two points, so the 2pt gap between arc and face that he settled on is
            // untouched: the arc's inner edge is 29 − 2 = 27 and the photo's is 25. A plain row's
            // photo is still exactly 56. The LAYOUT SLOT is still a flat 56 (see the frame below) —
            // the ring simply overhangs it by one point all round, which is why the text column, the
            // row height and the margins do not move. That was his condition.
            // A channel's squircle draws at `SquircleShape.scale` of its box, and its ring the same, so
            // both boxes grow by that much with a story up; otherwise the channel photo comes out
            // visibly smaller than a round one (owner 2026-11-02).
            let ringGrow: CGFloat = conv.isChannel ? 1 / SquircleShape.scale : 1
            let photoSize: CGFloat = storySeen.isEmpty ? 56 : Self.ringedPhotoSide * ringGrow
            Group {
                // The official channel has no account and therefore no profile photo to fetch: its
                // face is the app's own mark, drawn from the bundle. Same 56pt footprint as every
                // other row, so nothing about the list's rhythm changes.
                if OfficialChannel.isOfficial(conv.id) {
                    // `photoSize`, not 56 (owner 2026-10-16): with an official story up, the mark
                    // shrinks inside the ring with the same gap as everybody else's photo.
                    OfficialAvatar(size: photoSize)
                } else {
                    AvatarView(name: conv.displayName(me), photoUrl: conv.displayPhoto(me),
                               size: photoSize)
                        .avatarSquircle(conv.isChannel)
                        // Fariin Plus animatedAvatar in the list (owner 2026-11-20): the person's
                        // video over their still, inside the same circle, so the story ring and the
                        // layout are untouched. `ListAvatarVideos` decides when it may play.
                        .overlay {
                            if let rv = rowVideo {
                                ListAvatarVideoLayer(uid: rv.uid, video: rv.video)
                                    .clipShape(Circle())
                                    .allowsHitTesting(false)
                            }
                        }
                }
            }
                // THIS CIRCLE IS THE STORY'S DOOR: opening from here grows the viewer out of it, and
                // the drag-down flies home into it. (Apple's `matchedTransitionSource` that used to
                // sit beside this is gone with the zoom it belonged to.)
                //
                // The radius is HALF THE SIDE, which is the whole trick: `StoryCardMorph` reads what
                // its source reports, and a source reporting half its short side gets a CIRCULAR
                // flight — square crop, round mask, all the way rather than only at the landing.
                // The reference app's shape, no per-site branch.
                //
                // Reported on the PHOTO, not the ring: with the ring inside the anchor the transition
                // stretched the grey ring segments, which the owner screenshotted.
                // ⚠️ HALF THE PHOTO, WHICH IS NOW A VARIABLE. A source reporting half its short side
                // gets a CIRCULAR flight, so a hardcoded 28 against a 46pt photo would hand the
                // morph a rounded square and the story would fly out of the wrong shape.
                .modifier(MediaRectReporter(id: "row-\(conv.id)", scope: .storyRow,
                                            cornerRadius: photoSize / 2))
                .frame(width: 56, height: 56)
                .overlay {   // story ring around the avatar when this person has an active story
                    if !storySeen.isEmpty {
                        // TWO POINTS PROUD OF THE 56pt SLOT — see the note on `photoSize`. An
                        // overlay is centred and does not clip, so this overhangs by one point all
                        // round and changes no layout; the one point it takes vertically comes out
                        // of the 12pt padding below and is not visible.
                        StoryRingView(seen: storySeen, lineWidth: 2, squircle: conv.isChannel)
                            .frame(width: Self.ringedSide * ringGrow, height: Self.ringedSide * ringGrow)
                            .transition(reduceMotion ? AnyTransition.opacity : .opacity.combined(with: .scale(scale: 0.9)))
                    }
                }
                // The photo's 56 ↔ 50 and the ring coming, going or greying move together, only when
                // the change is this row's own — see `ringAnimation`.
                .animation(ringAnimation(), value: storySeen)
                // ⛔ DISAPPEARING MESSAGES ON = A TIMER ON THE PHOTO — owner, 2026-09-29, with the
                // reference's list: a small round badge at the photo's lower right, cut out of the
                // photo by a ring of the page colour. Drawn after the story ring so it sits on top.
                .overlay(alignment: .bottomTrailing) {
                    if conv.disappearSeconds > 0 { DisappearingAvatarBadge().offset(x: DisappearingAvatarBadge.overhang, y: DisappearingAvatarBadge.overhang) }
                }
                // Tap the ringed avatar → open their story (high-priority so it beats the row's open-chat tap).
                .modifier(StoryAvatarTap(active: !storySeen.isEmpty && onStoryTap != nil) { onStoryTap?() })
                // Their `avatarStackConfig`, vMargin 12. With a 56pt avatar that is an 80pt floor —
                // the same number the row used to get from a hardcoded `minHeight: 76`, except it is
                // derived from the picture now, the way theirs is.
                .padding(.vertical, 12)
            // ⛔ 1, NOT 3 — their `vStackConfig` spacing. It reads impossibly tight as a number and
            // is right on screen: both rows are label boxes carrying their own font leading, so the
            // visible gap is that leading plus this, not this alone.
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(conv.displayName(me))
                        // ⛔ `.headline`, WHICH IS 17pt SEMIBOLD — theirs, read from source
                        // 2026-09-02: `nameLabelConfig` uses `dynamicTypeHeadlineClamped`. Ours was
                        // a hardcoded 16.
                        //
                        // ⚠️ THE POINT SIZE IS THE SMALLER HALF OF THIS CHANGE. A semantic style
                        // GROWS with the phone's text size and a `.system(size:)` never does, so on
                        // a phone set larger than default their list re-flowed and ours stayed put.
                        // That is the ninth difference in the comparison and it is invisible until
                        // somebody changes their text size, which is why it survived this long.
                        .font(.headline.weight(unread > 0 ? .bold : .semibold))   // heavier when unread
                        .lineLimit(1)
                    // TWO TICKS, from two different authorities, and they are not interchangeable.
                    //
                    // The official channel's is drawn from a HARDCODED id rather than any field on
                    // any document, so there is nothing a copycat account could write to earn one.
                    // That is the right rule for the one channel that must never be impersonable.
                    //
                    // Everybody else's comes from the verification record on their own document,
                    // which only an admin holding `verify` can write. `VerifiedMark` draws nothing
                    // when there is no record, so it needs no `if` around it — and no `if` around it
                    // is the point, because an `if` here is a place for the rule to be restated
                    // slightly differently.
                    if OfficialChannel.isOfficial(conv.id) {
                        VerifiedTick(size: 15)
                    } else if !conv.isGroup {
                        VerifiedMark(uid: conv.otherUid(me), size: 15)
                        // Fariin Plus, after the tick (contract v1). Nothing unless Plus is visible.
                        PlusBadge(uid: conv.otherUid(me), size: 15)
                    } else {
                        GroupVerifiedMark(on: conv.showsGroupBadge, size: 15, kind: conv.groupVerifiedType,
                                          label: conv.groupMod.label)
                    }
                    if muted {
                        // His icon, a little bigger than the 11 pt symbol it replaces (owner 2026-10-18).
                        Image("ic_bell_muted")
                            .renderingMode(.template)
                            .resizable().scaledToFit()
                            .frame(width: 15, height: 15)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 8)
                    Text(timeStr)
                        // ⛔ `.subheadline` — 15pt, the SAME style as the preview line beneath it,
                        // which is theirs (`dateTimeLabelConfig` and `snippetLabelConfig` both take
                        // `dynamicTypeSubheadlineClamped`). Ours was 12, the single biggest number
                        // in the whole comparison: a quarter smaller than theirs.
                        .font(.subheadline)
                        .foregroundStyle(unread > 0 ? Theme.accent(dark) : .secondary)
                        // NEVER WRAP. The list's first layout pass can offer a row almost no width,
                        // and an unconstrained Text answers that by stacking one letter per line —
                        // "Yesterday" became a vertical column of e/s/t/e/r/d/a/y (owner caught it
                        // frame by frame on a cold launch). It was invisible before only because
                        // there were no rows on screen that early to lay out badly.
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                HStack(alignment: .top, spacing: 4) {
                    // ⛔ TWO LINES OF PREVIEW ARE ALWAYS RESERVED, whatever this row's preview
                    // actually is — theirs, and the difference he can see most.
                    //
                    // `ChatListCell` reserves `snippetLineHeight * 2` as a fixed measurement rather
                    // than letting the label decide, so every row in their list is exactly the same
                    // height. Ours gave two lines to a text message and one to a voice note, a photo
                    // or a file, so the rows were ragged — that raggedness is why his list did not
                    // read as evenly spaced as theirs beside it.
                    //
                    // ⚠️ A HIDDEN TWO-LINE `Text`, NOT A HARDCODED HEIGHT. 44pt would be right today
                    // and wrong the moment the phone's text size moves, which is the ninth
                    // difference this same pass is fixing. An empty two-line label in the same style
                    // is two line heights by construction, at every text size, for free.
                    //
                    // ⚠️ It must not be reachable by VoiceOver or the row would read a blank line.
                    ZStack(alignment: .topLeading) {
                        // ⚠️ " \n " AND NOT "\n". A trailing EMPTY line is not guaranteed to be laid
                        // out, so a bare newline can measure as one line and reserve half of what is
                        // wanted. A space on each side makes both lines real.
                        Text(" \n ").font(.subheadline).hidden().accessibilityHidden(true)
                        // "typing…", "recording…", a draft or the call line comes and goes with a
                        // short cross-fade, as the reference app's row does (0.15 s there). Never
                        // when the cell is reused for another chat: that is a different row, not a
                        // change, so a new `conv.id` drops the animation.
                        previewContent
                            .transaction(value: conv.id) { $0.animation = nil }
                            .animation(.easeInOut(duration: 0.2), value: previewKind)
                    }
                    Spacer(minLength: 8)
                    // Status tick now lives in the right column — under the timestamp, beside the pin.
                    // ⚠️ NEVER ON A CALL ROW. `lastSender` carries the CALLER on a call record, which
                    // is what lets the preview above say "Outgoing call" instead of red "Missed
                    // call" — but a call is not a message and has no sent/read state, so a tick
                    // beside one would be reporting delivery of something that was never sent. The
                    // field used to be cleared to prevent exactly this; the guard lives here now.
                    // Not after Clear Chat either (audit H3 check): the preview is blank then, and lone
                    // ticks would report on a message I cleared.
                    if conv.lastIsMine(me), !lastIsCall, !conv.isChannel, !clearedByMe { ticksView.padding(.top, 1) }   // a channel post has no reader ticks
                    // ⛔ NO PIN GLYPH — owner, 2026-09-02, off build 725: "remove pin icon, now
                    // already everyone can see pinned, no need". He is right about the mechanism:
                    // the icon existed because pinned chats were only SORTED to the top with
                    // nothing marking them, and the "Pinned" section header now does that job by
                    // name. Two marks for one fact is one too many.
                    // ONE badge for every reaction, never the emoji itself (user spec 2026-07-29, with
                    // the reference screenshot: "if react always use that badge"). The preview text
                    // beside it already spells out WHICH emoji — "Reacted 🐱 to your message" — so
                    // repeating it here just made the right edge of the row a second, competing emoji.
                    // A constant heart reads as "there is a reaction" at a glance, and keeps the row's
                    // trailing column visually stable whatever anyone reacts with. Same freshness rule
                    // as the text, so the two can never disagree.
                    if freshReactionEmoji != nil {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                            .transition(.scale.combined(with: .opacity))
                    }
                    // ⛔ THE REPLY SIGN (owner 2026-10-30, the reference app's list): someone in this
                    // group answered one of my messages and I have not read it yet. A round mark in
                    // the unread number's own colour and size, just before it, as that list puts its
                    // mention sign. Server-counted (`Conversation.hasUnreadReply`).
                    if conv.hasUnreadReply(me) {
                        Image(systemName: "arrowshape.turn.up.left.fill")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(Theme.onAccent(dark))
                            .frame(width: 20, height: 20)
                            .background(Theme.accent(dark)).clipShape(Circle())
                            .accessibilityLabel("Someone replied to you")
                            .transition(.scale.combined(with: .opacity))
                    }
                    if unread > 0 {
                        Text(unread > 99 ? "99+" : "\(unread)")
                            // ⛔ `.footnote` — 13pt, theirs (`unreadCounterLabelConfig` takes
                            // `dynamicTypeFootnoteClamped`). Ours was `.caption2`, which is 11.
                            // Their pill's height is `ceil(footnote.lineHeight * 1.25)`, about 20 at
                            // the default text size, which is where the 20 below comes from — and
                            // both the font and the box grow together with Dynamic Type, so the
                            // number can never outgrow the circle it sits in.
                            .font(.footnote.bold()).foregroundColor(Theme.onAccent(dark))
                            .contentTransition(.numericText())   // count rolls instead of snapping
                            .padding(.horizontal, 5)
                            .frame(minWidth: 20, minHeight: 20)
                            .background(Theme.accent(dark)).clipShape(Capsule())
                    } else if conv.manuallyUnread(me) {
                        // A PLAIN DOT, no number. You marking a chat unread is a note to yourself;
                        // writing "1" on it claims somebody sent you something, which is what the
                        // owner reported — he read the chat to the end and the list then told him it
                        // held one unread message. Same circle, same colour, nothing written in it.
                        Circle()
                            .fill(Theme.accent(dark))
                            .frame(width: 12, height: 12)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            // Their `vStackConfig` margins, and they are NOT symmetrical: 7 above, 9 below. The two
            // point difference is what sits the text block optically level against a 56pt circle
            // rather than mathematically level, and it is theirs, not a rounding artefact.
            .padding(.top, 7)
            .padding(.bottom, 9)
        }
        // ⛔ NO `minHeight` ANY MORE. Theirs has no fixed row height at all — the table is
        // `.automaticDimension` and the cell measures itself, so the height is whichever of its two
        // columns is taller: the avatar with 12 above and below (56 + 24 = 80), or the text with 7
        // above and 9 below. A 76pt floor was ours, and with the two columns padded the way theirs
        // are it can only fight them.
        // A cell reused for ANOTHER chat is a different row, not a change: no animation for any of
        // the row's keys below then (the reference app animates a row only when it is the same
        // chat). Inside them, so it sees their transaction.
        .transaction(value: conv.id) { $0.animation = nil }
        .animation(.easeInOut(duration: 0.22), value: unread)   // smooth bold/color/badge changes
        .animation(.easeInOut(duration: 0.22), value: muted)
        .animation(.easeInOut(duration: 0.22), value: conv.isPinned(me))   // pin icon fade
        // The marked-unread dot and the reaction heart: their transitions above only run when
        // something animates them, and neither changes `unread`. The cheap half of the heart's
        // test (no decrypt), which is what flips when a reaction lands or ages out.
        .animation(.easeInOut(duration: 0.22), value: conv.manuallyUnread(me))
        .animation(.easeInOut(duration: 0.22),
                   value: conv.freshReaction(me) && conv.lastReactionBy != me && conv.lastReactionToAuthor == me)
        // A story posted or expired: the photo eases between 56 and the ringed size while the
        // ring fades (and grows) in or out, instead of both snapping in one frame.
        .animation(.smooth(duration: 0.3), value: storySeen.isEmpty)
        // Restarts on every raw typing-map change (see activityExpired above); no-op for quiet rows.
        .task(id: conv.typingRawKey) {
            activityExpired = false
            guard conv.typing.values.contains(true) || conv.recording.values.contains(true) || !conv.sending.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if !Task.isCancelled { activityExpired = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: UploadedEmoji.landed)) { uploadedEmojiLanded($0) }
        // The clock tick (see clockTick above): wake at mute expiry / just past midnight, repaint.
        .task(id: conv.mutedBy[me] ?? 0) {
            while !Task.isCancelled {
                let nowMs = Date().timeIntervalSince1970 * 1000
                var deadlines: [Double] = []
                let mute = conv.mutedBy[me] ?? 0
                if mute > nowMs { deadlines.append(mute) }
                if let midnight = Calendar.current.nextDate(after: Date(),
                                                            matching: DateComponents(hour: 0, minute: 0, second: 5),
                                                            matchingPolicy: .nextTime) {
                    deadlines.append(midnight.timeIntervalSince1970 * 1000)
                }
                guard let next = deadlines.min() else { return }
                try? await Task.sleep(nanoseconds: SafeNum.nanos(max(1, (next - nowMs) / 1000)))   // never traps
                guard !Task.isCancelled else { return }
                clockTick.toggle()
            }
        }
        // ⛔ NO ROW-LEVEL VERTICAL PADDING — the two columns carry their own now, theirs do, and a
        // shared 2 on top of both would be 2 the reference does not have. See the two `padding`
        // calls inside: 12/12 on the avatar (`avatarStackConfig`, vMargin 12) and 7/9 on the text
        // (`vStackConfig`). Those two numbers ARE their row height.
        .padding(.horizontal, 16)   // 16pt gutter moved inside the cell (row insets are now
                                    // zero) so the reorder drag preview matches the cell width
                                    // and stays locked to the vertical axis (no horizontal drift)
        // One VoiceOver stop for the whole row, not several (audit L22): name, ticks and preview
        // words read as a single swipe instead of forcing one per subview.
        .accessibilityElement(children: .combine)
    }
}

// Long-press PEEK of a conversation (reference behavior): the chat's real last messages as
// simple read-only bubbles. Cache-first — a chat opened this session renders instantly from
// ThreadMessageCache; otherwise one light fetch. Deliberately NOT ThreadView (a peek must stay
// cheap and side-effect free: no listeners, no read receipts, no keyboard).
// The long-press platter for a chat row.
//
// This used to be a hand-rolled fake: emoji text pills ("📷 Photo", "🎥 Video call") in a fixed 330pt
// box on a plain background, which read as a mock-up rather than the chat.
//
// the reference app's model (verified in their source: `CLVTableDataSource.tableView(_:contextMenuConfigurationForRowAt:point:)`
// → `ChatListViewController.createPreviewController` → a real `ConversationViewController` with
// `previewSetup()`) is to show the ACTUAL conversation view with only its chrome suppressed — real
// image thumbnails, real voice notes, real call cells — and to set NO explicit size, letting UIKit size
// the platter from the view controller (so it lands at the screen's own proportions).
//
// So: real `MessageBubble`s (the same view the chat renders), the chat's real wallpaper behind them,
// bottom-aligned like a real conversation, at the screen's aspect. The one place we must diverge from
// the reference app is the frame: a SwiftUI preview auto-sizes to intrinsic content and would collapse, so the
// size is stated explicitly and derived from the screen rather than being a magic number.
private struct ChatPeekPreview: View {
    let cid: String
    let me: String
    @State private var msgs: [Message]
    @State private var loaded: Bool
    @Environment(\.colorScheme) private var scheme

    init(cid: String, me: String) {
        self.cid = cid
        self.me = me
        let cached = (ThreadMessageCache.shared.messages(for: cid) ?? []).filter { !$0.isSystem }
        _msgs = State(initialValue: Array(cached.suffix(14)))
        _loaded = State(initialValue: !cached.isEmpty)
    }

    // Screen-proportional, like the platter the reference app gets for free from a full view controller.
    //
    // ⚠️ STATIC, SO THE HOSTING CONTROLLER CAN SAY THE SAME NUMBER. The view sizes itself with this
    // and the controller hands the identical value to `preferredContentSize`; when only the view
    // knew it, UIKit was free to pick a different platter and the difference showed as bare
    // background around the picture.
    static var platterSize: CGSize {
        let screen = AppWindow.bounds.size
        return CGSize(width: screen.width, height: screen.height * 0.62)
    }
    private var size: CGSize { Self.platterSize }
    private var peekChatColor: ChatColorSpec? {
        _ = ChatColorStore.shared.version
        _ = WallpaperStore.shared.version   // Auto follows the wallpaper
        return ChatColorStore.shared.color(for: cid)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            ChatWallpaperBackground(cid: cid)
            if OfficialChannel.isOfficial(cid) {
                // The channel's messages are announcements, not documents under this cid, so the
                // generic fetch below would find nothing and claim the chat was empty.
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(OfficialChannelStore.shared.visible.suffix(8)) { a in
                            AnnouncementRow(announcement: a, dark: scheme == .dark,
                                            onImageTap: { _ in }, onButtonTap: { _ in })
                                .allowsHitTesting(false)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDisabled(true)
            } else if !loaded {
                ProgressView()
            } else if msgs.isEmpty {
                Text("No messages yet").font(.subheadline).foregroundStyle(.secondary)
            } else {
                // Bottom-aligned and clipped at the top: a conversation reads from the bottom up, and
                // the newest messages are the ones worth previewing.
                // ANCHORED TO THE BOTTOM, so the NEWEST message is always fully visible and it is the
                // oldest that gets cut off at the top. The previous version was a plain VStack inside a
                // fixed frame: 14 bubbles are routinely taller than the platter, and SwiftUI centres an
                // oversized child, so it clipped BOTH ends - the last message was sliced in half at the
                // bottom, which is the opposite of what a conversation preview is for. A Spacer cannot fix
                // that, because it only has room to push when the content is SHORTER than the frame.
                // Scrolling is off: the platter is a preview, not an interactive view.
                ScrollView {
                    VStack(spacing: 3) {
                        ForEach(msgs) { m in
                            // The platter draws the real wallpaper above, so its bubbles have to
                            // resolve their surface against it exactly as the chat does — otherwise
                            // the peek shows flat grey bubbles on a picture the chat itself blurs.
                            // ⛔ THE CHAT'S OWN BUBBLE COLOUR — owner, 2026-09-27: "I change the bubble
                            // colour, then long-press the chat in the list and still see the old
                            // bubble". This call never passed it, so the peek always drew the default
                            // blue. Read through `.version`, the chat's own live-update rule, so a
                            // change made a moment ago is what the next peek draws.
                            MessageBubble(message: m, isMe: m.authorId == me, dark: scheme == .dark, cid: cid,
                                          onWallpaper: WallpaperStore.shared.hasWallpaper(for: cid),
                                          chatColor: peekChatColor)
                                .allowsHitTesting(false)   // the platter is not interactive
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 12)
                }
                .defaultScrollAnchor(.bottom)
                .scrollDisabled(true)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .task {
            // ⚠️ ALWAYS REFRESH — `guard !loaded` used to sit here, so a chat with anything cached
            // never asked the server and the peek showed the conversation as it stood the last time
            // it was OPENED. Messages that arrived since were simply absent (owner 2026-08-16).
            //
            // The cache is still what draws first, instantly, and that is the point of it. It just
            // is not the answer any more. Same shape as the chat list: paint what we know, then
            // correct it.
            //
            // ⚠️ AND THIS GOT WORSE THE DAY THE CACHE MOVED TO DISK. While it lived in memory a cold
            // launch had nothing to serve, so the peek fetched; now it can answer with something days
            // old and the fetch never ran. A cache that gains reach needs its readers re-checked.
            //
            // Still no listener, deliberately: a peek must stay cheap and side-effect free — no read
            // receipts, nothing marked seen. One fetch is the whole cost.
            guard !OfficialChannel.isOfficial(cid) else { return }
            // Newest-first fetch → ascending for display.
            // nil = the fetch failed: keep what the cache drew (2026-09-24 audit; it used to blank the peek).
            guard let fetched = await ChatService.galleryContent(cid, limit: 14) else { loaded = true; return }
            msgs = Array(fetched.reversed()).filter { !$0.isSystem }
            loaded = true
        }
    }
}

/// Waits until no sheet is over the app window (audit N1/N2, 2026-10-23). A sheet still sliding
/// away is waited for; a sheet left up is closed first. A full-screen cover (the call screen, a
/// photo) is never closed from here; the door then goes ahead as it always did.
/// A chat to push under the story viewer (`AppRouter.pendingUnderStory`).
struct UnderStoryPush: Equatable {
    let chat: ChatTarget
    let messageId: String
    let token: UUID
}

/// ⛔ STORY "VIEW POST" (owner 2026-11-15): the channel is already open under the story when the
/// story goes. `run` hands the chat to the stack of the tab on screen and waits up to 0.3 s for it
/// to be pushed (with no animation, under the viewer). True = pushed, the caller now closes the
/// viewer with its drift-away. False = nobody could (another sheet or cover is up, a tab without
/// a chat stack): the intent is withdrawn and the caller takes the old close-then-open path.
@MainActor enum StoryUnderPush {
    static func run(_ chat: ChatTarget, messageId: String) async -> Bool {
        let r = AppRouter.shared
        let token = UUID()
        r.underStoryTaken = nil
        r.pendingUnderStory = UnderStoryPush(chat: chat, messageId: messageId, token: token)
        for _ in 0..<6 {
            try? await Task.sleep(nanoseconds: 50_000_000)
            if r.underStoryTaken == token { return true }
        }
        if r.pendingUnderStory?.token == token { r.pendingUnderStory = nil }
        return r.underStoryTaken == token
    }

    /// Called by a stack's `onChange`: pushes when this stack's tab is on screen and the viewer is
    /// the one thing up. `append` is that stack's own push (run here inside a no-animation
    /// transaction). The post to land on goes through `pendingMessageId`, as a post link's does.
    static func take(tab: Int, blocked: Bool, append: (ChatTarget) -> Void) {
        let r = AppRouter.shared
        guard let req = r.pendingUnderStory, r.visibleTab == tab, !blocked,
              StoryZoomPresenter.isActive, PresentationGate.onlyStoryUp() else { return }
        r.pendingUnderStory = nil
        if !req.messageId.isEmpty {
            r.pendingMessageId = req.messageId
            let jump = req.messageId
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if AppRouter.shared.pendingMessageId == jump { AppRouter.shared.pendingMessageId = nil }
            }
        }
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { append(req.chat) }
        r.underStoryTaken = req.token
    }
}

@MainActor enum PresentationGate {
    /// The story viewer alone over the app window (nothing presented over it, not leaving).
    static func onlyStoryUp() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil }
        guard let root = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController,
              let top = root.presentedViewController, top is StoryZoomContainerVC,
              top.presentedViewController == nil, !top.isBeingDismissed else { return false }
        return true
    }

    /// Exactly one sheet over the app window, settled (not arriving, not leaving), and nothing over
    /// it: the Forward / Quote picker alone over a chat, so a chat may be pushed under it at once.
    static func onlyOneSheetUp() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil }
        guard let root = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController,
              let top = root.presentedViewController,
              top.presentedViewController == nil,
              !top.isBeingDismissed, !top.isBeingPresented else { return false }
        switch top.modalPresentationStyle {
        case .fullScreen, .overFullScreen, .custom: return false
        default: return true
        }
    }

    static func whenClear(tries: Int = 40, then: @escaping () -> Void) {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { $0.windowLevel == .normal && !$0.isHidden && $0.rootViewController != nil }
        guard let root = (windows.first(where: \.isKeyWindow) ?? windows.first)?.rootViewController,
              let top = root.presentedViewController else { then(); return }
        if top.isBeingDismissed || top.isBeingPresented {
            guard tries > 0 else { then(); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { whenClear(tries: tries - 1, then: then) }
            return
        }
        switch top.modalPresentationStyle {
        case .fullScreen, .overFullScreen, .custom:
            then()
        default:
            root.dismiss(animated: true) { then() }
        }
    }
}


/// ⛔ A PINNED CHAT THAT LEFT THE LIST SAYS WHY (owner 2026-10-30: his pinned chat with a friend is
/// sometimes missing until he searches for it; the data read showed it pinned, not cleared, not
/// archived, not hidden, with a last message). Each launch, the first time a chat pinned by me is in
/// the repository but not in the list, the rule that dropped it goes to the diagnostics log, which
/// is uploaded on the next launch. Off the hot path once a chat has been reported.
@MainActor enum PinnedDropTrace {
    private static var reported = Set<String>()

    static func check(all: [Conversation], kept: [Conversation], me: String, leaving: Set<String>) {
        guard !me.isEmpty else { return }
        let keptIds = Set(kept.map(\.id))
        for c in all where c.isPinned(me) && !keptIds.contains(c.id) && !reported.contains(c.id) {
            reported.insert(c.id)
            var why: [String] = []
            if c.isCleared(me) { why.append("cleared") }
            if c.isArchived(me) { why.append("archived") }
            if leaving.contains(c.id) { why.append("leaving") }
            if MessageRequests.stance(c, myUid: me) == .incoming { why.append("incoming-request") }
            if c.lastMessageCipher.isEmpty { why.append("empty-preview") }
            if c.isGroup && !Flags.groupsEnabled { why.append("groups-off") }
            DiagLog.add("PINDROP# cid=\(c.id.suffix(6)) why=\(why.isEmpty ? "unknown" : why.joined(separator: ","))"
                        + " cipherLen=\(c.lastMessageCipher.count) updated=\(Int(c.updatedAtMillis))")
        }
        // Pinned chats the repository no longer has at all: the window, not a filter.
        let have = Set(all.map(\.id))
        for id in (UserDefaults.standard.stringArray(forKey: "pinnedChatIds-\(me)") ?? [])
        where !have.contains(id) && !reported.contains(id) {
            reported.insert(id)
            DiagLog.add("PINDROP# cid=\(id.suffix(6)) why=not-in-repository")
        }
    }
}

/// S2 (perf audit 2026-11-11): the chat list's filtered and sorted rows, kept between body passes.
/// A plain class in `@State`: not observed, so writing it during a body pass redraws nothing.
final class ChatListVisibleMemo {
    /// Everything `ChatsView.makeVisible` reads. A new value of any of them makes the list again.
    struct Key: Equatable {
        var list: Int
        var official: Conversation?
        var leaving: Set<String>
        var drafts: [String: String]
        var voiceDrafts: Set<String>
        var live: String?
        var search: String
        var filter: Int
        var me: String
        var groupsOn: Bool
        var policy: Int
        /// The chosen Plus chat folder (nil: none), its rules included, so an edit remakes the list.
        var folder: ChatFolder?
    }
    var key: Key?
    var value: [Conversation] = []
    /// Moves with each new `value`, so the derived pieces below know when they are stale.
    var stamp = 0
    var sections: (pinned: [Conversation], rest: [Conversation])?
    var sectionsStamp = -1
    var knownPeople: Set<String>?
    var knownStamp = -1
}

/// S3 (perf audit 2026-11-11): the active group call's conversation id, and nothing else.
/// GroupCallService publishes about forty values; the chat list needs this one, so it watches a
/// copy that changes only when the id does.
@MainActor @Observable final class LiveGroupCallCid {
    static let shared = LiveGroupCallCid()
    private(set) var cid: String?
    @ObservationIgnored private var sub: AnyCancellable?
    private init() {
        cid = GroupCallService.shared.activeCid
        sub = GroupCallService.shared.$activeCid
            .removeDuplicates()
            .sink { [weak self] v in
                MainActor.assumeIsolated {
                    guard let self, self.cid != v else { return }
                    self.cid = v
                }
            }
    }
}
