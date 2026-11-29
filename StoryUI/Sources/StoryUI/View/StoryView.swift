//
//  StoryView.swift
//  StoryUI (iOS)
//
//  Created by Tolga İskender on 28.04.2022.
//

import SwiftUI
import AVFoundation

public struct StoryView: View {
    
    @StateObject private var viewModel = StoryViewModel()
    @Binding private var isPresented: Bool
    /// This viewer's own visit, and every viewer on screen right now (see `onDisappear`).
    @State private var visit = UUID()
    private static var liveVisits = Set<UUID>()
    
    // Private properties
    private var stories: [StoryUIModel]
    private var selectedIndex: Int
    /// Story id to open on, ahead of first-unseen — see `StoryViewModel.requestedStoryId`.
    private var startStoryId: String?
 
    // Public properties
    let userClosure: UserCompletionHandler?
    let onProfile: ((StoryUIUser) -> Void)?
    let onUserChanged: ((String) -> Void)?   // fires the current bucket id on open + each page change
    let onItemSeen: ((String) -> Void)?      // fires each individual story id as it becomes visible
    /// Fires the story id on screen the moment it changes, with NO watched gate — see
    /// `StoryDetailView.onItemChanged`. Answer "what am I looking at" with this one, never with
    /// `onItemSeen`, which is a receipt and is withheld while a story is paused or held.
    let onItemChanged: ((String) -> Void)?
    let onDrag: ((CGFloat) -> Void)?         // swipe-down amount (so the host can hide its overlays)
    let showMore: Bool                      // show the header "…" dropdown menu
    let onSwipeUp: (() -> Void)?            // up-swipe → host opens the views sheet
    let onSwipeUpChanged: ((CGFloat) -> Void)?   // live upward drag amount → real-time sheet open
    let onSwipeUpEnded: ((CGFloat, CGFloat) -> Void)?   // (translation +up, velocity +up) on release
    let dismissEnabled: Bool               // install the library's native DOWN swipe-down-to-dismiss pan
    let swipeUpEnabled: Bool               // install the library's UP pan (false → host owns swipe-up)
    /// The host owns the close: install a down pan that only REPORTS, and let the host animate the
    /// card back into whatever it was opened from. Takes precedence over `dismissEnabled`.
    let heroDismiss: Bool
    let onHeroDrag: ((StoryHeroPhase, CGPoint, CGPoint) -> Void)?
    /// The owner's bar, drawn INSIDE my own page so it travels with it. See `StoryDetailView.ownerBar`.
    let ownerBar: ((String) -> AnyView)?
    let ownerBarHeight: CGFloat


    /// Stories and isPresented required, selectedIndex is optional default: 0
    /// - Parameters:
    ///   - stories: all stories to show
    ///   - selectedIndex: current story index selected by user
    ///   - isPresented: to hide and show for closing storyView
    ///   - onProfile: tap a story's avatar/name header → that user's profile
    public init(
        stories: [StoryUIModel],
        selectedIndex: Int = 0,
        startStoryId: String? = nil,
        isPresented: Binding<Bool>,
        userClosure: UserCompletionHandler? = nil,
        onProfile: ((StoryUIUser) -> Void)? = nil,
        onUserChanged: ((String) -> Void)? = nil,
        onItemSeen: ((String) -> Void)? = nil,
        onItemChanged: ((String) -> Void)? = nil,
        onDrag: ((CGFloat) -> Void)? = nil,
        showMore: Bool = false,
        onSwipeUp: (() -> Void)? = nil,
        onSwipeUpChanged: ((CGFloat) -> Void)? = nil,
        onSwipeUpEnded: ((CGFloat, CGFloat) -> Void)? = nil,
        dismissEnabled: Bool = true,
        swipeUpEnabled: Bool = true,
        heroDismiss: Bool = false,
        onHeroDrag: ((StoryHeroPhase, CGPoint, CGPoint) -> Void)? = nil,
        ownerBar: ((String) -> AnyView)? = nil,
        ownerBarHeight: CGFloat = 0
    ) {
        self.stories = stories
        self.selectedIndex = selectedIndex
        self.startStoryId = startStoryId
        self._isPresented = isPresented
        self.userClosure = userClosure
        self.onProfile = onProfile
        self.onUserChanged = onUserChanged
        self.onItemSeen = onItemSeen
        self.onItemChanged = onItemChanged
        self.onDrag = onDrag
        self.showMore = showMore
        self.onSwipeUp = onSwipeUp
        self.onSwipeUpChanged = onSwipeUpChanged
        self.onSwipeUpEnded = onSwipeUpEnded
        self.dismissEnabled = dismissEnabled
        self.swipeUpEnabled = swipeUpEnabled
        self.heroDismiss = heroDismiss
        self.onHeroDrag = onHeroDrag
        self.ownerBar = ownerBar
        self.ownerBarHeight = ownerBarHeight
    }
    
    /// My own story is always a SINGLE bucket, and it is the only place the viewers-sheet morph
    /// runs — so it gets the solo host, which has no UIPageViewController and no UIScrollView for
    /// the morph to fight (the reference app's shape: one plain container, transformed live). Friends keep
    /// the pager for user-to-user cube paging.
    private var isSoloMine: Bool { stories.count == 1 && (stories.first?.isMine ?? false) }

    public var body: some View {
        if isPresented {
            Group {
                if isSoloMine {
                    StorySoloPager(
                        viewModel: viewModel,
                        isPresented: $isPresented,
                        userClosure: userClosure,
                        onProfile: onProfile,
                        onItemSeen: onItemSeen,
                        onItemChanged: onItemChanged,
                        showMore: showMore,
                        onDragChanged: { dy in onDrag?(dy) },
                        onCommit: {
                            var t = Transaction()
                            t.disablesAnimations = true
                            withTransaction(t) { isPresented = false }
                        },
                        onCancel: { onDrag?(0) },
                        onSwipeUpChanged: { up in onSwipeUpChanged?(up) },
                        onSwipeUpEnded: { t, v in onSwipeUpEnded?(t, v) },
                        dismissEnabled: dismissEnabled,
                        heroDismiss: heroDismiss,
                        onHeroDrag: { p, t, v in onHeroDrag?(p, t, v) },
                        ownerBar: ownerBar,
                        ownerBarHeight: ownerBarHeight
                    )
                } else {
                    // UIKit pager owns left/right (flat slide) AND the swipe-down dismiss. The card moves in pure
                    // UIKit (the pan sets the view transform directly = native smooth), so no SwiftUI offset here.
                    // The down pan uses require(toFail:) on the pager scroll, so slide and dismiss never overlap.
                    StoryPager(
                        viewModel: viewModel,
                        isPresented: $isPresented,
                        userClosure: userClosure,
                        onProfile: onProfile,
                        onItemSeen: onItemSeen,
                        onItemChanged: onItemChanged,
                        showMore: showMore,
                        onDragChanged: { dy in onDrag?(dy) },   // fade the host overlays as the card slides
                        // Swipe-commit close: the card has ALREADY slid off in UIKit, so remove the cover with
                        // NO dismissal animation. Letting the host's zoom-back transition play here re-laid-out
                        // the still-mounted story content into the shrinking cover frame — image and reply bar
                        // exploded across a stretched black card for ~0.3s on every fast-flick close. The hero
                        // zoom-back stays for the X button / auto-close (they dismiss via other paths).
                        onCommit: {
                            var t = Transaction()
                            t.disablesAnimations = true
                            withTransaction(t) { isPresented = false }
                        },
                        onCancel: { onDrag?(0) },               // sprang back; restore overlays
                        onSwipeUp: { onSwipeUp?() },            // up-swipe → host opens the views sheet
                        onSwipeUpChanged: { up in onSwipeUpChanged?(up) },
                        onSwipeUpEnded: { t, v in onSwipeUpEnded?(t, v) },
                        dismissEnabled: dismissEnabled,
                        swipeUpEnabled: swipeUpEnabled,
                        heroDismiss: heroDismiss,
                        onHeroDrag: { p, t, v in onHeroDrag?(p, t, v) },
                        ownerBar: ownerBar,
                        ownerBarHeight: ownerBarHeight
                    )
                }
            }
            .ignoresSafeArea()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: viewModel.currentStoryUser) { new in onUserChanged?(new) }   // mark each viewed bucket
            .onAppear {
                Self.liveVisits.insert(visit)
                startStory()
            }
            .onDisappear {
                // ⛔ ONLY THE LAST LIVE VIEWER TEARS DOWN THE SHARED STATE — owner 2026-11-29: a repost's
                // "Abdi >" pill opened the original as a black page with an endless spinner. That hop
                // swaps the content of the SAME screen (`StoryDoor.swapToOwnStory`, `replaceContent`),
                // so the new viewer appears first and the old one disappears after it. The old one's
                // cleanup below is process wide: it paused the new story, released its players, and
                // `cancelAll` threw away the download the new clip had just joined, whose answer then
                // never came (`VideoDownloads.cancelAll`). So each viewer counts itself out, and the
                // process-wide cleanup runs only when no viewer is left on screen. A set of visits,
                // not a single "newest" slot: with one slot, a second viewer closing first cleared it
                // and the first one then skipped the cleanup for good, leaving downloads running.
                // This viewer's own item views go with its view tree as SwiftUI dismounts it.
                Self.liveVisits.remove(visit)
                guard Self.liveVisits.isEmpty else { return }
                stopVideo()
                // ⚠️ AND THE TRANSFERS THEMSELVES, which nothing anywhere in the app could stop.
                // `cancelStaleWindow` only ever ran from inside the viewer, on an item change, so
                // closing a ring right after its last item — the moment the lookahead has just
                // fired off up to three clips — left the phone pulling 15 to 25MB for stories that
                // will never be opened, with the app already back in a chat. On the mobile data a
                // lot of this app's users are on, that is the single most expensive thing it did
                // without being asked.
                StoryPrefetcher.cancelAll()
            }
        }
    }
    
    private func startStory() {
        guard !stories.isEmpty else { return }

        viewModel.stories = stories
        // Handed over before the first page resolves its own index, because `resumeIndex()` reads it
        // during that resolution.
        viewModel.requestedStoryId = startStoryId

        let index = stories.indices.contains(selectedIndex) ? selectedIndex : .zero
        let storyUser = stories[index]

        viewModel.currentStoryUser = storyUser.id

        if !storyUser.stories.isEmpty {
            viewModel.stories[index].isSeen = true
        }
    }

    /// ⚠️ AND EVERY RETAINED ITEM VIEW GOES WITH THE VIEWER, WHICHEVER WAY IT CLOSED.
    ///
    /// A retained view holds a live `AVPlayer`. The store only retains while the viewers sheet is
    /// engaged, so a viewer torn down with the sheet still up would leave one or two players alive
    /// behind a chat list — paused, but holding a decoder. The door and the presenter both call this
    /// on their own close paths; this is the belt for a teardown neither of them saw, and it is
    /// idempotent.
    private func stopVideo() {
        NotificationCenter.default.post(name: .pauseStory, object: nil)
        StoryVideoHost.viewerClosed()
    }
}
