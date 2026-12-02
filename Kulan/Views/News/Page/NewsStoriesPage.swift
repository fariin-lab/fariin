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
/// Stage 2: the island still shows "Added" alone (For you hidden until stage 3). The mode button sits in
/// the bar's trailing slot (tap = Compact <-> Expanded, long press = the News menu); the same menu is in
/// the ••• menu. The mode and the segment live in `NewsPageModel`, held by `StoriesTabView`. Everyone
/// without the gate never builds this view at all: `StoriesTabView` keeps today's page in its `else`
/// branches.
struct NewsStoriesPage: View {
    let model: NewsPageModel
    @Binding var path: NavigationPath
    let showsStrip: Bool
    /// Today's friend-story search results while the field has text (stage 1 has no post search,
    /// SPEC 8.10 is stage 3). Laid OVER the feed, so the feed stays mounted and keeps its place.
    let searchOverlay: AnyView?
    let actions: NewsStripActions

    /// True while the search field is up (the `.searchable` on the Stories page is above this view).
    @Environment(\.isSearching) private var isSearching

    private var router: NewsListRouter { model.router }

    init(model: NewsPageModel, path: Binding<NavigationPath>, showsStrip: Bool,
         searchOverlay: AnyView?, actions: NewsStripActions) {
        self.model = model
        self._path = path
        self.showsStrip = showsStrip
        self.searchOverlay = searchOverlay
        self.actions = actions
    }

    var body: some View {
        ZStack {
            feed
            if let searchOverlay {
                searchOverlay
                    .background(Color(.systemBackground))
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                NewsSegmentIsland(segments: NewsPageRules.stageSegments,
                                  selected: model.segment,
                                  // SPEC 6.3 [M30]: the accent dot after "Added" while Added has unread.
                                  showsUnreadDot: NewsAddedStore.shared.hasUnread,
                                  onTap: { tapped in segmentTapped(tapped) })
            }
            // The island is its own glass; without this iOS 26 wraps it in a second capsule [m31].
            .sharedBackgroundVisibility(.hidden)
            // SPEC 8.1: the mode button in the trailing slot; its long press is the News menu (8.6).
            ToolbarItem(placement: .topBarTrailing) {
                NewsModeButton(model: model, searchActive: searchActive)
            }
        }
        .navigationDestination(for: NewsRoute.self) { route in destination(route) }
        // appear() restores the disk copy once, then revalidates; it is also what sets the store's uid
        // (account switch) and its `visible` flag. A bare revalidate() here did nothing at all.
        .onAppear {
            wireRouter()
            NewsAddedStore.shared.appear()
        }
        // A push, a tab switch or the page going away (flag off) all land here: the store stops its
        // foreground revalidation until the page is back. SPEC 6.2 [M20]'s foreground revalidate is
        // the store's own willEnterForeground observer, which only runs while `visible`.
        .onDisappear {
            NewsAddedStore.shared.disappear()
        }
        // The ••• menu lives above the `.searchable` and cannot read `isSearching`; it reads this copy
        // when a choice runs, so a focused EMPTY field blocks its morph too (ANIMATIONS 2.3).
        .onChange(of: searchActive, initial: true) { _, now in
            model.searchActive = now
        }
    }

    /// The list (L2). Section 0 is the top content (Friends heading + the ONE long-lived strip);
    /// `topContentID` only changes when the strip comes or goes, so the strip is never rebuilt.
    private var feed: some View {
        NewsFeedListView(content: .feed(model.segment),
                         mode: model.mode,
                         topContent: AnyView(NewsTopContent(showsStrip: showsStrip, actions: actions)),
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
    }

    /// Search is up: the field is active or holds text (ANIMATIONS 2.3 blocks a mode TAP then).
    private var searchActive: Bool { isSearching || searchOverlay != nil }

    private func segmentTapped(_ tapped: NewsSegment) {
        switch NewsPageRules.segmentTap(tapped, selected: model.segment, transitioning: router.isTransitioning) {
        case .ignore:
            return
        case .goToTopOfAdded:
            router.goToTopOfAdded()
        case .scrollToTop:
            router.scrollToTop()
        case .switchTo(let s):
            // Stage 3 (For you): the shutter, offsets and revalidate/appear are the list's (L2).
            model.segment = s
            router.switchSegment(s)
        }
    }

    /// The page's half of the router (SPEC 13): pushes go on the Stories tab's own path; media and
    /// links go to the touch lane's router.
    private func wireRouter() {
        let pathBinding = $path
        router.push = { route in pathBinding.wrappedValue.append(route) }
        router.openMedia = { post, index, view in
            MainActor.assumeIsolated { NewsOpenRouter.openMedia(post, index: index, from: view) }
        }
        router.openLink = { url, post, surface in
            MainActor.assumeIsolated { NewsOpenRouter.openLink(url, post: post, surface: surface) }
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
        }
    }
}

/// Section 0 of the News list: "Friends ›" and the stories strip, then the 8 pt gap to the feed
/// (SPEC 8.1 items 3-5). It reads `StoryDoorState` and `ProfileStore` itself, so the list never has to
/// rebuild it to pass a new freeze or a new name: the hosted view redraws on its own.
struct NewsTopContent: View {
    let showsStrip: Bool
    let actions: NewsStripActions

    init(showsStrip: Bool, actions: NewsStripActions) {
        self.showsStrip = showsStrip
        self.actions = actions
    }

    var body: some View {
        let door = StoryDoorState.shared
        let me = ProfileStore.shared.me
        VStack(spacing: 0) {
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
                           cornerOverlaps: true,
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
                Text("Friends").font(.system(size: 17, weight: .bold)).foregroundStyle(.primary)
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
