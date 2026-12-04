import SwiftUI

/// THE STORIES TAB — his call, 2026-08-30, with two mockups of the app beside each other: the story
/// row leaves the chat list and gets a page of its own, and the tab bar becomes Stories, Chats,
/// Calls, Settings.
///
/// ⛔ THE ROW IS THE SAME `StoriesRow`, NOT A SECOND ONE. Every card, its long press, the morph out
/// of it and the drag-down back into it are one UIKit view (`StoriesRowUIKit`) and they stay one.
/// What moved is where it is mounted and who owns the handlers around it; nothing about the row's
/// own behaviour changes, and a second implementation of it is the one outcome this file exists to
/// prevent.
///
/// ⚠️ WHAT THE CHAT LIST KEPT. The ringed avatars in the chat rows are NOT this row and did not
/// move: a ring belongs to a conversation and opens that one person's story (`openStoryFromRing`
/// there, `pinned` by default, because the ring is the only anchor that list has). This page's door
/// is the unpinned one — the viewer pages person to person and the row has a card for whoever you
/// paged to, so the anchor follows. Two doors, deliberately, and they are in the two files that own
/// their anchors.
///
/// ⚠️ NOT DISCOVER. His mockup has a Discover grid under the row and he said to leave it: "it has
/// its own logic, we still work on it". This page is the row and nothing else, so the grid has
/// somewhere to land without this file being unpicked first.
struct StoriesTabView: View {
    var onSignOut: () -> Void
    /// ⚠️ AN EXPLICIT INIT, LIKE `ChatsView`'S, AND IT IS NOT DECORATION. A struct with any
    /// private stored property gets a PRIVATE memberwise initializer, so `StoriesTabView(...)`
    /// from another file does not compile — "argument passed to call that takes no arguments".
    init(onSignOut: @escaping () -> Void = {}) { self.onSignOut = onSignOut }

    private var profile = ProfileStore.shared
    // (No `StoriesRepository` property: `StoriesRow` is UIKit and observes the repository
    // itself, so a copy here would be a second subscription that changes nothing.)
    private var storyDoorState = StoryDoorState.shared
    private var storyBudget: StoriesService { StoriesService.shared }

    @State private var path = NavigationPath()
    @State private var profileGroup: StoryGroup?
    /// Bumped when a story becomes seen, purely to re-run this body so the Glowing cards'
    /// initialisers re-read `StoryPrefs`. See the `.onReceive` below.
    @State private var seenTick = 0
    /// The Glow section's people, resolved for their cards.
    @State private var glowPeople = GlowPeopleLoader()
    /// The Glowing grid: one card per glow person, carrying their newest live story.
    @State private var glowStories = GlowStoriesLoader()
    private var glow = GlowService.shared
    /// The server says this account may not post a story at all — see `AppLimits.storiesEnabled`.
    @State private var storiesOff = false
    @State private var storyLimitReached = false
    @AppStorage("storiesOptedOut") private var storiesOptedOut = false
    /// The header's search field — his reference, 2026-09-02, has one sitting under the title.
    @State private var search = ""
    /// The list layout's "Viewed updates" fold, remembered (owner 2026-10-11).
    @AppStorage("stories.viewedCollapsed") private var viewedCollapsed = false
    /// ⛔ HIDDEN STORIES START FOLDED, EVERY TIME (owner, 2026-10-11: "always when I open the app I
    /// see the hidden stories, make the default folded"). Not remembered: the reference app opens
    /// its hidden section closed on each visit, since hiding someone means not wanting to see them.
    @State private var hiddenCollapsed = true
    /// The Friends page's Hidden section (owner 2026-12-03): folded on every visit, as above.
    @State private var friendsHiddenOpen = false
    /// Who sat under "Viewed updates" when the hold began — see `friendsList`. nil = not held.
    @State private var viewedHold: Set<String>?
    /// ⛔ AND THE ORDER INSIDE EACH SECTION IS HELD TOO — audit 2026-10-11 #2: a close reloads the
    /// repository, which re-sorts unseen-first, so a person just watched slid down inside Recent
    /// while the hold only froze WHICH section they were in. Latched with `viewedHold`; people who
    /// arrive while it is held go first (they are the newest).
    @State private var heldOrder: [String]?
    /// Ticks once a minute so the rows' "5m ago" stays true on a page left open (audit #16).
    @State private var minuteTick = 0
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    /// NEWS (owner-only, newsfeed SPEC 8.1): the News page shows only at compact width.
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    /// NEWS: the page's state (the wire to the list, the segment, the stored Compact/Expanded mode),
    /// shared by the News page, its mode button, the ••• menu and the tab re-tap. Unused off the News page.
    @State private var newsModel = NewsPageModel()
    /// The person a long press asked to hide, and the alert that asks before it happens. The strip
    /// puts up a `UIAlertController` from its own presenter; a SwiftUI grid says it this way, with
    /// the same title, the same message and the same destructive button.
    ///
    /// Set by `friendActions`, presented by `hidePrompt` on the stack in `body`.
    @State private var hideTarget: StoryGroup?
    /// ⚠️ WHAT REDRAWS THE FRIENDS GRID AFTER A HIDE. `StoryPrefs.isHidden` is a `UserDefaults` read
    /// behind a static, so nothing about hiding somebody publishes anything for SwiftUI to observe —
    /// the row they were on would simply stay there until the next unrelated redraw. The UIKit strip
    /// has `prefsChanged()` for this and the chat list has its own tick; this is the same idea, read
    /// in the grid so the filter is re-run.
    ///
    /// Bumped by the hide alert's destructive button, read by `visibleFriends`.
    @State private var prefsTick = 0
    /// The first-run skeleton's floor — see `showsFirstRunSkeleton`. Flipped once, by a timer started
    /// when the tab first appears, so a load that never reports either outcome cannot hold the page.
    ///
    /// ⚠️ `@State`, SO IT RESETS WITH THE VIEW, and that is correct here rather than sloppy: it only
    /// matters at all while `GlowStoriesCache.hasEverLoaded` is false, which is once per account per
    /// device. The moment the skeleton comes down for any reason that flag is written and this one
    /// stops being read.
    @State private var skeletonExpired = false
    /// Two seconds. Long enough that a normal load finishes first and the floor is never seen, short
    /// enough that a stuck one is not mistaken for a slow one. The skeleton draws no animation, so a
    /// second longer buys nothing but a longer stare at grey.
    private static let skeletonFloor: Duration = .seconds(2)

    /// ⛔ 17, NOT 22 — owner, 2026-09-02, with "Glowing" ringed: "the text Glowing looks big".
    ///
    /// Measured off his own reference rather than adjusted by feel: the section heading there has a
    /// cap height of about 12pt, which is a 17pt face, and the 22 that was here was a guess at it.
    ///
    /// ⚠️ EVERY HEADING ON THE PAGE TAKES IT, not only the one he ringed. Friends and Glowing are
    /// the same kind of label, and two sizes for one kind of label is exactly the drift this page's
    /// card geometry has already been through once today.
    private static let sectionTitle = Font.system(size: 17, weight: .bold)

    /// A section heading that opens a page.
    ///
    /// ⛔ 44 TALL AND THE FULL WIDTH — owner, 2026-09-02: "the Glowing text touch area is so small,
    /// when I click the text at the same time a story opens". The heading was a bare `HStack`, which
    /// hugs its own words: about 80 by 22 points of target in a row 393 wide. A tap a few points off
    /// the letters missed it entirely and landed on the card underneath, which opens a story — so
    /// the miss did not feel like a miss, it felt like the wrong thing happening.
    ///
    /// `Spacer` + `contentShape` is what makes the whole row hittable rather than only the ink, and
    /// 44 is Apple's floor for a touch target. Nothing else lives on this row, so the width costs
    /// nothing.
    @ViewBuilder private func sectionHeading(_ title: String, route: GlowRoute) -> some View {
        NavigationLink(value: route) {
            HStack(spacing: 4) {
                Text(title).font(Self.sectionTitle).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, GlowStoryCardView.margin)
            // ⛔ 14 ABOVE, 8 BELOW — owner, 2026-09-02: first "this is too much", then "not too
            // small, use Apple spaces". Both were right, and shrinking the box was the wrong lever.
            //
            // ⚠️ THE PROBLEM WAS THAT THE SPACE WAS SYMMETRIC. A `frame(height:)` centres the label,
            // so 44 gave 11 above and 11 below — and then a section gap was added underneath, which
            // put more air under the word than over it and made the heading float between its own
            // section and the one before. Apple's section heading, and the reference app's own
            // (`layoutMargins` 14/8 in `CLVTableDataSource`, measured earlier today), is
            // DELIBERATELY TOP-HEAVY: it belongs to what follows it, so the gap above is nearly
            // twice the gap below.
            //
            // Stated as padding rather than a height, the row still comes out about 44 — his touch
            // target is back, and the space is where Apple puts it instead of split down the middle.
            .padding(.top, 14)
            .padding(.bottom, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    var body: some View {
        NavigationStack(path: $path) {
            content
                // The first-run skeleton fades into the real page (0.25s) when it comes down, rather
                // than a hard cut. Only that flip animates; a page that opens without it never does.
                .animation(.easeOut(duration: 0.25), value: showsFirstRunSkeleton)
                // Second tap on Stories (TabReselect): back to the root, then to the top.
                .onReceive(NotificationCenter.default.publisher(for: TabReselect.note)) { note in
                    guard (note.object as? Int) == 0 else { return }
                    if !path.isEmpty { path = NavigationPath() }
                    else if newsActive { newsModel.tabReselected() }   // News: top of Added (SPEC 8.1 [m7])
                    else { TabReselect.popOrScrollToTop() }
                }
                // A story's "View post" opened from this tab: the channel goes on THIS stack, under
                // the story viewer, so Back returns here (StoryUnderPush, owner 2026-11-15).
                .onChange(of: AppRouter.shared.pendingUnderStory) { _, _ in
                    StoryUnderPush.take(tab: 0, blocked: false) { path.append($0) }
                }
                // ⛔ THE HOLD IS LATCHED HERE, ON THE PAGE, NOT ON THE LIST — audit #5: the list
                // leaves the tree while a search is up, and its `initial: true` re-latched the split
                // from the CURRENT seen state when it came back, moving people mid-session. The page
                // is mounted for as long as the tab is, so this fires on real changes only.
                .onChange(of: storyDoorState.isOpen || storyDoorState.orderHeldForSession, initial: true) { _, held in
                    if held {
                        // Latched at the OPEN: the split and the order as they stood before watching.
                        if viewedHold == nil {
                            viewedHold = Set(visibleFriends.filter { !$0.hasUnseen }.map(\.id))
                            heldOrder = visibleFriends.map(\.id)
                        }
                    } else {
                        viewedHold = nil
                        heldOrder = nil
                    }
                }
                // Audit #6: coming back to the app is coming back to the tab — the same refresh the
                // owner's rule gives a tab switch, so a friend who posts while the phone sleeps
                // moves up to Recent. Never under an open story.
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active, !storyDoorState.isOpen { storyDoorState.releaseOrderHold() }
                }
                .onReceive(Timer.publish(every: 60, on: .main, in: .common).autoconnect()) { _ in
                    minuteTick &+= 1
                }
                .voiceNoteBarSlot()   // under the header (owner, 2026-09-29)
                .navigationTitle("Stories")
                // ⛔ INLINE, THE SECOND HALF OF "make the header like this exactly" — his reference
                // centres a small "Stories" between the ••• and the bell/add capsule, with the
                // search field under it. A large title pushes the name onto its own line below the
                // buttons, which is the header he photographed and asked me to change.
                .navigationBarTitleDisplayMode(.inline)
                // ⛔ THREE BUTTONS, HIS REFERENCE: the ••• menu on the LEFT, and the bell and the
                // add-story mark together on the RIGHT — the two right-hand ones read as one glass
                // capsule in his mockup because iOS groups adjacent trailing items that way.
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { moreMenu }
                    // Owner 2026-11-30: Public stories, for the owner account only. Nobody else
                    // gets the button, so nobody else can reach the page.
                    // On the News page the compass moves into the ••• menu (SPEC 8.1 [m31]).
                    if ChatService.iAmOwnerAccount && !newsActive {
                        ToolbarItem(placement: .topBarTrailing) { publicStoriesButton }
                    }
                    // Owner 2026-10-11: bell and add-story taken off the header ("I don't need
                    // it"); the camera on My Story's row posts now. Both views are kept below.
                    if !AppFeatures.storyList {
                        ToolbarItem(placement: .topBarTrailing) { notificationsButton }
                        ToolbarItem(placement: .topBarTrailing) { addStoryButton }
                    }
                }
                // Owner 2026-11-20: the connection line shows on the Chats header only, not here.
                // ⛔ THE SAME CALL THE CHAT LIST AND THE CALLS PAGE MAKE, placement and all — owner,
                // 2026-09-02: "make the story search bar exactly like the one on the chat list or
                // the calls page".
                //
                // ⚠️ THE PLACEMENT IS WHAT HE WAS SEEING, not the shape. This asked for
                // `.navigationBarDrawer(displayMode: .always)`, which pins the field open — and iOS
                // draws a PINNED field differently from a scrolling one: outlined on a light ground
                // rather than the filled grey the other two pages get. Two search fields in one app
                // that do not match, from one argument.
                //
                // I added `.always` off his earlier "the header must look exactly like this", where
                // the mockup showed the field sitting under a scrolled page. Matching the rest of
                // the app is the better reading of the same wish, and it is the one he has now
                // stated outright.
                .searchable(text: $search, prompt: "Search")
                .searchFieldOwnsFill()   // the grey survives the back swipe — see `SearchFieldFill`
                // ⛔ THE CHATS FIX OF 2026-09-29, HERE TOO (owner, 2026-10-11: the search field's
                // grey goes blank for the whole Back swipe). Held through the first push, as Chats
                // does, so nothing flips when the swipe back to this page ends.
                .toolbarColorScheme(path.count <= 1 ? colorScheme : nil, for: .navigationBar)
                .navigationDestination(for: GlowRoute.self) { glowDestination($0) }
                .navigationDestination(for: ChatTarget.self) { t in
                    // Same rule as the chat list's stack: the official channel is its own screen,
                    // and every chat gets a fresh ThreadView identity keyed by cid.
                    if OfficialChannel.isOfficial(t.id) {
                        OfficialChatView().id(t.id)
                    } else {
                        // Audit round 2, A35 (2026-11-26): its in-chat opens push on this stack.
                        ThreadView(cid: t.id, title: t.name, photoUrl: t.photo)
                            .id(t.id)
                            .environment(\.chatPushesInOwnStack, true)
                    }
                }
        }
        .sheet(item: $profileGroup) { g in
            NavigationStack {
                // .story source: no chat underneath → no Search/Wallpaper dead buttons.
                ContactInfoView(cid: storyCid(g.authorUid), name: g.name, photoUrl: g.photoUrl,
                                source: .story)
            }
        }
        // ⛔ AT THE TAP, BEFORE THE PICKER (his order, 2026-08-21: "the user must be informed before
        // selecting a photo or video"). Moved here with `composeStory`, because an alert without the
        // function that raises it is an alert nothing can show.
        .alert(AppLimits.storiesOffMessage, isPresented: $storiesOff) {
            Button("OK", role: .cancel) {}
        }
        // ⛔ A FAILED POST SAYS SO — owner, 2026-10-11: "I can't upload story". The strip was the
        // only thing that showed this alert, and with Glow hidden the strip is not on screen, so a
        // failure was dead silent. Same words and buttons as the strip's; only when it is not here.
        .alert("Couldn't post story", isPresented: Binding(
            // The News page's strip presents this alert itself (SPEC 8.1 [m30]).
            get: { !hasGlowGrid && !newsShowsStrip && storyBudget.uploadError != nil },
            set: { if !$0 { storyBudget.uploadError = nil } })) {
            if StoryOutbox.hasWaiting(for: AuthService.shared.uid ?? "") {
                Button("Try Again") {
                    storyBudget.uploadError = nil
                    StoryOutbox.retry(for: AuthService.shared.uid ?? "")
                }
            }
            Button("OK", role: .cancel) { storyBudget.uploadError = nil }
        } message: {
            Text(StoryOutbox.hasWaiting(for: AuthService.shared.uid ?? "")
                 ? (storyBudget.uploadError ?? "") + "\n\nIt will be tried again automatically when you're back online."
                 : storyBudget.uploadError ?? "")
        }
        .alert("That's today's limit", isPresented: $storyLimitReached) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("You've posted \(StoriesService.dailyStoryLimit) stories today. "
                 + "You can post again in \(storyBudget.dailyLimitWaitText).")
        }
        // ⛔ THE STRIP'S HIDE CONFIRMATION, SAID IN SwiftUI — the grids' Hide entry raises this
        // rather than hiding on the spot, because the strip has asked first since it was built and
        // one action must not be two different promises. `StoriesRow.confirmHide` puts up a
        // `UIAlertController` from its own presenter; a grid has none to reach for, so the same
        // alert is stated here with the same title, the same sentence and the same destructive
        // button. Change one and change both.
        //
        // ⚠️ ON THE STACK, NOT ON A GRID. Friends is one layout of this page, the "All story
        // friends" page pushed on this same stack is another, and both raise it — an alert hung on
        // either one would be missing from the other.
        .alert("Hide Stories?", isPresented: hidePrompt, presenting: hideTarget) { g in
            Button("Hide Stories", role: .destructive) {
                StoryPrefs.setHidden(g.authorUid, true)
                // What takes them off the grid — see `visibleFriends`. Animated, so the row or card
                // fades out and the ones below close up, as the folds on this page already do.
                withAnimation(.easeInOut(duration: 0.25)) { prefsTick += 1 }
            }
            Button("Cancel", role: .cancel) {}
        } message: { g in
            Text("New story updates from \(g.name.isEmpty ? "this person" : g.name) "
                 + "won't appear at the top of the stories list anymore.")
        }
        // Ask once when the page appears, so the compose button already knows the answer when it is
        // pressed rather than finding out after the picker.
        .task { await storyBudget.refreshDailyBudget() }
        // ⛔ REBUILD THE GLOWING CARDS WHEN A STORY BECOMES SEEN — owner, 2026-09-23: their rings
        // never went grey after watching, while the Friends strip's did. The strip is UIKit and
        // re-reads the flag whenever it reappears, so it self-corrected and always looked right;
        // these cards read `StoryPrefs` in their initialiser and nothing rebuilt them. See
        // `Notification.Name.storySeenChanged`, and `GlowStoriesGridView` for the same listener on
        // the full page.
        .onReceive(NotificationCenter.default.publisher(for: .storySeenChanged)) { _ in
            seenTick &+= 1
        }
        // The Glow section's rows. Keyed on the live set, so giving or receiving a glow refreshes
        // the strip without a manual reload — and re-running for an unchanged set is a no-op inside
        // the loader, so a re-render costs nothing.
        .task(id: glowKey) {
            await glowPeople.load(Array(glow.glowRelationship).sorted(), key: glowKey)
            await glowStories.load(Array(glow.glowRelationship).sorted(), key: glowKey)
        }
        // ⛔ THE FIRST RUN IS OVER THE MOMENT THE SKELETON COMES DOWN, not when the glow fetch
        // finishes. `GlowStoriesCache.write` marks it too, but that lands after two round trips per
        // person — so leaving the tab before it returned would show the skeleton all over again on
        // the next visit, which is exactly what he ruled out.
        .onChange(of: showsFirstRunSkeleton, initial: true) { _, showing in
            if !showing { GlowStoriesCache.hasEverLoaded = true }
        }
        // The floor's clock. Started once, on the first appearance, and only while the skeleton is
        // still in play — a `task` on a view that is already past it would be a timer for nothing.
        .task {
            guard !GlowStoriesCache.hasEverLoaded, !skeletonExpired else { return }
            try? await Task.sleep(for: Self.skeletonFloor)
            skeletonExpired = true
        }
    }

    @ViewBuilder private var content: some View {
        if newsActive {
            // ⛔ NEWS FIRST, AND ONLY FOR THE GATE (owner-only, newsfeed SPEC 8.1 [M56]). Its own view
            // type in an `AnyView` slice, so the long chain in `body` gains no modifier and no depth.
            // Every other account takes the branches below, which are today's page unchanged.
            newsPage
        } else if storiesOptedOut {
            // Stories switched off in Settings. The tab still exists — a tab that vanishes and
            // returns rearranges the bar under someone's thumb — and says why it is empty.
            ContentUnavailableView("Stories are off",
                                   systemImage: "circle.slash",
                                   description: Text("Turn stories back on in Settings to see them here."))
        } else if !search.trimmingCharacters(in: .whitespaces).isEmpty {
            // ⚠️ THE FIELD REPLACES THE PAGE RATHER THAN FILTERING IT IN PLACE. Friends is a UIKit
            // view that reads the repository itself, so there is no query to hand it; and a page
            // that keeps its shape while its contents shrink reads as broken anyway. One list of
            // matches, labelled by which section each came from.
            searchResults
        } else if showsFirstRunSkeleton {
            firstRunSkeleton
                .transition(.opacity)
        } else {
            // ⛔ THE ROW BEING WATCHED STAYS ON SCREEN — audit #3, and the reference app's own rule:
            // while a story is open the list scrolls, without animation, to keep the current person's
            // row visible, so the close always has its row to land on (a person paged to below the
            // fold used to drift-close). Only the list layout's rows carry these ids.
            ScrollViewReader { listProxy in
            ScrollView {
                VStack(spacing: 0) {
                    // ⚠️ A DEBUG BAND, FOR ONE BUILD ONLY — 2026-09-09. It draws nothing unless
                    // `StoryPressDebug.on`, which goes back to false in the very next build. The
                    // long press on the grids below has now been reported dead six times and every
                    // fix so far was reasoned out of the source rather than measured. These three
                    // lines say which of the three failures it actually is. See `StoryPressDebug`.
                    StoryPressDebugReadout()
                    // ⛔ FRIENDS BECOMES A GRID WHEN THERE IS NO GLOWING SECTION — his seventh
                    // reference, 2026-09-02: "when the user doesn't have Glow story, friends design
                    // like this", showing the big two-column cards filling the page.
                    //
                    // The reasoning holds up: with a Glowing grid underneath it, Friends is a strip
                    // so the two sections can both be seen. With nothing underneath, a single strip
                    // leaves most of the page empty, and the cards are the better use of it.
                    // ⛔ THE STRIP GETS A HEADING TOO — owner, 2026-09-02: "add text for friends
                    // story… and when I click it show friends' stories". The grid layout has had
                    // one since it was built; the strip layout did not, so the same section was
                    // named on one design and anonymous on the other, and only one of them could be
                    // opened in full.
                    if hasGlowGrid { sectionHeading("Friends", route: .friends) }
                    if hasGlowGrid { StoriesRow(meName: profile.me?.name ?? "You", mePhoto: profile.me?.photoUrl,
                               // HOLD THE ROW STILL WHILE A STORY IS OPEN. Watching someone's last
                               // unseen story re-sorts the row live, so their card slid out from
                               // under the close before it could land on it.
                               // ⛔ THE ORDER IS HELD FOR THE SESSION, THE RINGS ONLY WHILE THE
                               // VIEWER IS UP — owner, 2026-09-11. See
                               // `StoryDoorState.orderHeldForSession`: closing a story greys its
                               // ring at once and moves nothing; the row re-sorts when he leaves
                               // the tab and comes back, which is where the hold is dropped.
                               freezeOrder: storyDoorState.isOpen || storyDoorState.orderHeldForSession,
                               freezeRings: storyDoorState.isOpen,
                               onCompose: { composeStory() },
                               onOpen: { g in openStoryFromRow(g) },
                               onMessage: { g in openStoryChat(g) },
                               onProfile: { g in profileGroup = g },
                               onOpenUploading: { openUploadingStory() },
                               onPostedStories: { g in path.append(GlowRoute.postedStories(g.name)) })
                    } else if AppFeatures.storyList {
                        friendsList()   // owner 2026-10-11; the grid below is kept whole
                    } else {
                        friendsGrid()
                    }
                    // ⛔ GLOW SITS UNDER FRIENDS AND IS NOT MIXED INTO IT — his requirement 10,
                    // 2026-09-02: "Glowers must not be mixed into the Friends Story list". The row
                    // above is the friends row and is untouched; this is a second, separate
                    // section, which is also why it is a plain SwiftUI strip rather than a second
                    // `StoriesRow` — that row is one UIKit view with one anchor for the open/close
                    // morph, and a second instance of it would fight the first for that anchor.
                    //
                    // ⚠️ NO DISCOVER. His mockup had a Discover grid here and he removed it by name
                    // on 2026-09-02 ("no discover feature"). The file's older note said Discover was
                    // being left room to land in; that room is now Glow's.
                    if AppFeatures.glow { glowSection }   // hidden 2026-10-10
                }
            }
            .onChange(of: storyDoorState.activeSourceKey) { _, key in
                guard AppFeatures.storyList, storyDoorState.isOpen, let key, !key.isEmpty else { return }
                // ⛔ NO ANCHOR (owner, 2026-10-11, build 866: "after the story the page jumps down
                // and I get empty space"). `.center` centred the row even on a list shorter than the
                // screen, which pushed the whole list down under the search bar. Without an anchor
                // the scroll is the smallest that brings the row on screen, and a row already on
                // screen does not move the list at all.
                listProxy.scrollTo(key)
            }
            }
            // ⚠️ NO `contentMargins` DANCE HERE, AND THAT IS THE POINT OF THE MOVE. In the chat list
            // the row was drawn OUTSIDE the List and slid by hand against `chatScrollY`, with the
            // list carrying a top margin the height of the row, because a row INSIDE a list lifts as
            // one cell on a long press and each card has to lift on its own. On a page of its own it
            // is simply the first thing on the page, and all of that machinery is gone rather than
            // ported.
        }
    }

    // MARK: News (owner-only, newsfeed SPEC 8.1, stage 1)

    /// The gate (`config/features.newsFeedUsers`, read live; `newsFeedOff` turns it off) and compact
    /// width. False for everyone else, and then nothing below is ever built.
    private var newsActive: Bool {
        NewsPageRules.showsNews(isOn: NewsFeature.isOn, sizeClass: horizontalSizeClass)
    }

    /// The search field holds text. With `newsModel.searchActive` (field up, even empty, reported by
    /// the News page) the ••• menu's mode choice then applies without the morph.
    private var newsSearchHasText: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    /// The News page is drawing the stories strip (it presents its own upload alert).
    private var newsShowsStrip: Bool { newsActive && NewsPageRules.showsStrip(storiesOptedOut: storiesOptedOut) }

    /// The News page, as a slice of its own type. Search (stage 3, SPEC 8.10) runs inside the News
    /// list itself: friend story matches, then posts; the feed stays mounted under it.
    private var newsPage: AnyView {
        let showsStrip = NewsPageRules.showsStrip(storiesOptedOut: storiesOptedOut)
        return AnyView(NewsStoriesPage(
            model: newsModel,
            path: $path,
            showsStrip: showsStrip,
            searchText: search,
            actions: NewsStripActions(
                onCompose: { composeStory() },
                onOpen: { g, order in openStoryFromStrip(g, order: order) },
                onMessage: { g in openStoryChat(g) },
                onProfile: { g in profileGroup = g },
                onOpenUploading: { openUploadingStory() },
                onPostedStories: { g in path.append(GlowRoute.postedStories(g.name)) },
                onFriends: { path.append(GlowRoute.friends) })))
    }

    /// A strip card's door on the News page: the viewer walks the strip as it is drawn, so next is the
    /// card to the right (owner 2026-10-11). Same door and arguments as `openStoryFromRow` otherwise.
    private func openStoryFromStrip(_ g: StoryGroup, order: [StoryGroup]) {
        let among = NewsPageRules.storyOrder(tapped: g, isMine: g.isMine, displayed: order, id: { $0.id })
        StoryDoor.open(g, among: among, from: g.id,
                       pinned: false,
                       deliveredToMe: true,
                       onProfile: { grp in profileGroup = grp })
    }

    /// WHAT THE SEARCH FIELD FINDS: people with a live story, by name, across both sections.
    ///
    /// It searches the two things this page actually shows and nothing else. Searching the whole
    /// address book from here would answer a question the page is not asking — you are looking at
    /// stories, so you are looking for whose story to open.
    @ViewBuilder private var searchResults: some View {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        let friends = StoriesRepository.shared.others
            .filter { !StoryPrefs.isHidden($0.authorUid) && $0.name.lowercased().contains(q) }
        let glowing = (glowStories.state.value ?? [])
            .filter { $0.person.name.lowercased().contains(q) }
        // Audit #8: with Glow off its matches are never drawn, so they cannot keep this page from
        // saying "no results".
        if friends.isEmpty && (glowing.isEmpty || !AppFeatures.glow) {
            ContentUnavailableView.search(text: search)
        } else if AppFeatures.storyList {
            // ⛔ RESULTS IN THE LIST'S OWN ROWS — owner, 2026-10-11: search still showed the old
            // cards. Same row, same tap, same hold as the page; the grid branch below is kept.
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    listHeading("Friends")
                    LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                        ForEach(friends) { g in friendListRow(g) }
                    }
                }
                .padding(.bottom, 24 - StoryListRow.rowPad)
                .glowCardLongPress { listRowTarget(at: $0) }
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    if !friends.isEmpty {
                        searchGroup("Friends") {
                            ForEach(friends) { g in
                                Button { openStoryFromRow(g) } label: {
                                    GlowStoryCardView(
                                        thumbUrl: g.stories.last.map { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl } ?? "",
                                        name: g.name,
                                        authorPhoto: g.photoUrl,
                                        blurThumb: g.stories.last?.blurThumb ?? "",
                                        seen: !g.hasUnseen,
                                        rectKey: g.id)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if AppFeatures.glow, !glowing.isEmpty {   // hidden 2026-10-10
                        searchGroup("Glowing") {
                            ForEach(glowing) { c in
                                // Same split as the section this came from: the card is the story,
                                // the face on it is the person.
                                let key = "glow-\(c.person.id)"
                                Button { Task { await GlowStoryOpen.open(c.person, from: key) } } label: {
                                    GlowStoryCardView(card: c, rectKey: key) {
                                        path.append(GlowRoute.profile(c.person.id, c.person.name,
                                                                      c.person.photoUrl ?? ""))
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(.top, 12)
            }
        }
    }

    /// One labelled block of result cards, in the same grid the sections themselves use.
    @ViewBuilder private func searchGroup<C: View>(_ title: String,
                                                   @ViewBuilder cards: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Self.sectionTitle)
                .padding(.horizontal, GlowStoryCardView.margin)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: GlowStoryCardView.gutter),
                                GridItem(.flexible(), spacing: GlowStoryCardView.gutter)],
                      spacing: GlowStoryCardView.gutter) {
                cards()
            }
            .padding(.horizontal, GlowStoryCardView.margin)
        }
    }

    /// Is there a Glowing grid below? Decides whether Friends is a strip or a grid.
    ///
    /// ⛔ ASKS THE RELATIONSHIP, NOT THE LOADER — his report, 2026-09-02: "first time I click story
    /// tab it's showing this, after refreshing it's showing glowing stories".
    ///
    /// ⚠️ THE BUG WAS THAT THIS ANSWERED A QUESTION ABOUT PICTURES. It read the loaded CARDS, which
    /// are empty for the moment the fetch takes — so the first frame decided "no Glowing section",
    /// drew Friends as the full-page grid, and then flipped the ENTIRE page to a strip plus a grid
    /// when the cards landed. A layout that changes shape after its data arrives is the worst kind
    /// of flicker: it is not a spinner replaced by content, it is one design replaced by another.
    ///
    /// `glowRelationship` is known synchronously off two listeners, so from the very first frame
    /// the page knows which of the two shapes it is — and the cards then simply fill into a grid
    /// that was always going to be there. This is the same rule the chat list follows about its
    /// own skeleton: decide the layout on what you know, fill it with what arrives.
    ///
    /// ⛔ AND THE ANSWER IT ARRIVES AT COUNTS — owner, 2026-09-05, with two grey boxes on his screen:
    /// "when user doesn't have glowing story it's showing skeleton screen… when it's empty it's
    /// empty, friends story make full".
    ///
    /// ⚠️ THE SKELETON WAS THE *LOADING* STATE AND NOTHING EVER TOOK IT DOWN. `glowSection` drew it
    /// on `cards.isEmpty`, and `cards` is `state.value ?? []` — which is empty both while the fetch
    /// is in flight AND when the fetch has come back with nothing. Those are not the same fact.
    /// Somebody with a Glow whose glows have simply not posted anything sat under two grey
    /// rectangles for ever, because there was no story coming to replace them.
    ///
    /// `GlowLoad` has always been able to tell the difference; this just asks it. The distinction
    /// also keeps the flicker fix above intact rather than trading one report for the other:
    ///
    ///   • no relationship            → false from the first frame, as before. No flip.
    ///   • relationship, loading      → TRUE, so the strip and the skeletons hold the space. This is
    ///                                  the case his 2026-09-02 report was about, and it still
    ///                                  behaves the way that fix made it behave.
    ///   • relationship, loaded, full → TRUE, and it was already TRUE a moment ago. No flip.
    ///   • relationship, loaded, EMPTY → false. The section goes, and Friends takes the whole page.
    ///   • failed                     → false. Two grey boxes are a worse answer to a failed fetch
    ///                                  than simply not claiming there is a section.
    ///
    /// The last two are the only shape change, it happens once when the load settles, and it is the
    /// one he asked for. There is no way to have it without a change of shape short of holding the
    /// whole page back until the glow fetch returns, which would delay Friends for everybody to
    /// spare this case.
    /// ⛔ THE SKELETON IS FOR THE FIRST OPEN AND NOTHING ELSE — owner's spec, 2026-09-11: "use this
    /// skeleton only the first time the user opens the Stories page… Important: do NOT show this
    /// skeleton every time. The skeleton should not appear on every Stories refresh or every time
    /// the user returns to the page."
    ///
    /// ⚠️ "FIRST TIME" IS A FACT ABOUT THE DEVICE, NOT ABOUT THIS VIEW. A `@State` flag would be
    /// true again every time SwiftUI rebuilt the page — switching tabs is enough — which is exactly
    /// the "every time you return" he is ruling out. `GlowStoriesCache.hasEverLoaded` is written to
    /// disk the first time a load finishes, so the second open of the app is already not the first.
    ///
    /// ⚠️ AND IT ONLY STANDS WHILE THE SHAPE IS GENUINELY UNKNOWN. Both questions the page asks —
    /// are there Glowing people, are there Friends stories — have a "not answered yet" state of
    /// their own (`GlowService.hasLoaded`, `StoriesRepository.didLoad`). The skeleton is up while
    /// either is unanswered and comes down the moment both are, which is what stops it outliving
    /// the data on a slow connection.
    private var showsFirstRunSkeleton: Bool {
        guard !GlowStoriesCache.hasEverLoaded else { return false }
        // ⛔ IT COMES DOWN ON FAILURE AND ON A CLOCK — his report, 2026-09-16: "fix story skeleton
        // loading never", with four grey cards that never resolved and a real page holding one
        // Add Story tile.
        //
        // ⚠️ THE TWO FLAGS BELOW HAVE NO FAILURE STATE BETWEEN THEM, WHICH IS THE BUG.
        // `GlowService` sets `hasFailed` on a listener error and deliberately leaves `hasLoaded`
        // FALSE — its own comment says an empty set that means "refused" must not be read as "no
        // people", and that is right. But this condition only ever asked `hasLoaded`, so a refused
        // listener, a rules denial or an offline start left it false for ever with nothing able to
        // notice. The skeleton is not a loading state in that case, it is a dead end.
        //
        // Failure answers the question this screen is actually asking. "Do I know the shape of this
        // page" is answered by a refusal as much as by data: we know we are not going to find out,
        // so draw the page and let the sections show their own empty or error states.
        if glow.hasFailed { return false }
        // ⚠️ AND A FLOOR UNDER BOTH, because the failure path above only covers the errors somebody
        // reported. A listener that never calls back at all — dropped socket, a `rebuild()` that
        // returned early on a guard, a server that never answers — reports neither loaded nor
        // failed, and this screen would wait on it for the life of the process. Nothing about a
        // first-run skeleton is worth more than a couple of seconds; after that an honest empty page
        // beats a grey one that is lying about still working.
        if skeletonExpired { return false }
        // ⛔ IT WAITS FOR THE LAYOUT, NOT FOR THE CONTENT — owner, 2026-09-11, minutes after the
        // first build of it: "skeleton loading in story is taking more time, fix."
        //
        // ⚠️ `glowStories.state.isLoading` WAS IN THIS CONDITION AND IS THE WHOLE OF THAT REPORT.
        // That loader does two round trips PER PERSON, one after another, so on a first run with
        // eight glow people it stays `.loading` for sixteen sequential requests — and the skeleton
        // was covering every one of them. His own spec is narrower than that: the skeleton is for
        // "while the system is determining whether the user has Glowing avatars and whether Friends
        // Stories are available", which is a question about the SHAPE of the page.
        //
        // Both of those are answered by the two flags below, and `hasGlowGrid` already knows what to
        // draw while the glow fetch is still running — it returns true for `.loading` whenever there
        // is a relationship at all. So the skeleton now comes down as soon as the page knows its own
        // shape, and the Glowing cards fill in behind it, which is both his spec and the fast thing.
        return !glow.hasLoaded || !StoriesRepository.shared.didLoad
    }

    /// The grey cards he photographed: the Friends heading, then two columns of plain rounded
    /// rectangles at the card's own aspect.
    ///
    /// ⚠️ NO SHIMMER AND NO PULSE, DELIBERATELY — "make sure the cache and loading logic do not
    /// cause unnecessary skeleton animations, flickering, or rebuilding of the Stories layout". A
    /// moving skeleton that is up for a third of a second reads as a flash, and this one should be
    /// up for about that long. Flat grey is also exactly what his screenshot shows.
    private var firstRunSkeleton: some View {
        ScrollView {
            VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Text("Friends").font(Self.sectionTitle).foregroundStyle(.primary)
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, GlowStoryCardView.margin)
                .padding(.top, 14)
                .padding(.bottom, 8)
                // The real grid's own geometry, so the cards do not move when they arrive — which
                // is the "rebuilding of the Stories layout" half of his note.
                LazyVGrid(columns: [GridItem(.flexible(), spacing: GlowStoryCardView.gutter),
                                    GridItem(.flexible(), spacing: GlowStoryCardView.gutter)],
                          spacing: GlowStoryCardView.gutter) {
                    // ⛔ THE FIRST TILE IS HIS, AND IT IS REAL — his report, 2026-09-16: "fix story
                    // showing skeleton instead of showing my profile image", with the grey grid and
                    // the page it resolves into side by side.
                    //
                    // ⚠️ A SKELETON SHOULD ONLY STAND IN FOR WHAT IS NOT KNOWN YET, and this one was
                    // covering something we hold locally. The Add Story card is always first, always
                    // ours, and its face is `ProfileStore.me.photoUrl` — no listener, no round trip.
                    // Greying it out was inventing uncertainty about the one tile on the page that
                    // has none, and it is why his four grey cards resolved into a single real one.
                    //
                    // Same card as the grid below builds, not a copy: same face, ring, badge, corner
                    // and aspect, so nothing about it moves or redraws when the load lands.
                    Button { composeStory() } label: {
                        GlowStoryCardView(thumbUrl: "",
                                          name: "Add Story",
                                          authorPhoto: profile.me?.photoUrl,
                                          isMine: true,
                                          isAdd: true)
                    }
                    .buttonStyle(.plain)
                    // ⚠️ THREE, NOT FOUR. The grid is two columns, so three placeholders beside a
                    // real tile fill the same two rows the four used to.
                    ForEach(0..<3, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: GlowStoryCardView.corner, style: .continuous)
                            .fill(Color(.systemGray6))
                            .aspectRatio(GlowStoryCardView.aspect, contentMode: .fit)
                            // The placeholders are not content; the real card above them is.
                            .allowsHitTesting(false)
                    }
                }
                .padding(.horizontal, GlowStoryCardView.margin)
            }
        }
    }

    private var hasGlowGrid: Bool {
        guard AppFeatures.glow else { return false }   // hidden 2026-10-10: Friends is the grid then
        guard !glow.glowRelationship.isEmpty else { return false }
        switch glowStories.state {
        case .loading:          return true
        case .loaded(let c):    return !c.isEmpty
        case .failed:           return false
        }
    }

    /// FRIENDS AS A GRID — the layout when nothing sits under it. Same card as Glowing.
    ///
    /// ⚠️ THIS IS A SECOND WAY OF DRAWING FRIENDS' STORIES, and this file's own header warns against
    /// exactly that: `StoriesRow` is one UIKit view that owns the card, its long press, and the
    /// ANCHOR the open/close morph flies from. These cards have no anchor registered, so opening one
    /// gets `StoryDoor`'s plain presentation rather than the morph out of the tapped card.
    ///
    /// It is built this way deliberately and the cost is stated rather than hidden: the alternative
    /// is teaching the UIKit row a second layout, which is a much larger change to the one file this
    /// app has been most often burned by. If the missing morph reads wrong on his phone, the fix is
    /// to register these cards with `StoryCardMorph` — not to reimplement the row.
    /// - Parameter showsHeading: false on the page the heading itself opens — a nav bar already
    ///   says "Friends" there, and a second one under it is the same word twice.
    @ViewBuilder private func friendsGrid(showsHeading: Bool = true) -> some View {
        let groups = visibleFriends
        // 0, matching the Glowing section — the heading carries its own 8 below.
        VStack(alignment: .leading, spacing: 0) {
            if showsHeading { sectionHeading("Friends", route: .friends) }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: GlowStoryCardView.gutter),
                                GridItem(.flexible(), spacing: GlowStoryCardView.gutter)],
                      spacing: GlowStoryCardView.gutter) {
                // My own card first, wearing the ⊕ — his reference puts My Story at the front of
                // the grid exactly as it is at the front of the strip.
                // ⚠️ THE KEY IS THE GROUP'S OWN ID because `openStoryFromRow` opens `from: g.id`,
                // and it does not collide with the UIKit row's identical key: this grid is the
                // layout used INSTEAD of that row, never beside it.
                if let mine = StoriesRepository.shared.mine, let newest = mine.stories.last {
                    Button { openStoryFromRow(mine) } label: {
                        GlowStoryCardView(thumbUrl: newest.thumbUrl.isEmpty ? newest.mediaUrl : newest.thumbUrl,
                                          name: "My Story",
                                          authorPhoto: profile.me?.photoUrl,
                                          isMine: true,
                                          blurThumb: newest.blurThumb,
                                          seen: !mine.hasUnseen,
                                          rectKey: mine.id,
                                          // ⛔ THE + ADDS A STORY — owner, 2026-10-10: tapping the
                                          // + on my own card did nothing new; the card still
                                          // opens my story, the face and + open the composer.
                                          onAvatarTap: { composeStory() })
                    }
                    .buttonStyle(.plain)
                } else {
                    // ⛔ AND WHEN THERE IS NO STORY YET, THE SAME CARD IS THE WAY TO POST ONE —
                    // owner, 2026-09-11, on a fresh account: "when i create new account, add story
                    // card is not appearing".
                    //
                    // ⚠️ THE GRID HAD NO DOOR TO THE COMPOSER AT ALL. The branch above is gated on
                    // `mine` AND on that group holding a story, which is exactly the state a new
                    // account is not in — so the page drew its "Friends" heading over nothing, with
                    // no way to post from the screen whose whole purpose is posting. The UIKit strip
                    // has always had its compose card (`onCompose`), and this grid is the layout
                    // used INSTEAD of that strip, so losing it here lost it outright.
                    //
                    // It is deliberately the same card rather than a second design: same face, ring,
                    // badge, corner and aspect as the My Story card it becomes the moment something
                    // is posted, so the page does not change shape when the first story lands.
                    Button { composeStory() } label: {
                        GlowStoryCardView(thumbUrl: "",
                                          name: "Add Story",
                                          authorPhoto: profile.me?.photoUrl,
                                          isMine: true,
                                          isAdd: true)
                    }
                    .buttonStyle(.plain)
                }
                ForEach(groups) { g in
                    Button { openStoryFromRow(g) } label: {
                        GlowStoryCardView(
                            thumbUrl: g.stories.last.map { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl } ?? "",
                            name: g.name,
                            authorPhoto: g.photoUrl,
                            blurThumb: g.stories.last?.blurThumb ?? "",
                            seen: !g.hasUnseen,
                            rectKey: g.id)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, GlowStoryCardView.margin)
            // ⛔ THE HOLD, WHICH THIS LAYOUT HAS NEVER HAD — owner, 2026-09-05: a long press does
            // nothing on the grids. The press itself was written and left unattached; this is its
            // call site. Same menu as the strip's cards, so the layout a person is looking at does
            // not change what a hold on their card offers. See `GlowCardPress`.
            .glowCardLongPress { friendsGridTarget(at: $0) }
        }
        .padding(.top, 4)
    }

    /// Which of the three My Story rows the list shows: 0 uploading, 1 posted, 2 Add Story. The same
    /// test as the branches in `friendsList`, so the crossfade fires exactly when the row changes.
    private var myRowPhase: Int {
        if storyBudget.uploading { return 0 }
        return StoriesRepository.shared.mine?.stories.isEmpty == false ? 1 : 2
    }

    /// FRIENDS AS A LIST — owner, 2026-10-11, the layout on his screenshot. See `StoryListRow`.
    /// Same doors as the grid: a tap opens the story, a hold opens the same menu, the camera on my
    /// own row opens the composer. The picture registers under the group's id, so the morph and the
    /// hold find it exactly as they find a grid card.
    @ViewBuilder private func friendsList() -> some View {
        let groups = heldOrdered(visibleFriends)
        let _ = minuteTick   // re-read once a minute so "Xm ago" moves (audit #16)
        VStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
            // ⛔ "MY STORY ›" OPENS POSTED STORIES — owner, 2026-10-11, with the reference: a
            // heading over my own row, and tapping it opens the page of everything I have posted.
            Button {
                path.append(GlowRoute.postedStories(StoriesRepository.shared.mine?.name
                                                    ?? profile.me?.name ?? "My Story"))
            } label: {
                HStack(spacing: 6) {
                    Text("My Story")
                        .font(.system(size: 17, weight: .semibold))
                    // Grey, the Viewed Stories arrow's colour (owner, 2026-10-11).
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(Self.listHeadingColor)
                .padding(.horizontal, StoryListRow.margin)
                .padding(.top, 8)
                .padding(.bottom, 0)   // the row below brings its own 12
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Posted Stories")
            // ONE SLOT, THREE ROWS: Uploading, posted, Add Story. A ZStack so the handover is a
            // crossfade in place (0.3s, the chat-list strip's `applyMyCard`), not two rows stacked
            // for the length of the fade. Only a change of row animates; see `myRowPhase`.
            ZStack(alignment: .topLeading) {
            if storyBudget.uploading {
                // ⛔ THE SAME STACK THROUGH A SEND — owner, 2026-10-11, with the reference app's own My
                // Story cell as the model: its stack is its two NEWEST stories, and a story still
                // sending is one of them from the moment it is posted. This row used to be replaced
                // by a one-picture card (grey until the new thumbnail decoded) and then swapped back,
                // so the stack vanished for the whole upload and jumped on the way out.
                //
                // Newest first: the posts in the air (newest last in `inFlight`), then what is
                // already posted. Front = the newest that HAS a picture; behind it, the next one.
                // A post whose thumbnail is not decoded yet simply waits its turn, so nothing is grey
                // while anything at all can be shown.
                let pending = storyBudget.inFlight.compactMap(\.image)
                // Not the posts still on their cards: one that has just landed is in `mine` before
                // its card goes, and a first single story stacked behind itself (owner 2026-10-16).
                let landing = Set(storyBudget.inFlight.flatMap(\.docIds))
                let posted = (StoriesRepository.shared.mine?.stories ?? []).filter { !landing.contains($0.id) }
                let postedURL: (Story) -> String = { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl }
                let frontPosted = pending.isEmpty ? posted.last : nil
                let backPosted: Story? = pending.count >= 2 ? nil
                    : pending.count == 1 ? posted.last
                    : (posted.count >= 2 ? posted[posted.count - 2] : nil)
                Button { openUploadingStory() } label: {
                    StoryListRow(thumbUrl: frontPosted.map(postedURL) ?? "",
                                 blurThumb: frontPosted?.blurThumb ?? "",
                                 title: "My Story",
                                 subtitle: storyBudget.uploadPhase == .preparing ? "Preparing…" : "Uploading…",
                                 authorName: profile.me?.name ?? "You",
                                 authorPhoto: profile.me?.photoUrl,
                                 isUploading: true,
                                 uploadingImage: pending.last,
                                 backImage: pending.count >= 2 ? pending[pending.count - 2] : nil,
                                 backThumbUrl: backPosted.map(postedURL) ?? "",
                                 backBlurThumb: backPosted?.blurThumb ?? "",
                                 rectKey: StoryDoor.uploadingSourceKey,   // audit #13: the door's anchor
                                 onCamera: { composeStory() })
                }
                .buttonStyle(.plain)
            } else if let mine = StoriesRepository.shared.mine, let newest = mine.stories.last {
                Button { openStoryFromRow(mine) } label: {
                    StoryListRow(thumbUrl: newest.thumbUrl.isEmpty ? newest.mediaUrl : newest.thumbUrl,
                                 blurThumb: newest.blurThumb,
                                 title: "My Story",
                                 subtitle: StoryListRow.ago(newest.createdAt),
                                 authorName: profile.me?.name ?? "You",
                                 authorPhoto: profile.me?.photoUrl,
                                 seen: !mine.hasUnseen,
                                 seenFlags: StoryPrefs.seenFlags(mine.stories, upTo: mine.lastViewedAt),
                                 // The stack, once there are two or more stories.
                                 backThumbUrl: mine.stories.count > 1
                                     ? mine.stories[mine.stories.count - 2].thumbUrl.isEmpty
                                         ? mine.stories[mine.stories.count - 2].mediaUrl
                                         : mine.stories[mine.stories.count - 2].thumbUrl
                                     : "",
                                 backBlurThumb: mine.stories.count > 1 ? mine.stories[mine.stories.count - 2].blurThumb : "",
                                 rectKey: mine.id,
                                 onCamera: { composeStory() },
                                 pressKey: StoryListRow.pressKey(mine.id))
                }
                .buttonStyle(.plain)
            } else {
                Button { composeStory() } label: {
                    StoryListRow(thumbUrl: "", title: "Add Story",
                                 subtitle: "Disappears after 24 hours",
                                 authorName: profile.me?.name ?? "You",
                                 authorPhoto: profile.me?.photoUrl,
                                 addBadge: true,
                                 seen: true,
                                 rectKey: Self.addRowKey,   // the lift's picture — see `listLift`
                                 onCamera: { composeStory() },
                                 pressKey: StoryListRow.pressKey(Self.addRowKey))
                }
                .buttonStyle(.plain)
            }
            }
            .animation(.easeInOut(duration: 0.3), value: myRowPhase)

            // ⛔ VIEWED UPDATES, A SECOND LIST — owner, 2026-10-11, with the reference: a person
            // moves under "Viewed updates" once every story of theirs is watched, and the section
            // only exists while somebody is in it. It folds on its chevron.
            // ⚠️ THE SPLIT IS HELD WHILE A STORY IS OPEN AND FOR THE SESSION, the same rule the strip
            // keeps (`StoryDoorState.orderHeldForSession`): closing a story greys its ring and moves
            // nothing; the row changes section when he leaves the tab and comes back.
            let viewed = groups.filter { g in viewedHold.map { held in held.contains(g.id) } ?? !g.hasUnseen }
            let recent = groups.filter { g in !viewed.contains { $0.id == g.id } }
            if !recent.isEmpty {
                listHeading("Recent Stories")
                LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                    ForEach(recent) { g in friendListRow(g) }
                }
            }
            if !viewed.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) { viewedCollapsed.toggle() }
                } label: {
                    // The arrow right after the words, as My Story's is (owner, 2026-10-11).
                    HStack(spacing: 6) {
                        Text("Viewed Stories")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Self.listHeadingColor)
                        Image(systemName: "chevron.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(viewedCollapsed ? 180 : 0))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, StoryListRow.margin)
                    .padding(.top, 16)
                    .padding(.bottom, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(viewedCollapsed ? "Show viewed stories" : "Hide viewed stories")
                if !viewedCollapsed {
                    LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                        ForEach(viewed) { g in friendListRow(g) }
                    }
                }
            }
            // ⛔ HIDDEN STORIES, A THIRD LIST (owner, 2026-10-11, the reference's "Hidden updates"):
            // the people whose stories he hid, only while there is one, dimmed, folding on its
            // chevron like Viewed Stories. Their stories still open from here.
            let hidden = hiddenFriends
            if !hidden.isEmpty {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) { hiddenCollapsed.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("Hidden Stories")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Self.listHeadingColor)
                        Image(systemName: "chevron.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(hiddenCollapsed ? 180 : 0))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, StoryListRow.margin)
                    .padding(.top, 16)
                    .padding(.bottom, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(hiddenCollapsed ? "Show hidden stories" : "Hide hidden stories")
                if !hiddenCollapsed {
                    LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                        ForEach(hidden) { g in friendListRow(g).opacity(0.45) }
                    }
                }
            }
        }
        .padding(.top, 12 - StoryListRow.rowPad)
        .padding(.bottom, 24 - StoryListRow.rowPad)
        // The hold is latched on the page now — see the `.onChange` in `body` (audit #5).
        .glowCardLongPress { listRowTarget(at: $0) }
    }

    /// Owner 2026-10-11: the section headings were grey; "white but not too white, soft white".
    /// The primary text colour at 85%, so dark mode gets a soft white and light mode a soft black.
    /// Owner, later the same day: "this text looks too white, make it dark white" — 70%.
    private static let listHeadingColor = Color.primary.opacity(0.7)

    /// The friends in the order the list draws them: Recent Stories, then Viewed Stories — the same
    /// split, held the same way (`viewedHold`), as `friendsList`.
    private func listDisplayOrder() -> [StoryGroup] {
        let groups = heldOrdered(visibleFriends)
        let viewed = groups.filter { g in viewedHold.map { $0.contains(g.id) } ?? !g.hasUnseen }
        let viewedIds = Set(viewed.map(\.id))
        // Audit #3: a collapsed Viewed section has no rows on screen, so the viewer does not walk
        // into it — it walks the page as drawn, and a close always has its row to land on.
        return groups.filter { !viewedIds.contains($0.id) } + (viewedCollapsed ? [] : viewed)
    }

    /// The groups in the held order while a story session holds the page (audit #2); as they come
    /// otherwise. Anyone not in the snapshot (posted meanwhile) goes first.
    private func heldOrdered(_ groups: [StoryGroup]) -> [StoryGroup] {
        guard let order = heldOrder else { return groups }
        let index = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
        return groups.sorted { (index[$0.id] ?? -1) < (index[$1.id] ?? -1) }
    }

    /// The friends the search field is showing, in its own order (audit #4).
    private var searchMatches: [StoryGroup] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        return StoriesRepository.shared.others
            .filter { !StoryPrefs.isHidden($0.authorUid) && $0.name.lowercased().contains(q) }
    }

    private func listHeading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(Self.listHeadingColor)
            .padding(.horizontal, StoryListRow.margin)
            // The rows carry 12 of padding each side now (`StoryListRow.rowPad`) and the stack
            // has no spacing; 16 above and 4 below put the heading exactly where it was.
            .padding(.top, 16)
            .padding(.bottom, 4)
    }

    private func friendListRow(_ g: StoryGroup) -> some View {
        Button { openStoryFromRow(g) } label: {
            StoryListRow(thumbUrl: g.stories.last.map { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl } ?? "",
                         blurThumb: g.stories.last?.blurThumb ?? "",
                         title: g.name,
                         subtitle: StoryListRow.subtitle(g),
                         authorName: g.name,
                         authorPhoto: g.photoUrl,
                         badgeUid: g.authorUid,
                         seen: !g.hasUnseen,
                         seenFlags: StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt),
                         rectKey: g.id,
                         pressKey: StoryListRow.pressKey(g.id),
                         squircle: g.groupConvId.map(Conversation.Right.isChannel) ?? false)
        }
        .buttonStyle(.plain)
        .id(g.id)   // the scroll target while its story is open (audit #3)
    }

    /// The list's long press: the WHOLE ROW under the finger, not just its picture. Same menus as
    /// the grid and the strip.
    /// The Add Story row's press key — there is no group yet, so no group id to use.
    static let addRowKey = "me-add"

    private func listRowTarget(at p: CGPoint) -> StoryMenuTarget? {
        // ⛔ THE ADD STORY ROW HOLDS TOO — owner, 2026-10-11: "long press my story is not
        // working". With nothing posted it offers My Story's own two entries.
        if StoriesRepository.shared.mine?.stories.isEmpty ?? true,
           let t = listLift(row: Self.addRowKey, title: "Add Story", subtitle: "Disappears after 24 hours",
                            badge: true, at: p, actions: [
                CMAction(title: "Add Story", icon: "ic_stories") { composeStory() },
                CMAction(title: "Posted Stories", icon: "circle.dashed") {
                    path.append(GlowRoute.postedStories(profile.me?.name ?? "My Story"))
                }]) {
            return t
        }
        if let mine = StoriesRepository.shared.mine, let newest = mine.stories.last,
           let t = listLift(row: mine.id, title: "My Story", subtitle: StoryListRow.ago(newest.createdAt),
                            badge: false, at: p, actions: myStoryActions(mine)) {
            return t
        }
        for g in visibleFriends {
            if let t = listLift(row: g.id, title: g.name,
                                subtitle: StoryListRow.subtitle(g),
                                badge: false, badgeUid: g.authorUid, at: p, actions: friendActions(g)) { return t }
        }
        // Hidden Stories rows: the menu the archive page's strip had, which is where unhiding lived
        // until that strip went (owner, 2026-10-11) — the friend menu with Unhide in Hide's place.
        for g in hiddenFriends {
            if let t = listLift(row: g.id, title: g.name,
                                subtitle: StoryListRow.subtitle(g),
                                badge: false, badgeUid: g.authorUid, at: p,
                                // "Show Stories" (owner 2026-12-03): the same words and toast + Undo
                                // everywhere; the tick it bumps moves the row back up, animated.
                                actions: hiddenActions(g)) { return t }
        }
        return nil
    }

    /// The press is answered by the WHOLE ROW; what lifts is the picture WITH its face (or + badge)
    /// and the name and time beside it — owner, 2026-10-11: lifting the row showed a white panel in
    /// light mode, and lifting the picture alone took the face and the name away. The picture and
    /// face are one window crop cut to their two shapes (`StoryMenuTarget.liftShape`), transparent
    /// between them; the text is drawn fresh on a clear background (`labelImage`), so no page colour
    /// rides along anywhere.
    private func listLift(row id: String, title: String, subtitle: String, badge: Bool, badgeUid: String? = nil,
                          at p: CGPoint, actions: [CMAction]) -> StoryMenuTarget? {
        // Main-thread by construction (a UIKit gesture callback) — same assertion as `GlowCardPress`.
        MainActor.assumeIsolated { () -> StoryMenuTarget? in
            // ⛔ ONLY ROWS THAT ARE ON SCREEN — audit #1: `liveRect` falls back to the last rectangle
            // ever written, so rows hidden by a search, a collapsed section or the uploading swap
            // still "contained" the finger and lifted the wrong person's menu. `liveViewRect` asks
            // the row's own view and answers nothing when it is gone.
            let rowKey = MediaOpenRects.key(.storyRow, StoryListRow.pressKey(id))
            guard let r = MediaOpenRects.liveViewRect(rowKey), r.contains(p) else { return nil }
            let picKey = MediaOpenRects.key(.storyRow, id)
            guard let pic = MediaOpenRects.liveViewRect(picKey) else { return nil }
            let d = badge ? StoryListRow.badgeDiameter : StoryListRow.faceDiameter
            let hang = badge ? StoryListRow.badgeHang : StoryListRow.faceHang
            let face = CGRect(x: pic.maxX + hang.width - d, y: pic.maxY + hang.height - d, width: d, height: d)
            // Audit #12: my own stacked row lifts its back card too (it is hidden with the stack).
            // Its place and turn are the row's own numbers (`StoryListRow.thumbStack`).
            let mine = StoriesRepository.shared.mine
            let stacked = mine?.id == id && (mine?.stories.count ?? 0) > 1
            let k = StoryListRow.thumbSize.height / 84
            let back = CGRect(x: pic.minX - 8 * k, y: pic.minY + 4 * k, width: 43 * k, height: 64 * k)
            let backTurn = CGAffineTransform(translationX: back.midX, y: back.midY)
                .rotated(by: -0.18168878)
                .translatedBy(x: -back.midX, y: -back.midY)
            let backPath = UIBezierPath(roundedRect: back, cornerRadius: 6 * k)
            backPath.apply(backTurn)
            var rect = pic.union(face)
            if stacked { rect = rect.union(backPath.bounds) }
            let shape = UIBezierPath(roundedRect: pic.offsetBy(dx: -rect.minX, dy: -rect.minY),
                                     cornerRadius: StoryListRow.corner)
            shape.append(UIBezierPath(ovalIn: face.offsetBy(dx: -rect.minX, dy: -rect.minY)))
            if stacked {
                backPath.apply(CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                shape.append(backPath)
            }

            var labelRect: CGRect?
            var labelImage: UIImage?
            let textKey = MediaOpenRects.key(.storyRow, StoryListRow.textKey(id))
            if let tr = MediaOpenRects.liveViewRect(textKey) {
                let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                let dark = scene?.windows.first?.traitCollection.userInterfaceStyle == .dark
                let renderer = ImageRenderer(content: StoryListRow.textBlock(title: title, subtitle: subtitle, badgeUid: badgeUid)
                    .frame(width: tr.width, height: tr.height, alignment: .leading)
                    .environment(\.colorScheme, dark ? .dark : .light))
                renderer.scale = scene?.screen.scale ?? 3
                if let img = renderer.uiImage { labelRect = tr; labelImage = img }
            }
            return StoryMenuTarget(key: picKey, rect: rect, actions: actions, labelRect: labelRect,
                                   cornerRadius: StoryListRow.corner, liftShape: shape, labelImage: labelImage)
        }
    }

    // MARK: - Glow

    /// ⛔ "GLOWING", A TWO-COLUMN GRID OF STORY CARDS — his sixth reference, 2026-09-02. My first
    /// pass was a horizontal strip of avatars, which is the FRIENDS row's language and wrong here:
    /// the friends row is a queue of people you already know, so a face is enough to pick one out.
    /// Glowing is people you may not know at all, and the picture is what makes one worth opening.
    /// Big cards, the story's own image, the author's name and face on it.
    ///
    /// It also takes the exact place the Discover grid used to occupy, which is why the grid shape
    /// is the one that already suited this page.
    @ViewBuilder private var glowSection: some View {
        let cards = glowStories.state.value ?? []
        // Present from the first frame whenever there IS a relationship — see `hasGlowGrid`. The
        // cards fill in underneath the heading rather than the heading appearing after them, so
        // the page never changes shape once it is on screen.
        if hasGlowGrid {
            // 0 — the heading owns the 8 under its own words now, and anything here is added on top
            // of it. See `sectionHeading`.
            VStack(alignment: .leading, spacing: 0) {
                sectionHeading("Glowing", route: .stories)

                LazyVGrid(columns: [GridItem(.flexible(), spacing: GlowStoryCardView.gutter),
                                    GridItem(.flexible(), spacing: GlowStoryCardView.gutter)],
                          spacing: GlowStoryCardView.gutter) {
                    if cards.isEmpty {
                        // Two empty cards while the pictures are fetched. They hold exactly the
                        // space the real ones will take, so nothing under them moves when they
                        // land — a placeholder that is a different size is just a slower jump.
                        //
                        // ⚠️ THIS BRANCH IS NOW ONLY REACHABLE WHILE THE LOAD IS IN FLIGHT, and that
                        // is the whole of his 2026-09-05 fix. `cards` is `state.value ?? []`, which
                        // is also empty when the fetch has RETURNED with nothing — and this used to
                        // draw the same two grey boxes for that, for ever, because no story was
                        // coming to replace them. `hasGlowGrid` now collapses the section on a
                        // loaded-empty or failed result, so by the time control reaches here the
                        // only reason `cards` can be empty is that the answer has not arrived yet.
                        // Do not "simplify" this by reading `cards.isEmpty` on its own again.
                        ForEach(0..<2, id: \.self) { _ in
                            Color.primary.opacity(0.08)
                                .aspectRatio(GlowStoryCardView.aspect, contentMode: .fit)
                                .clipShape(RoundedRectangle(cornerRadius: GlowStoryCardView.corner,
                                                            style: .continuous))
                        }
                    } else {
                        ForEach(cards) { c in
                            // THE CARD OPENS THE STORY — his correction, 2026-09-02: "when I click
                            // story glowing, open story, don't open profile". The FACE on it opens
                            // the person; see `GlowStoryCardView.onAvatarTap`.
                            // ⚠️ A KEY OF ITS OWN, NOT the person's bare uid. The UIKit friends row
                            // registers `key(.storyRow, <uid>)` for ITS cards, and a friend you
                            // also have a Glow with would be two views claiming one key — the
                            // flight would land on whichever reported last.
                            let key = "glow-\(c.person.id)"
                            Button {
                                Task { await GlowStoryOpen.open(c.person, from: key) }
                            } label: {
                                GlowStoryCardView(card: c, rectKey: key) {
                                    path.append(GlowRoute.profile(c.person.id, c.person.name,
                                                                  c.person.photoUrl ?? ""))
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal, GlowStoryCardView.margin)
                // ⛔ THE HOLD ON A GLOWING CARD — owner, 2026-09-05: a long press does nothing here.
                // The placeholder branch above registers no rects at all, so while the pictures are
                // still coming a press finds no card and returns — which is the right answer for two
                // grey boxes. See `GlowCardPress` for why this is a `.background` and not a
                // `.contextMenu`.
                .glowCardLongPress { glowGridTarget(at: $0) }
                // ⛔ 10 BETWEEN THE HEADING AND THE FIRST CARD — owner, 2026-09-05, with that gap
                // ringed: "add space between the Glowing text and the story".
                //
                // ⚠️ HERE AND NOT IN `sectionHeading`, WHICH IS THE WHOLE POINT. That heading's 14
                // above and 8 below are the chat list's own numbers, taken from the reference app's
                // source on his instruction, and Friends wears the same heading — moving them would
                // change a heading he has already settled and drag the other section with it.
                //
                // 10 IS NOT A TASTE, IT IS THE NUMBER THE FRIENDS SECTION ALREADY HAS. The strip
                // under the Friends heading carries `StoryRowMetrics.vPad` = 10 of its own air above
                // its cards, so a friend's card starts 8 + 10 = 18 below the word. The Glowing grid
                // had no such inset, so its cards started at 8 — and two sections whose headings sit
                // at different heights above their own content is exactly what he was looking at.
                // With this the two are identical, and the number came off the page rather than out
                // of my eye.
                //
                // ⚠️ NOT ADDED TO THE `VStack`'s SPACING, which is 0 deliberately (see the note
                // below): spacing there would also push the section away from what is above it.
                .padding(.top, 10)
            }
            // ⛔ NOTHING — owner, 2026-09-02: "Glowing, copy the spacing from the chat list's Chats
            // text; use the top and bottom it uses".
            //
            // The chat list's headings carry 14 above and 8 below and NOTHING else: its list margin
            // is 0 and its section spacing is 0, which is the reference app's rule read from source
            // ("we do not want that spacing") and the reason his chat list looks right. This page
            // added 8 on top of that, so the same heading sat 22 from what came before it there and
            // 14 here. One number for one kind of label, across both pages.

        }
    }

    /// The Stories tab's own pushes. A single enum so the tab's stack has one destination table
    /// rather than a `navigationDestination` per screen scattered through the file.
    enum GlowRoute: Hashable {
        case people
        /// All Glowing STORIES — what the "Glowing ›" heading opens. His correction, 2026-09-02:
        /// a section heading with a chevron promises more of THAT SECTION, and the section is
        /// stories. The people list belongs to the profile's stats card, where the question
        /// really is "who".
        case stories
        /// All FRIENDS' stories, the same grid the page falls back to when there is no Glowing
        /// section — owner, 2026-09-02: "add text for friends story, and when I click it show
        /// friends' stories". The strip shows four; this shows everybody.
        case friends
        case notifications
        case storyPrivacy
        case profile(String, String, String)   // uid, name, photo
        /// MY posted stories, the page the profile's "See All" opens — owner, 2026-09-11: "when I
        /// long press my story and click Posted Stories it just opens the story; make it open my
        /// owner page posted stories, I already have that page."
        case postedStories(String)             // my display name for the title
        /// Every "Everyone" story from people, groups and channels (owner 2026-11-30). Owner
        /// account only: the compass in the header, which nobody else sees.
        case publicStories
        /// The people whose stories he hid, each with Unhide (owner 2026-12-03): the ••• menu's
        /// "Hidden Stories" on the News page, which has no Hidden Stories list of its own.
        case hiddenStories
    }

    @ViewBuilder func glowDestination(_ r: GlowRoute) -> some View {
        switch r {
        case .people:
            GlowPeopleListView(side: .glowers)
        case .stories:
            GlowStoriesGridView()
        case .friends:
            // ⛔ THE POSTED STORIES GRID, NOT THE GLOWING ONE — owner, 2026-09-09, with this page
            // photographed twice: "cards and corners it will be same like page posted stories".
            //
            // ⚠️ THIS REVERSES HIS 2026-09-02 CHOICE AND BOTH WERE RIGHT WHEN MADE. That day he
            // photographed this page and asked for the Glowing grid, so it took two wide columns.
            // Today he photographed it again, full of cards too big to read, and named the posted
            // stories page as the thing to match. Three tighter columns is that page's geometry, and
            // it now comes from one place so the two cannot drift.
            //
            // ⚠️ IT USED TO CALL `friendsGrid`, WHICH IS THE STORIES TAB'S OWN SECTION — a `VStack`
            // carrying its heading, its top padding and its section spacing, all of which are that
            // page's business and none of which belong on a page of its own. That stays true; only
            // the numbers below have changed.
            ScrollView {
                VStack(spacing: 0) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: StoryTileGrid.gap),
                                         count: StoryTileGrid.columns),
                          spacing: StoryTileGrid.gap) {
                    // ⛔ NO "MY STORY" ON THIS PAGE — owner, 2026-09-11, with it ringed: "when i
                    // click all friends story page, only show friends story, not my owner story."
                    //
                    // The card belongs on the TAB, where the section is the row you post from and
                    // yours is the first thing in it. This page is what the "Friends" heading opens,
                    // and it answers one question — what have my friends posted. My own story is not
                    // an answer to it, and it is already two taps away in both directions.
                    ForEach(visibleFriends) { g in
                        let key = Self.friendsPageKey(g.id)
                        Button { openStoryFromRow(g, sourceKey: key) } label: {
                            GlowStoryCardView(
                                thumbUrl: g.stories.last.map { $0.thumbUrl.isEmpty ? $0.mediaUrl : $0.thumbUrl } ?? "",
                                name: g.name,
                                authorPhoto: g.photoUrl,
                                blurThumb: g.stories.last?.blurThumb ?? "",
                                seen: !g.hasUnseen,
                                rectKey: key,
                                corner: StoryTileGrid.corner)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, StoryTileGrid.margin)
                .padding(.top, 8)
                // Hidden people, folded at the bottom with their count (owner 2026-12-03).
                friendsPageHiddenSection
                }
                // The same hold as the section this page opens from — the cards are the shared
                // thing and so is what a press on one offers. Its own `ScrollView`, so the press
                // installs on this page's scroller rather than the tab's. The Hidden rows answer
                // with Show Stories in Hide's place.
                .glowCardLongPress {
                    friendsGridTarget(at: $0, corner: StoryTileGrid.corner,
                                      key: Self.friendsPageKey)
                        ?? (friendsHiddenOpen ? hiddenRowTarget(at: $0, key: Self.friendsHiddenKey) : nil)
                }
            }
            .navigationTitle("Friends")
            .navigationBarTitleDisplayMode(.inline)
            // A pushed page is not a tab — the same rule the Glow pages took, and the reason his
            // last row sat under the floating bar.
            .toolbar(.hidden, for: .tabBar)
        case .notifications:
            GlowNotificationsView()
        case .hiddenStories:
            hiddenStoriesPage
        case .publicStories:
            PublicStoriesView(onCamera: { composeStory() })
                .toolbar(.hidden, for: .tabBar)
        case .storyPrivacy:
            // ⛔ STRAIGHT TO THE REAL SETTINGS PAGE — his instruction, 2026-09-02: "in the 3 dot
            // button show story privacy, when the user clicks it go direct to the stories page in
            // settings". `StorySettingsView` is that page, the same one Settings pushes; a second
            // copy of those switches is how two screens come to disagree about one setting.
            StorySettingsView()
                // A pushed page, not a tab: no bottom bar (owner, 2026-10-11), as Posted Stories.
                .toolbar(.hidden, for: .tabBar)
        case .profile(let uid, let name, let photo):
            // ⛔ THE ORDINARY PROFILE FOR ANOTHER PERSON — owner, 2026-09-02: "when I click a
            // profile you're showing me Glowers and Posted stories; that's the one I see when I
            // enter MY profile. Show a normal profile like the chat profile."
            //
            // `GlowProfileView` was built from his reference of HIS OWN page and stays that: the
            // stats card is a door to my own lists and the rail is my own stories with their view
            // counts. On somebody else it offers a card that cannot open and withholds everything
            // you actually want on a person — call, mute, media, disappearing messages — all of
            // which `ContactInfoView` already has, along with his Glow button.
            ContactInfoView(cid: storyCid(uid), name: name,
                            photoUrl: photo.isEmpty ? nil : photo, source: .story)
        case .postedStories(let name):
            // ⛔ THE PAGE THAT ALREADY EXISTS, NOT A SECOND ONE — his words, and the reason this is
            // a route rather than anything new: the profile's "See All" pushes exactly this view
            // with exactly these arguments, so the hold menu and the profile arrive at one screen
            // with one filter, one select mode and one set of numbers.
            PostedStoriesView(uid: AuthService.shared.uid ?? "", isMe: true, title: name)
        }
    }

    /// The bell in the header, with the unread dot — his requirement 8: a notification indicator in
    /// the Stories tab's upper section that opens the Glow notifications page.
    ///
    /// ⚠️ UNREAD IS DERIVED FROM A READING POSITION, not a per-row flag. `GlowService.seenUpTo` is
    /// stamped when the page closes, so "unread" is simply "a glow arrived after that" — nothing to
    /// write per notification, nothing to migrate, and it cannot drift out of step with the rows.
    /// The ••• menu. One entry for now, his: Story privacy, straight to the settings page.
    @ViewBuilder private var moreMenu: some View {
        Menu {
            NavigationLink(value: GlowRoute.storyPrivacy) {
                Label("Story privacy", systemImage: "lock")
            }
            // News page only (owner 2026-12-03): the way back from Hide Stories, while anyone is
            // hidden. The old page keeps its Hidden Stories fold in the list.
            if newsActive && anyoneHidden {
                NavigationLink(value: GlowRoute.hiddenStories) {
                    Label { Text("Hidden Stories") } icon: { Image("ic_eye_off").renderingMode(.template) }
                }
            }
            // News page only: the owner's compass lives here instead of in the bar (SPEC 8.1 [m31]).
            if newsActive && ChatService.iAmOwnerAccount {
                NavigationLink(value: GlowRoute.publicStories) {
                    Label("Public Stories", systemImage: "safari")
                }
            }
            // News page only: the News menu (SPEC 8.6), the same entries as the mode button's long press.
            if newsActive {
                Divider()
                NewsMenuItems(model: newsModel, searchActive: { newsModel.searchActive || newsSearchHasText })
            }
        } label: {
            Image(systemName: "ellipsis")
        }
    }

    /// Compose a story — the mark that was only reachable from the row's own tile before. In the
    /// header it is reachable whatever the row is doing, which is what his reference shows.
    ///
    /// ⛔ THE APP'S OWN MARK, NOT `plus.circle` — owner, 2026-09-02, sending the header he wants:
    /// the stacked cards with a plus, which is the glyph the Stories tab already wears in the tab
    /// bar. The tab and the button that fills it are one drawing; a generic ⊕ said "add something".
    ///
    /// ⚠️ An asset is sized by a `frame`, not by `font` — sizing a drawing with `font` does nothing
    /// at all, which is written up against the attach sheet's album button for the same reason.
    @ViewBuilder private var addStoryButton: some View {
        Button { composeStory() } label: {
            // ⛔ HIS NEW MARK, AND THE PLUS IS NOT DECORATION — owner, 2026-09-11: "when you use
            // this inside the circle add a + icon, that means add". The same stacked-cards drawing
            // the tab bar now wears, plus the sign that turns "stories" into "add a story". Without
            // it this button and the tab beside it are the same picture meaning two different
            // things, which is the one thing the note above was already protecting against.
            //
            // ⚠️ THE PLUS IS AN OVERLAY, NOT A SECOND ASSET. Knocking it out of the artwork would
            // mean a third SVG to keep in step with the other two by hand, and a hole in a template
            // image has to be real geometry rather than a white shape — the trap written up on
            // `ic_stories_fill`. A `plus` laid on the corner takes the same template tint, so it
            // cannot drift in colour, and it needs no background disc of its own: the glass behind
            // this button is not a colour this file knows.
            //
            // ⚠️ BOTTOM-TRAILING AND OUTSIDE THE MARK'S OWN BOX. The offset pushes it clear of the
            // lower card's corner so the two shapes read as separate rather than as one smudge, and
            // `.heavy` keeps it legible at eleven points against a filled drawing.
            // ⛔ ITS OWN DRAWING NOW — owner, 2026-09-11, ringing this button and sending a new
            // SVG for it. It used to share `ic_stories_stack_fill` with the tab bar, which was his
            // earlier call and is why the note above argues for the plus so hard: two buttons on one
            // screen wearing one picture needed the sign to tell them apart. With a mark of its own
            // that argument is weaker, but the plus stays — "add a story" is still the verb, and a
            // toolbar button that only shows a subject says nothing about what tapping it does.
            //
            // ⚠️ THE FILE HE SENT WAS AN EDITOR EXPORT, not artwork: a 400x400 canvas holding the
            // shape twice (once in `currentColor`, once in flat black), a stray text node, and a
            // pile of transforms. What is in the catalogue is the two paths from it on a clean 24pt
            // box with the transforms folded in — same drawing, nothing else in the file. Template
            // rendering reads the alpha, so the fill colour in there is a convention, not a choice.
            //
            // ⛔ OUTLINE, THE REFERENCE APP'S NEW-STORY MARK — owner, 2026-10-10: "make it outline
            // icons ... copy [the reference app's] add story icon". Redrawn as our own SVG (a circle,
            // solid on the left and dashed on the right, with a plus), not their file. It carries
            // its own plus, so the badge plus is gone. `ic_add_story` (his 09-11 drawing) is kept.
            Image("ic_new_story").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 26, height: 26)
        }
    }

    /// The compass that opens Public stories (owner 2026-11-30). A plain toolbar item, so it wears
    /// the same system glass as the ••• on the left. No `ic_` compass exists; the outline SF symbol,
    /// sized like the bell.
    @ViewBuilder private var publicStoriesButton: some View {
        NavigationLink(value: GlowRoute.publicStories) {
            Image(systemName: "safari")
                .font(.system(size: 19, weight: .regular))
                .frame(width: 22, height: 22)
        }
        .accessibilityLabel("Public stories")
    }

    @ViewBuilder private var notificationsButton: some View {
        NavigationLink(value: GlowRoute.notifications) {
            // ⛔ THE APP'S OWN BELL — 2026-09-11 consistency pass. This was `Image(systemName:
            // "bell")`, an SF Symbol, sitting in the SAME toolbar as `addStoryButton`'s `ic_stories`
            // drawing a few points away: two icon families in one bar, which is exactly what he
            // means by the app feeling like several people made it. `ic_bell` already exists and is
            // already what the contact page's mute control uses.
            //
            // ⚠️ SIZED BY A `frame`, NOT BY `font`, and drawn as a template so it takes the tint —
            // an asset ignores `font` entirely. Same 22 as the `ic_stories` button beside it, which
            // is what makes the pair read as one bar. Both notes are written up on that button.
            // ⛔ OUTLINE — owner, 2026-10-10: both header icons outline. `ic_bell` is filled and the
            // mute control still uses it, so this button takes the outline system bell.
            Image(systemName: "bell")
                .font(.system(size: 19, weight: .regular))
                .frame(width: 22, height: 22)
                .overlay(alignment: .topTrailing) {
                    if hasUnreadGlow {
                        Circle().fill(GlowStyle.accent)
                            .frame(width: 8, height: 8)
                            .offset(x: 4, y: -3)
                    }
                }
        }
    }

    /// The identity of the current glow set — what the loader memoises on, and what makes the
    /// section refresh when a glow is given or taken back.
    private var glowKey: String { Array(glow.glowRelationship).sorted().joined(separator: ",") }

    private var hasUnreadGlow: Bool {
        // Cheap and live: the newest glow aimed at me, against the last time the page was opened.
        // The set itself carries no dates, so this asks the loader's rows when it has them and
        // falls back to "any glower at all before you have ever opened the page".
        if let rows = glowPeople.state.value, let newest = rows.map(\.at).max() {
            return newest > glow.seenUpTo
        }
        return !glow.displayGlowers.isEmpty && glow.seenUpTo == Date(timeIntervalSince1970: 0)
    }

    // MARK: - The grids' long press

    /// THE FRIENDS THIS PAGE SHOWS: everybody with a live story who has not been hidden.
    ///
    /// ⚠️ `prefsTick` IS READ HERE ON PURPOSE, and this is the property that read exists for.
    /// `StoryPrefs.isHidden` is a `UserDefaults` read behind a static, so hiding somebody publishes
    /// nothing at all — without a touch of the tick inside the filter itself, the person you just
    /// hid stays on the grid until some unrelated redraw takes them off. The archive page's
    /// `archivedStories` is the same three lines for the same reason.
    ///
    /// ⚠️ ONE FILTER, TWO GRIDS. The Friends section and the "All story friends" page both ask this,
    /// so a hide from either one takes effect on both.
    private var visibleFriends: [StoryGroup] {
        _ = prefsTick
        _ = StoryHiddenState.shared.tick   // Show Stories / its Undo, from any page
        return StoriesRepository.shared.others.filter { !StoryPrefs.isHidden($0.authorUid) }
    }

    /// The people whose stories he hid, for the Hidden Stories list — the other half of the same
    /// filter.
    private var hiddenFriends: [StoryGroup] {
        _ = prefsTick
        _ = StoryHiddenState.shared.tick
        return StoriesRepository.shared.others.filter { StoryPrefs.isHidden($0.authorUid) }
    }

    /// WHICH CARD ON A FRIENDS GRID IS UNDER THE FINGER, and what its menu says. Asked at press
    /// time, so it describes the grid as it stands rather than as it stood at layout — the same
    /// contract `StoriesRow.menuTarget` keeps for the strip.
    ///
    /// ⚠️ MY OWN CARD IS TESTED FIRST because it is drawn first, and under the SAME condition the
    /// grid draws it under. Testing it unconditionally would offer "Posted Stories" over a card
    /// that is not on the screen when I have posted nothing.
    ///
    /// ⚠️ `corner` IS PASSED IN BECAUSE THE SAME HELPER SERVES TWO SURFACES. The tab's friends grid
    /// draws its cards at the card's own 34; the pushed all-friends page draws them at the tile
    /// corner. The lift has to be cut with whichever the card under the finger was drawn with.
    /// ⚠️ `key` MAPS A GROUP ID TO THE KEY THE CARD ACTUALLY REGISTERED, and the pushed page passes
    /// its own. A press has to look under the same string the card filed itself under or it finds
    /// the other screen's card — see `openStoryFromRow`.
    private func friendsGridTarget(at p: CGPoint,
                                   corner: CGFloat = GlowStoryCardView.corner,
                                   key: (String) -> String = { $0 }) -> StoryMenuTarget? {
        if let mine = StoriesRepository.shared.mine, !mine.stories.isEmpty,
           let t = GlowCardPress.target(key(mine.id), at: p, actions: myStoryActions(mine),
                                        corner: corner) {
            return t
        }
        for g in visibleFriends {
            if let t = GlowCardPress.target(key(g.id), at: p, actions: friendActions(g),
                                            corner: corner) { return t }
        }
        return nil
    }

    /// The all-friends page's key namespace. The same shape the all-Glowing page already uses.
    private static func friendsPageKey(_ id: String) -> String { "friendspage-\(id)" }

    /// The same question for the Glowing grid.
    ///
    /// ⚠️ THE KEY IS `glow-<uid>`, NOT THE BARE UID, and it has to be the one the card registers or
    /// the lift photographs the wrong card — see the note at the grid itself, where the same string
    /// is built for `rectKey`.
    private func glowGridTarget(at p: CGPoint) -> StoryMenuTarget? {
        for c in (glowStories.state.value ?? []) {
            if let t = GlowCardPress.target("glow-\(c.person.id)", at: p,
                                            actions: glowActions(c.person)) { return t }
        }
        return nil
    }

    /// ⛔ THE STRIP'S OWN MENU FOR A FRIEND, WORD FOR WORD AND IN ITS ORDER — the rule the archive
    /// strip was already held to on 2026-08-25 ("why is it different, use the long press like it
    /// does the regular time"). The same person's card in the strip and on the grid must answer a
    /// hold the same way; the layout is the only thing that differs between them.
    private func friendActions(_ g: StoryGroup) -> [CMAction] {
        // Owner 2026-10-11: the app's own outline icons, not system symbols — the chat-list menu's
        // chat mark and Settings' profile mark; Hide is eye.slash (owner 2026-10-16: not the Archive mark), as in the story. `CMContextMenu` falls back to an
        // asset when the name is not a symbol.
        // Fariin (official stories, 2026-10-16) has a chat but no profile: no View Profile.
        // A group's ring (owner 2026-10-23) has no profile or bell either: Open Chat and Hide only.
        let official = OfficialChannel.isOfficial(g.authorUid) || g.groupConvId != nil
        // 2026-10-18 (owner): nobody writes to Fariin, so its first entry OPENS its messages. People get
        // the story viewer's per-person bell too (`StoryNotifyStore`, off by default).
        let notifyOn = !official && StoryNotifyStore.shared.isOn(g.authorUid)
        return [CMAction(title: official ? "Open Messages" : "Send Message", icon: "ic_menu_chat") { openStoryChat(g) }]
            + (official ? [] : [CMAction(title: "View Profile", icon: "ic_account") { profileGroup = g }])
            + (official ? [] : [CMAction(title: notifyOn ? "Mute Notifications" : "Get Notifications",
                                         icon: notifyOn ? "ic_bell_muted" : "ic_notifications") {
                StoryNotifyStore.shared.toggle(g.authorUid)
            }])
            // The alert, not the hide: `StoryPrefs.setHidden` happens on the confirmation. See
            // `hideTarget`.
            + [CMAction(title: "Hide Stories", icon: "ic_eye_off", destructive: true) { hideTarget = g }]   // his eye, 2026-10-17
    }

    /// My own card's menu, the strip's again: the one action a card of my own stories offers that a
    /// tap does not, plus the compose the ⊕ on it already performs.
    private func myStoryActions(_ mine: StoryGroup) -> [CMAction] {
        // ⛔ "Posted Stories" OPENS THE PAGE, NOT THE VIEWER — owner, 2026-09-11: "when I click
        // Posted Stories it just opens the story; open my owner page posted stories, I already
        // have that page." It called `openStoryFromRow`, which is the story DOOR — the same thing
        // a plain tap on the card does, so the entry was a second name for the tap.
        //
        // ⚠️ `mine` IS STILL THE ARGUMENT, and only for the title. The page reads my own uid and
        // loads its own grid; passing the group's name keeps the header saying what the profile's
        // own "See All" makes it say.
        [CMAction(title: "Add Story", icon: "ic_stories") { composeStory() },
         CMAction(title: "Posted Stories", icon: "circle.dashed") {
             path.append(GlowRoute.postedStories(mine.name))
         }]
    }

    /// A GLOWING CARD'S MENU. A glower is somebody else with a live story, so it is the same two
    /// entries a friend's card offers — one hold, one answer, wherever the app draws a person's
    /// story.
    ///
    /// ⛔ NO "HIDE STORIES", AND THAT IS DELIBERATE RATHER THAN FORGOTTEN. `StoryPrefs.isHidden`
    /// filters `StoriesRepository.others` — the FRIENDS list — and nothing filters this grid, which
    /// comes from the glow relationship. The entry would leave the card exactly where it is while
    /// quietly taking the same person off Friends: an action that appears to fail where it is
    /// offered and works somewhere the person is not looking. If he asks for it, the fix is to
    /// filter this grid too, not to add the button on its own.
    private func glowActions(_ p: GlowPerson) -> [CMAction] {
        [CMAction(title: "Send Message", icon: "message") {
            // The same push `openStoryChat` makes; it takes a `StoryGroup` and a glow card has a
            // person, so the cid is built here from the same helper.
            path.append(ChatTarget(id: storyCid(p.id), name: p.name, photo: p.photoUrl))
         },
         // Exactly what the FACE on this card does, so one action cannot mean two things.
         CMAction(title: "View Profile", icon: "person.crop.circle") {
            path.append(GlowRoute.profile(p.id, p.name, p.photoUrl ?? ""))
         }]
    }

    /// The hide alert's presentation, derived from `hideTarget` rather than kept beside it as a
    /// second flag — two pieces of state for one question is how an alert comes to be on screen
    /// with nobody to act on.
    private var hidePrompt: Binding<Bool> {
        Binding(get: { hideTarget != nil }, set: { if !$0 { hideTarget = nil } })
    }

    // MARK: - Hidden stories (owner 2026-12-03)

    /// THE HIDDEN STORIES PAGE: the ••• menu's entry on the News page. EVERY hidden person (owner
    /// 2026-12-03, second pass), those with a live story first: a tap on one of those plays their
    /// stories (walking this list only); the others show their face and name, no ring, no play.
    /// Unhide on the row or Show Stories on its long press brings them back with "Stories shown" + Undo.
    @ViewBuilder private var hiddenStoriesPage: some View {
        let entries = hiddenEntries
        Group {
            if entries.isEmpty {
                ContentUnavailableView("No Hidden Stories", systemImage: "eye.slash",
                                       description: Text("People whose stories you hide appear here."))
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                        ForEach(entries) { e in hiddenEntryRow(e, key: Self.hiddenPageKey(e.uid), dimmed: false) }
                    }
                    .padding(.top, 12 - StoryListRow.rowPad)
                    .padding(.bottom, 24 - StoryListRow.rowPad)
                    .glowCardLongPress { hiddenRowTarget(at: $0, key: Self.hiddenPageKey) }
                }
            }
        }
        .task(id: entries.map(\.uid)) { resolveHiddenPeople(entries) }
        .navigationTitle("Hidden Stories")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
    }

    /// The Friends page's "Hidden" fold: only while someone is hidden, folded, with the count.
    @ViewBuilder private var friendsPageHiddenSection: some View {
        let entries = hiddenEntries
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeInOut(duration: 0.25)) { friendsHiddenOpen.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Text("Hidden (\(entries.count))")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Self.listHeadingColor)
                        Image(systemName: "chevron.up")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(friendsHiddenOpen ? 0 : 180))
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, StoryListRow.margin)
                    .padding(.top, 20)
                    .padding(.bottom, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(friendsHiddenOpen ? "Hide hidden stories" : "Show hidden stories")
                if friendsHiddenOpen {
                    LazyVStack(alignment: .leading, spacing: StoryListRow.rowSpacing) {
                        ForEach(entries) { e in hiddenEntryRow(e, key: Self.friendsHiddenKey(e.uid), dimmed: true) }
                    }
                    .task(id: entries.map(\.uid)) { resolveHiddenPeople(entries) }
                }
            }
            .padding(.bottom, 24 - StoryListRow.rowPad)
        }
    }

    /// The ••• item's question: anyone hidden at all, with or without a story right now.
    private var anyoneHidden: Bool {
        _ = prefsTick
        return HiddenPeopleStore.anyHidden
    }

    /// Every hidden author (`HiddenPeopleStore.entries`), live stories first. Reads the same ticks
    /// as `hiddenFriends`, so a hide, Show Stories or Undo redraws it.
    private var hiddenEntries: [HiddenStoryEntry] {
        _ = prefsTick
        return HiddenPeopleStore.shared.entries(others: StoriesRepository.shared.others)
    }

    /// One row: the story row for a person with a live story, the face row for one without.
    @ViewBuilder private func hiddenEntryRow(_ e: HiddenStoryEntry, key: String, dimmed: Bool) -> some View {
        if let g = e.group {
            HiddenStoryRow(group: g, key: key, dimmed: dimmed) { openHiddenStory(g, key: key) }
        } else {
            HiddenPersonRow(uid: e.uid, person: HiddenPeopleStore.shared.person(e.uid), key: key, dimmed: dimmed)
        }
    }

    /// Names and faces for the no-story rows: one batch for everyone the phone cannot name.
    private func resolveHiddenPeople(_ entries: [HiddenStoryEntry]) {
        HiddenPeopleStore.shared.resolve(entries.filter { $0.group == nil }.map(\.uid))
    }

    /// Their own key namespaces: both pages sit on the tab's stack over rows keyed by the bare id.
    private static func hiddenPageKey(_ id: String) -> String { "hiddenpage-\(id)" }
    private static func friendsHiddenKey(_ id: String) -> String { "friendshidden-\(id)" }

    /// A hidden person's story walks the hidden list only, pinned to the row it came from.
    private func openHiddenStory(_ g: StoryGroup, key: String) {
        StoryDoor.open(g, among: hiddenFriends, from: key,
                       pinned: true,
                       deliveredToMe: true,
                       onProfile: { grp in profileGroup = grp })
    }

    /// A hidden row's long press: the friend menu with Show Stories in Hide's place. A row with no
    /// story lifts its face (a circle, or a group's squircle cut as a circle) with the same menu.
    private func hiddenRowTarget(at p: CGPoint, key: (String) -> String) -> StoryMenuTarget? {
        for e in hiddenEntries {
            if let g = e.group {
                if let t = listLift(row: key(g.id), title: g.name,
                                    subtitle: StoryListRow.subtitle(g),
                                    badge: false, badgeUid: g.authorUid, at: p,
                                    actions: hiddenActions(g)) { return t }
            } else if let t = faceLift(row: key(e.uid), at: p, actions: hiddenActions(noStoryGroup(e.uid))) {
                return t
            }
        }
        return nil
    }

    /// A no-story row stands in as an empty `StoryGroup`, so its menu and doors are the friend's own.
    private func noStoryGroup(_ uid: String) -> StoryGroup {
        let person = HiddenPeopleStore.shared.person(uid)
        return StoryGroup(authorUid: uid, name: person.name, photoUrl: person.photoUrl,
                          stories: [], lastViewedAt: nil, isMine: false)
    }

    /// The face row's lift: only a row on screen under the finger (as `listLift`), the face alone.
    private func faceLift(row id: String, at p: CGPoint, actions: [CMAction]) -> StoryMenuTarget? {
        MainActor.assumeIsolated { () -> StoryMenuTarget? in
            let rowKey = MediaOpenRects.key(.storyRow, StoryListRow.pressKey(id))
            guard let r = MediaOpenRects.liveViewRect(rowKey), r.contains(p) else { return nil }
            let picKey = MediaOpenRects.key(.storyRow, id)
            guard let face = MediaOpenRects.liveViewRect(picKey) else { return nil }
            return StoryMenuTarget(key: picKey, rect: face, actions: actions,
                                   cornerRadius: min(face.width, face.height) / 2)
        }
    }

    private func hiddenActions(_ g: StoryGroup) -> [CMAction] {
        let official = OfficialChannel.isOfficial(g.authorUid) || g.groupConvId != nil
        return [CMAction(title: official ? "Open Messages" : "Send Message", icon: "ic_menu_chat") { openStoryChat(g) }]
            + (official ? [] : [CMAction(title: "View Profile", icon: "ic_account") { profileGroup = g }])
            + [StoryUnhide.action(g.authorUid)]
    }

    // MARK: - The doors

    /// Open a story from the row through `StoryDoor`: our screen, our gesture, our animation.
    ///
    /// `pinned: false` is what makes this door different from the chat list's ringed avatar: the
    /// viewer pages person to person, and the row has a card for whoever you paged to, so the
    /// anchor follows.
    /// ⚠️ `sourceKey` DEFAULTS TO THE GROUP'S ID AND THE PUSHED PAGE OVERRIDES IT — his report,
    /// 2026-09-09: closing a story returns to the right place from the friends strip, and does not
    /// from the all-friends page.
    ///
    /// ⛔ THE REGISTRY HOLDS ONE VIEW PER KEY. The tab's own friends grid and the pushed page both
    /// drew their cards under the bare `g.id`, and both are alive at once — a pushed page does not
    /// dismantle the root beneath it. Whichever registered last owned the key, so the story opened
    /// from the page flew back to the card on the TAB, which is behind it and usually off screen.
    /// The all-Glowing page was given a prefix of its own when it was built and does not have this;
    /// the all-friends page was not, and that asymmetry is the whole bug.
    ///
    /// ⛔ AND THE KEY IS PINNED WHENEVER THE PAGE GAVE US ONE. An unpinned door lets the viewer
    /// republish the source key as each person comes up, which is right for the STRIP — it scrolls
    /// itself to whoever is on screen, so the card to land on is always the freshly published one.
    /// A grid does not scroll to the active person, so paging past a friend whose card is below the
    /// fold would republish a key with no visible card behind it and the pull-down would go dead.
    /// The page hands us its own namespaced key precisely because its cards are all on one screen.
    private func openStoryFromRow(_ g: StoryGroup, sourceKey: String? = nil) {
        // ⛔ THE VIEWER WALKS THE PAGE AS IT IS DRAWN — owner, 2026-10-11: from a Viewed story,
        // "next" jumped back up into the unseen ones, and from the last Recent one "next" ended
        // instead of reaching the first Viewed one. The viewer was handed the repository's order,
        // the page draws Recent then Viewed. On the list layout it now gets exactly the page:
        // Recent top to bottom, then Viewed top to bottom, so left and right are the row above and
        // the row below. The grid keeps the order it always had.
        let searching = !search.trimmingCharacters(in: .whitespaces).isEmpty
        let others = AppFeatures.storyList
            ? (searching ? searchMatches : listDisplayOrder())   // audit #4: search walks its results
            : StoriesRepository.shared.others.filter { !StoryPrefs.isHidden($0.authorUid) }
        // Audit #14, the reference app's rule on the list layout: My Story opens alone.
        // A hidden person's story walks the Hidden Stories list, not the page above it.
        let isHiddenRow = AppFeatures.storyList && !g.isMine && StoryPrefs.isHidden(g.authorUid)
        // ⛔ MY STORY LEADS INTO EVERYONE ELSE (owner, 2026-10-11: "when I am on my story and swipe
        // to the next person, it does not work"). Audit #14 had My Story open alone; he wants the
        // swipe to carry on to the page below it, as the grid always did.
        let among: [StoryGroup] = g.isMine ? [g] + others
                                           : (isHiddenRow ? hiddenFriends : others)
        StoryDoor.open(g, among: among, from: sourceKey ?? g.id,
                       pinned: sourceKey != nil,
                       // These came out of `StoriesRepository.others`, whose query is "recipientUids
                       // contains me" — so being here IS the author's audience choice, and the reply
                       // bar follows it rather than testing my chat list a second time.
                       deliveredToMe: true,
                       onProfile: { grp in profileGroup = grp })
    }

    /// The still-uploading card's door. Same presentation and same flight as a posted story; its
    /// content is the handoff view, which swaps itself for the real viewer when the upload lands.
    private func openUploadingStory() {
        StoryDoor.openUploading(meName: profile.me?.name ?? "You",
                                mePhoto: profile.me?.photoUrl,
                                onProfile: { grp in profileGroup = grp })
    }

    /// THE FEATURE FIRST, THE ALLOWANCE SECOND. Being told "that is today's limit" when stories are
    /// switched off for everybody would be a true sentence about the wrong thing.
    ///
    /// The database is still the enforcement and this is not a second one: `dailyLimitReached` is
    /// false whenever the count is unknown, so nothing here can lock somebody out on its own.
    private func composeStory() {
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

    private func storyCid(_ other: String) -> String {
        // A group's ring (owner 2026-10-23) opens the group chat itself.
        if other.hasPrefix(StoryGroup.groupKeyPrefix) { return String(other.dropFirst(StoryGroup.groupKeyPrefix.count)) }
        return [AuthService.shared.uid ?? "", other].sorted().joined(separator: "_")
    }

    private func openStoryChat(_ g: StoryGroup) {
        // Fariin's chat is the official channel, not a 1:1 with a person (official stories).
        let cid = OfficialChannel.isOfficial(g.authorUid) ? OfficialChannel.cid : storyCid(g.authorUid)
        path.append(ChatTarget(id: cid, name: g.name, photo: g.photoUrl))
    }
}
