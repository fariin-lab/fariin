import SwiftUI
import UIKit

/// What the strip and the Friends heading hand back to the Stories page. `StoriesTabView` owns the
/// story door, the navigation path and the sheets, so the News page only carries these through.
struct NewsStripActions {
    var onCompose: () -> Void
    /// (tapped group, the strip's other people in the order they are drawn)
    var onOpen: (StoryGroup, [StoryGroup]) -> Void
    var onMessage: (StoryGroup) -> Void
    var onProfile: (StoryGroup) -> Void
    var onOpenUploading: () -> Void
    var onPostedStories: (StoryGroup) -> Void
    /// "Friends ›": pushes today's friends page (`GlowRoute.friends`) on the tab's own path.
    var onFriends: () -> Void
}

/// THE NEWS PAGE INSIDE THE STORIES TAB (owner-only, newsfeed SPEC 8.1, stages 1-2 of SPEC 16).
///
/// Its own view type, handed to `StoriesTabView` as an `AnyView` slice, so nothing here adds a single
/// modifier to that file's long chain (the view-type depth crashes of builds 919/920, 1290, 1293). The
/// one `navigationDestination(for: NewsRoute.self)` and the island's toolbar item live on THIS chain.
///
/// Stage 3: the island shows "For you" | "Added" (the list runs the shutter and keeps each segment's
/// place); search runs inside the list (SPEC 8.10); the News menu adds Hidden Channels (For you). The
/// mode button sits in the bar's trailing slot (tap = Compact <-> Expanded, long press = the News
/// menu); the same menu is in the ••• menu. The mode and the segment live in `NewsPageModel`, held by
/// `StoriesTabView`. Everyone
/// without the gate never builds this view at all: `StoriesTabView` keeps today's page in its `else`
/// branches.
struct NewsStoriesPage: View {
    let model: NewsPageModel
    @Binding var path: NavigationPath
    let showsStrip: Bool
    /// The Stories page's search field text (stage 3, SPEC 8.10): while it holds text the SAME list
    /// switches to search results (Friends, then Posts); the feed stays mounted and keeps its place.
    let searchText: String
    let actions: NewsStripActions

    /// True while the search field is up (the `.searchable` on the Stories page is above this view).
    @Environment(\.isSearching) private var isSearching

    private var router: NewsListRouter { model.router }

    init(model: NewsPageModel, path: Binding<NavigationPath>, showsStrip: Bool,
         searchText: String, actions: NewsStripActions) {
        self.model = model
        self._path = path
        self.showsStrip = showsStrip
        self.searchText = searchText
        self.actions = actions
    }

    /// The trimmed query; empty = the feed.
    private var query: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        feed
        .toolbar {
            ToolbarItem(placement: .principal) {
                NewsSegmentIsland(segments: NewsPageRules.stageSegments,
                                  selected: model.segment,
                                  // SPEC 6.3 [M30]: the accent dot after "Added" while Added has unread.
                                  showsUnreadDot: NewsAddedStore.shared.hasUnread,
                                  onTap: { tapped in segmentTapped(tapped) })
                // The panel's "New" for News (owner 2026-12-03): the "news" badge spot, on the corner.
                .newBadgeCorner("news")
                // Search shows its own results: the island is dimmed and read as dimmed until it ends.
                .opacity(query.isEmpty ? 1 : 0.5)
                .disabled(!query.isEmpty)
            }
            // Apple's segmented control in the principal slot, as the calls page: the bar's own glass.
            // SPEC 8.1: the mode button in the trailing slot; its long press is the News menu (8.6).
            ToolbarItem(placement: .topBarTrailing) {
                NewsModeButton(model: model, searchActive: searchActive)
            }
        }
        .navigationDestination(for: NewsRoute.self) { route in destination(route) }
        // Stage 3: Hidden Channels (News menu) and the channel directory (caught up's "Find channels").
        .navigationDestination(for: NewsPageRoute.self) { route in pageDestination(route) }
        // "Filter Topics" (News menu, owner 2026-12-03): the topic sheet, a tick on every topic shown
        // (many at once). The ticks are kept as they are tapped; when the sheet goes (X or swipe down)
        // the list goes to the server, and once it has it For you starts over without those topics.
        .sheet(isPresented: Binding(get: { model.showsTopicSheet },
                                    set: { model.showsTopicSheet = $0 }),
               onDismiss: { sendTopics(sayIfFailed: true) }) {
            NewsTopicSheet(onClose: { model.showsTopicSheet = false })
        }
        // appear() restores the disk copy once, then revalidates; it is also what sets the store's uid
        // (account switch) and its `visible` flag. A bare revalidate() here did nothing at all.
        .onAppear {
            wireRouter()
            NewsAddedStore.shared.appear()
            // The very first open (SPEC 6.3): Added if it has unread, else For you; later the stored one.
            // The disk copy restores asynchronously: decide once it is in (at most 2 s), or the
            // unread dot would always read false here and the first open would always be For you.
            let added = NewsAddedStore.shared
            if !model.hasStoredSegment {
                if added.didLoadSnapshot {
                    model.setSegment(NewsPageRules.firstSegment(addedHasUnread: added.hasUnread))
                } else {
                    let model = self.model
                    Task { @MainActor in
                        for _ in 0..<40 where !added.didLoadSnapshot {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                        }
                        guard !model.hasStoredSegment else { return }
                        let s = NewsPageRules.firstSegment(addedHasUnread: added.hasUnread)
                        model.setSegment(s)
                        if s == .forYou { NewsForYouStore.shared.appear() }
                    }
                }
            }
            if model.segment == .forYou, model.hasStoredSegment { NewsForYouStore.shared.appear() }
            NewsUndoToast.setHeld(searchCovers)
            sendTopics(sayIfFailed: false)
        }
        // Back from the background: a Filter Topics change the server never got goes again.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            sendTopics(sayIfFailed: false)
        }
        // A push, a tab switch or the page going away (flag off) all land here: the store stops its
        // foreground revalidation until the page is back. SPEC 6.2 [M20]'s foreground revalidate is
        // the store's own willEnterForeground observer, which only runs while `visible`. For you does
        // the same, and every read in progress ends (SPEC 6.7) and goes out at once with what waits.
        .onDisappear {
            NewsAddedStore.shared.disappear()
            NewsForYouStore.shared.disappear()
            NewsReadMetrics.shared.stop()
            NewsEvents.shared.flushNow()
            NewsUndoToast.setHeld(false)
        }
        // The ••• menu lives above the `.searchable` and cannot read `isSearching`; it reads this copy
        // when a choice runs, so a focused EMPTY field blocks its morph too (ANIMATIONS 2.3).
        .onChange(of: searchActive, initial: true) { _, now in
            model.searchActive = now
        }
        // The search cover hides the list's toast ("X hidden" + Undo): its clock waits until the
        // cover goes, so Undo is never lost behind it.
        .onChange(of: searchCovers, initial: true) { _, covers in
            NewsUndoToast.setHeld(covers)
        }
        // Search in news mode (SPEC 8.10): the query goes to the post search (0.6 s debounce in the
        // store); an empty field ends it (reads stop, results go) and the feed comes back where it was.
        .onChange(of: query, initial: true) { _, q in
            model.searchText = q
            if q.isEmpty {
                NewsSearchStore.shared.clear()
            } else {
                NewsSearchStore.shared.query = q
            }
        }
    }

    /// The list (L2). Section 0 is the top content (Friends heading + the ONE long-lived strip);
    /// `topContentID` only changes when the strip comes or goes, so the strip is never rebuilt.
    private var feed: some View {
        NewsFeedListView(content: query.isEmpty ? .feed(model.segment) : .search(NewsSearchStore.shared.results),
                         mode: model.mode,
                         topContent: AnyView(NewsTopContent(showsStrip: showsStrip, actions: actions, model: model)),
                         topContentID: showsStrip ? 1 : 0,
                         router: router,
                         // A pinch switched the mode in the list (morph + haptic done there): the
                         // page only stores it, so the button's arrows and the disk copy follow.
                         onModeChange: { m in
                             MainActor.assumeIsolated { model.listChangedMode(m) }
                         })
            // Under the bars, like the chat list's table, so the search field folds with the list
            // and the bar's glass has content under it.
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            // ⛔ TAP SEARCH -> THE STORY ROW SAT UNDER THE FIELD (owner 2026-12-03, second report,
            // after fa8d0300e's place lock did not hold): the list is a hosted UIKit list under the
            // bar, and while search opens its place is UIKit's correction plus ours, which can leave
            // the Friends row behind the glass. A focused field with no text is a search page of its
            // own, as the chat list's (`ChatSearchOverlay`) and a native results controller: the
            // feed is covered edge to edge, so nothing sits under the bar whatever the list's
            // offset. Typed text swaps the list to its results (which start at the bar's bottom).
            .accessibilityHidden(searchCovers)
            .overlay {
                if searchCovers {
                    Color(uiColor: .systemBackground).ignoresSafeArea()
                }
            }
    }

    /// Sends the Filter Topics change the server does not have yet (closing the sheet, the page back,
    /// the app back); once it is taken For you starts over without those topics. A send that fails
    /// on close says so; the change stays marked and goes again at the next appear or foreground.
    private func sendTopics(sayIfFailed: Bool) {
        let store = NewsInterestsStore.shared
        // While the sheet is up its ticks are still changing: they go when it closes.
        guard sayIfFailed || (store.excludedDirty && !model.showsTopicSheet) else { return }
        let router = model.router
        Task { @MainActor in
            if await store.saveExcluded() {
                router.refilterForYou()
            } else if sayIfFailed, store.excludedDirty {
                router.showToast("Couldn't save, will retry")
            }
        }
    }

    /// The field is up with nothing typed: the feed is covered (see `feed`).
    private var searchCovers: Bool { isSearching && query.isEmpty }

    /// Search is up: the field is active or holds text (ANIMATIONS 2.3 blocks a mode TAP then).
    private var searchActive: Bool { isSearching || !query.isEmpty }

    private func segmentTapped(_ tapped: NewsSegment) {
        // Search shows its own results: the island does nothing until it ends.
        guard query.isEmpty else { return }
        switch NewsPageRules.segmentTap(tapped, selected: model.segment, transitioning: router.isTransitioning) {
        case .ignore:
            return
        case .goToTopOfAdded:
            router.goToTopOfAdded()
        case .scrollToTop:
            router.scrollToTop()
        case .switchTo(let s):
            // The shutter, the per-segment offsets and revalidate/appear are the list's (L2).
            model.setSegment(s)
            router.switchSegment(s)
        }
    }

    /// The page's half of the router (SPEC 13): pushes go on the Stories tab's own path; media and
    /// links go to the touch lane's router.
    private func wireRouter() {
        let pathBinding = $path
        let model = self.model
        router.push = { route in pathBinding.wrappedValue.append(route) }
        router.openMedia = { post, index, view in
            MainActor.assumeIsolated { NewsOpenRouter.openMedia(post, index: index, from: view) }
        }
        router.openLink = { url, post, surface in
            MainActor.assumeIsolated { NewsOpenRouter.openLink(url, post: post, surface: surface) }
        }
        // Stage 3: the list's own segment choice ("Open Added") and its "Find channels".
        router.segmentChanged = { s in model.setSegment(s) }
        router.openFindChannels = { pathBinding.wrappedValue.append(NewsPageRoute.findChannels) }
        model.openHiddenChannels = { pathBinding.wrappedValue.append(NewsPageRoute.hiddenChannels) }
        model.openSettings = { pathBinding.wrappedValue.append(NewsPageRoute.settings) }
    }

    /// Stage 3 pushes. "Find channels" is today's channel directory; a channel opened from it goes on
    /// this same path the way a For you post opens it (its chat when followed, else its guest page).
    @ViewBuilder private func pageDestination(_ route: NewsPageRoute) -> some View {
        switch route {
        case .hiddenChannels:
            NewsHiddenChannelsPage()
        case .settings:
            let pathBinding = $path
            NewsSettingsPage(openHidden: { pathBinding.wrappedValue.append(NewsPageRoute.hiddenChannels) },
                             openTopics: { model.showsTopicSheet = true })
        case .findChannels:
            let pathBinding = $path
            DiscoverChannelsView(onOpen: { cid, handle in
                let me = AuthService.shared.uid ?? ""
                if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }),
                   c.users.contains(me) || c.isFollower(me) {
                    pathBinding.wrappedValue.append(NewsRoute.followed(ChatTarget(id: cid, name: c.title, photo: c.avatarUrl), mid: ""))
                } else {
                    pathBinding.wrappedValue.append(NewsRoute.publicChannel(PublicGroupTarget(cid: cid, name: handle), mid: ""))
                }
            }, opensInPlace: true, embedded: true)
        }
    }

    /// SPEC 8.7: a followed, run or member channel opens as today's chat; any other channel opens its
    /// guest page, and following from there swaps the chat in at the same place on the stack. The jump
    /// to the post (`mid`) is `NewsOpenRouter.openPost`'s job (it sets the pending message id).
    @ViewBuilder private func destination(_ route: NewsRoute) -> some View {
        switch route {
        case let .followed(t, _):
            if OfficialChannel.isOfficial(t.id) {
                OfficialChatView().id(t.id)
            } else {
                ThreadView(cid: t.id, title: t.name, photoUrl: t.photo)
                    .id(t.id)
                    .environment(\.chatPushesInOwnStack, true)
            }
        case let .publicChannel(t, _):
            PublicGroupSheet(target: t, pushed: true, openInStack: { chat in
                var p = path
                if !p.isEmpty { p.removeLast() }
                p.append(chat)
                path = p
            })
            .id(t.id)
            .environment(\.chatPushesInOwnStack, true)
            .toolbar(.hidden, for: .tabBar)
            .background(TabBarReturnsWithPop())
        case let .channelInfo(cid):
            // A row's avatar or name (owner 2026-12-03): the page the channel's chat header opens.
            // No chat under it here, so it closes itself on Unfollow (`fromStory`) instead of
            // leaving a page about a channel already gone from the follow list.
            // Owner 2026-12-04: no tab bar over a profile opened from the feed (as a chat opened from
            // it); it slides back with the Back swipe.
            Group {
                if OfficialChannel.isOfficial(cid) {
                    OfficialChatInfoView().id(cid)
                } else {
                    GroupInfoView(cid: cid, fromStory: true)
                        .id(cid)
                        .environment(\.chatPushesInOwnStack, true)
                }
            }
            .toolbar(.hidden, for: .tabBar)
            .background(TabBarReturnsWithPop())
        }
    }
}

/// Section 0 of the News list: "Friends ›" and the stories strip, then the 8 pt gap to the feed
/// (SPEC 8.1 items 3-5). It reads `StoryDoorState` and `ProfileStore` itself, so the list never has to
/// rebuild it to pass a new freeze or a new name: the hosted view redraws on its own.
struct NewsTopContent: View {
    let showsStrip: Bool
    let actions: NewsStripActions
    /// Stage 3: read for the search text, so this hosted view redraws itself when a search starts or
    /// ends (the list never rebuilds it, SPEC 8.1 [M57]).
    let model: NewsPageModel

    init(showsStrip: Bool, actions: NewsStripActions, model: NewsPageModel) {
        self.showsStrip = showsStrip
        self.actions = actions
        self.model = model
    }

    var body: some View {
        let q = model.searchText
        VStack(spacing: 0) {
            if !q.isEmpty {
                NewsSearchHeader(query: q, showsFriends: showsStrip, actions: actions)
            }
            // The strip stays mounted during a search (never rebuilt), only folded away.
            stripBlock
                .frame(height: q.isEmpty ? nil : 0, alignment: .top)
                .opacity(q.isEmpty ? 1 : 0)
                .clipped()
                .allowsHitTesting(q.isEmpty)
                .accessibilityHidden(!q.isEmpty)
        }
        // The rollout closed (panel) or the server refused: For you goes back to All, no menu entry
        // left to change it from.
        .onChange(of: NewsTopicFilter.available) { _, now in
            // An open sheet closes too: a pick from it would ask for a topic again.
            if !now { model.showsTopicSheet = false }
            if !now, NewsForYouStore.shared.topic != nil { model.router.selectTopic(nil) }
        }
    }

    @ViewBuilder private var stripBlock: some View {
        let door = StoryDoorState.shared
        let me = ProfileStore.shared.me
        VStack(spacing: 0) {
            // The topic pill (owner 2026-12-03): For you only, while a topic is on, under the search
            // field, above Friends. Folded with the strip while searching (above). Tap = back to All.
            if model.segment == .forYou, NewsTopicFilter.available,
               let title = NewsTopicFilter.pillTitle(selected: NewsForYouStore.shared.topic,
                                                    topics: NewsInterestsStore.shared.topics) {
                NewsTopicPill(title: title) { model.router.selectTopic(nil) }
            }
            if showsStrip {
                NewsFriendsHeading(action: actions.onFriends)
                // THE SAME STRIP, ONE INSTANCE (SPEC 8.1 [M57]): its long press, the open/close morph
                // and the uploading card are all its own. The order is held for the session and the
                // rings while the viewer is up, exactly as the old page's strip did.
                StoriesRow(meName: me?.name ?? "You",
                           mePhoto: me?.photoUrl,
                           freezeOrder: door.isOpen || door.orderHeldForSession,
                           freezeRings: door.isOpen,
                           onCompose: actions.onCompose,
                           onOpen: { g in actions.onOpen(g, []) },
                           onMessage: actions.onMessage,
                           onProfile: actions.onProfile,
                           onOpenUploading: actions.onOpenUploading,
                           onPostedStories: actions.onPostedStories,
                           fourAcross: true,
                           onOpenInOrder: actions.onOpen)
            }
            Color.clear.frame(height: 8)
        }
    }
}

/// "Friends ›" (SPEC 8.1 item 3 [M58]): a Button that appends to the path, never a NavigationLink in a
/// hosted cell. Same type, size and touch area as the old page's section heading (17 bold, 12 bold
/// chevron, 14 above / 8 below, full width).
struct NewsFriendsHeading: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text("Stories").font(.headline.weight(.bold)).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, GlowStoryCardView.margin)
            .padding(.top, 14)
            .padding(.bottom, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(.isHeader)
    }
}

/// SEARCH IN NEWS MODE, the part above the post rows (SPEC 8.10, stage 3): "Friends" (today's friend
/// story matches, at most 3, "Show all" opens the rest in place), then the "Posts" heading over the
/// list's result rows. Nothing found anywhere: the chat list's "No Results". The rows themselves are
/// the list's (`.search` content: current mode, no swipe, Share only).
struct NewsSearchHeader: View {
    let query: String
    /// Stories switched off: no Friends section, posts only.
    let showsFriends: Bool
    let actions: NewsStripActions
    @State private var showAll = false

    static let friendsShown = 3

    var body: some View {
        let q = query.lowercased()
        let _ = StoryHiddenState.shared.tick   // a Show Stories / Undo redraws the matches
        let friends: [StoryGroup] = !showsFriends ? [] : StoriesRepository.shared.others
            .filter { !StoryPrefs.isHidden($0.authorUid) && $0.name.lowercased().contains(q) }
        let search = NewsSearchStore.shared
        let posts = search.results
        let shown = showAll ? friends : Array(friends.prefix(Self.friendsShown))
        VStack(alignment: .leading, spacing: 0) {
            if !friends.isEmpty {
                HStack {
                    Text("Stories").font(.headline.weight(.bold))
                    Spacer(minLength: 0)
                    if friends.count > Self.friendsShown && !showAll {
                        Button("Show all") { showAll = true }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.fariinAction)
                    }
                }
                .padding(.horizontal, StoryListRow.margin)
                .padding(.top, 16)
                .padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
                ForEach(shown) { g in
                    Button { actions.onOpen(g, friends) } label: {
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
                }
            }
            if !posts.isEmpty {
                Text("Posts")
                    .font(.headline.weight(.bold))
                    .padding(.horizontal, NewsRowMetrics.side)
                    .padding(.top, friends.isEmpty ? 12 : 20)
                    .padding(.bottom, 4)
                    .accessibilityAddTraits(.isHeader)
            } else if friends.isEmpty && !search.isLoading && search.failed {
                // The server part failed: say so, not "No Results" (review fix).
                VStack(spacing: 8) {
                    Text("Couldn't search posts.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button("Retry") { search.retry() }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.fariinAction)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 40)
                .transition(.opacity)
            } else if friends.isEmpty && !search.isLoading && !search.isShort {
                ContentUnavailableView.search(text: query)
                    .padding(.top, 40)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // ANIMATIONS 16.6: the empty state fades in and out (0.2 s easeInOut).
        .animation(.easeInOut(duration: 0.2), value: search.isLoading || search.failed || posts.isEmpty)
        .onChange(of: query) { _, _ in showAll = false }
    }
}
