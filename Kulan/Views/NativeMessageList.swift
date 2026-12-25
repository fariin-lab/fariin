import SwiftUI
import UIKit
import Combine

extension Notification.Name {
    /// "Take me to the newest message." Posted by the down-arrow button, answered by whichever
    /// message list is currently on screen — see `jumpToNewestRequested` for why it is a wire rather
    /// than a piece of state.
    static let chatListJumpToNewest = Notification.Name("chatListJumpToNewest")
}

// UIKit-backed conversation list. A UICollectionView hosts our existing SwiftUI rows (MessageBubble etc.)
// via UIHostingConfiguration, so no bubble feature is lost â€” only the scroll container differs.
//
// ============================================================================================
// TOP-DOWN, THE WAY THE REFERENCE APP'S LIST IS (2026-08-25, un-inverting the 2026-07-28 rewrite)
// ============================================================================================
// From 2026-07-28 to today this list was drawn UPSIDE DOWN: the collection view carried a scaleY(-1)
// transform, every cell carried the counter-flip, item 0 was the newest message at content y = 0, and
// paging history appended beyond the far edge so nothing the reader could see ever moved. That bought
// a real thing: "keep the reader still" became a property of the coordinate system instead of a
// calculation, and a family of scroll-jump bugs died with it. The record of those bugs, and of the
// four fixes that each found a real cause before the inversion, is in the git history of this file.
//
// IT IS TOP-DOWN AGAIN, AND THE REASON IS THE HEADER (owner, 2026-08-25: "where is the iOS 26 Liquid
// Glass blur in the top header? [The reference app] has it."). That blur is not a view anybody writes;
// it is the system's scroll edge effect, which iOS 26 draws under a navigation bar for any scroll view
// by default. Their list is a plain top-down collection view, so they get it free. Ours was inverted,
// and the system's effect cannot tell which edge is which on a mirrored scroll view: on device it
// washed the whole chat three separate ways in July, and five hand-made blur bands failed after that.
// The verdict written at the old setup site ended: "the honest answer is to stop imitating it and
// un-invert the list so Apple's own effect works." This is that.
//
// WHAT THE UN-INVERSION KEEPS, so the jump family does not simply come back:
//
//   * Heights are still measured up-front (UIHostingController.sizeThatFits at the real width, cached
//     by row id) and fed to a layout that stacks exact frames. Cells never self-size and the first
//     frame drawn is final. That was never the problem.
//   * The continuity mechanism is unchanged and it was always orientation-agnostic: the visible row
//     nearest the coordinate origin is the anchor, its frame is mapped before and after every change,
//     and the difference rides the layout's own `contentOffsetAdjustment` INSIDE the update
//     transaction, never a frame late. In the inverted list that delta was almost always zero. Here it
//     is non-zero for exactly the changes that happen ABOVE the reader: a page of history landing, a
//     row above them growing, a deletion above them. Same one formula, one net behind it.
//   * "At the newest message" is `contentOffset.y >= maxContentOffsetY - 5`, which depends on
//     contentSize. That is the dependency the inversion removed, and the reason it was removed is
//     written down: a keyboard fold could shrink the maximum under a reader in history and read as
//     "at the bottom". Every place that asks the question now asks it at rest, with the layout
//     settled, and the keyboard path asks it against the clearance it last established, i.e. BEFORE
//     geometry moves (see `updateInsets`).
//
// What can bite again, said plainly: a row the reader has never seen, sized wrong by the off-screen
// sizer (see `sizerRefused`), now sits ABOVE them after a page-in, and a wrong height there is a jump
// of that many points when the row finally renders and corrects. The reference app carries the same
// exposure with the same mitigation, measurement before layout, and lives with it.
struct NativeMessageList: UIViewControllerRepresentable {
    var rowIds: [String]                       // stable ids in CHRONOLOGICAL order (Message.rowId)
    var rowSignatures: [String: String] = [:]  // per-row CONTENT signature â†’ same-ids apply reconfigures ONLY changed rows
    var row: (String) -> AnyView               // ThreadView builds the full row (date/divider/bubble) for an id
    // UIKit bubble migration: messages the native path fully supports (plain 1:1 delivered text) render
    // as UIKit cells â€” no SwiftUI, no per-cell animation/re-measure during scroll. The models arrive as a
    // SNAPSHOT DICTIONARY resolved once per body run (not a live closure): measure() and the cell
    // provider read the same frozen routing, so a state flip can never route a row differently between
    // its measurement and its render (the mismatch that stranded the layout when this path first ran).
    var rowModels: [String: MessageRowModel] = [:]
    // Bumped by ThreadView only when the model dictionary is genuinely rebuilt. `repaintUikitCells` walks
    // the visible cells on every SwiftUI update, and the body re-runs on typing flags, presence dots and
    // keyboard focus â€” all of which leave the models identical. Comparing one integer skips that walk.
    var uikitModelsVersion: Int = 0
    /// ⛔ BUILT HERE, NOT IN THE CHAT'S BODY (builds 974 and 975 crashed, owner's .ips 2026-10-18): a
    /// main-thread STACK OVERFLOW while the rows were built at the bottom of ThreadView's deep SwiftUI
    /// body chain. Handed over as a function, the rows are built from `updateUIViewController`, whose
    /// stack does not carry that chain. Returns the models and their version. Nil = use the two above.
    var rowModelsProvider: (() -> ([String: MessageRowModel], Int))? = nil
    /// A card drawn ABOVE the oldest message, at the very start of the history (Kasim 2026-10-22: the
    /// group's welcome card stays after the first message). nil = none. `historyHeaderKey` changes
    /// whenever what the card shows changes; the card is re-hosted and re-measured only then.
    var historyHeader: AnyView? = nil
    var historyHeaderKey: String? = nil
    /// The chat is known to hold no rows (a channel with no posts): the card is all there is to show.
    var headerIsWholeChat = false
    /// The chat is a channel. Only a channel gives up a held first land at the newest row (1:1 and
    /// groups keep their unread / notification target landing, however slow the page-in).
    var isChannel = false
    // The UIKit rows route their taps back up through these. A link, a quote, a reaction badge, the
    // retry line and a group sender are rectangles in the row's plan, so the CELL hit-tests them and
    // reports which one was hit — no gesture recogniser per element, and a row with none of them
    // installs nothing.
    /// The tapped link and the row it sits in (a story link's card in that row is the open's anchor).
    var onTapLink: (URL, String?) -> Void = { _, _ in }
    var onTapQuote: (String) -> Void = { _ in }              // jump to the quoted message
    var onTapStoryQuote: (_ rowId: String, _ replyId: String) -> Void = { _, _ in }
    var onTapMedia: (String) -> Void = { _ in }        // the picture opens the viewer
    var onTapPill: (String) -> Void = { _ in }         // a view-once photo or voice note
    var onTapAlbumTile: (_ rowId: String, _ index: Int) -> Void = { _, _ in }
    var onTapFile: (String) -> Void = { _ in }
    var onToggleVoice: (String) -> Void = { _ in }
    var onTapStoryReplyCard: (String) -> Void = { _ in }
    var onTapLinkCard: (String) -> Void = { _ in }
    var onTapLinkProfile: (String) -> Void = { _ in }
    var onTapLocation: (String) -> Void = { _ in }
    var onTapPollResults: (String) -> Void = { _ in }   // 2026-10-19 the poll footer
    var onTapQuotes: (String) -> Void = { _ in }        // 2026-11-06 a channel post's quotes bar
    var onTapForwardSource: (String) -> Void = { _ in } // 2026-11-10 "Forwarded from <source>"
    var onTapContactCard: (String) -> Void = { _ in }
    var onTapContactMessage: (String) -> Void = { _ in }
    var onTapReactions: (String) -> Void = { _ in }
    /// A tap on one pill: (row id, emoji). True = handled (a channel reacts), so no sheet opens.
    var onTapReactionPill: (String, String) -> Bool = { _, _ in false }
    var onTapShare: (String) -> Void = { _ in }   // a channel post's share button (2026-10-29)
    var onTapRetry: (String) -> Void = { _ in }
    /// The failed-send question, anchored to the red badge (2026-09-27). nil = fall back to onTapRetry.
    var failedActions: (String) -> FailedMessageActions? = { _ in nil }
    var onCancelUpload: (String) -> Void = { _ in }
    var onToggleSelect: (String) -> Void = { _ in }
    var onTapSender: (String) -> Void = { _ in }
    var onTapCallRow: (String) -> Void = { _ in }
    /// A button under a notice: (message id, action id). See `NoticeRow.actions`.
    var onTapNoticeAction: (String, String) -> Void = { _, _ in }
    var onTapPinNotice: (String) -> Void = { _ in }
    var uikitMenu: (String) -> UIMenu? = { _ in nil }        // long-press menu for UIKit-routed rows
    var onUikitDoubleTap: (String) -> Void = { _ in }        // double-tap quick reaction (heart)
    /// Rows drawn in SwiftUI that still take the double-tap reaction (the official channel, whose
    /// every bubble is SwiftUI). Off for everything else, so the chat's hosted rows are unchanged.
    var hostedDoubleTap: (String) -> Bool = { _ in false }
    // CUSTOM LONG-PRESS MENU (experiment — see CMContextMenu.swift). ThreadView supplies the row's
    // actions and reaction config; the controller owns the press, the snapshot and the overlay.
    var customMenuActions: (String) -> [CMAction] = { _ in [] }
    var customReactConfig: (String) -> (emojis: [String], selected: String?, extras: Bool, more: Bool)? = { _ in nil }
    var onCustomReact: (String, CMReactionSelection) -> Void = { _, _ in }
    var onMenuCloseKeyboard: () -> Bool = { false }          // closes if open; returns whether it WAS open
    var onMenuRestoreKeyboard: () -> Void = {}
    var onReachedTop: () -> Void               // near the oldest loaded row -> page older
    var selecting: Bool = false                // selection mode â€” drives the selection-animation land gate
    /// Their `wasShowingSelectionUI`. Half of the pair the rows render from, so the list can tell a
    /// slide-out pass from the pass that takes the circle out of the cell.
    var wasSelecting: Bool = false
    // The initial scroll position: when the conversation has unread messages, the FIRST open lands with
    // the first-unread row (its unread divider) near the top â€” not at the newest. Consumed exactly once at
    // first open; nil (or an id outside the loaded window) falls back to the newest message.
    var initialScrollId: String? = nil
    /// How far below the viewport's top the restored row should sit, in points. Applied only to the
    /// `initialScrollId` landing, and only when that id came from a saved reading position.
    var initialScrollOffset: CGFloat? = nil
    /// The top inset `initialScrollOffset` was measured against (`ChatReadingPosition.topInset`).
    /// A restored landing is not revealed until the live inset matches it; see `revealWhenLandingIsFinal`.
    var initialScrollTopInset: CGFloat? = nil
    /// ⛔ HOLD THE FIRST LAND. True while `ThreadView` is paging a saved reading position back into
    /// the window (its row was older than the warm cache): landing now would go to the newest, and
    /// the restore would then be a visible jump. The list is at alpha 0 until it lands, so the hold
    /// costs nothing to look at. The owner drops it on every path, deadline included.
    var holdFirstLand: Bool = false
    /// True once the chat's first SERVER window has been applied (`ThreadRepository.serverWindowSettled`).
    /// The landing hold lasts until then (capped), not a fixed second; see `armLandingHold`. Defaults
    /// true so a list with no live repository keeps the plain 1.2s hold.
    var liveWindowSettled: Bool = true
    /// ⛔ WHERE THE READER IS, FOR REOPENING THE CHAT — the reference app's `lastVisibleInteraction`
    /// plus its on-screen position. Reported from the list's own settle points, because this
    /// controller is the only thing that knows which row is at the top of the viewport and by how
    /// much it is clipped. `nil` means "at the newest message", which is the absence of a position
    /// rather than a kind of one — see `ChatScrollStore.clear`.
    var onReadingPosition: (ChatReadingPosition?) -> Void = { _ in }
    /// The row ids on screen, reported from the same settle points as the reading position, for the
    /// voice-note auto-download window (`MediaAutoDownloader.noteViewport`).
    var onViewportRows: ([String]) -> Void = { _ in }
    var canSwipeReply: (String) -> Bool = { _ in false }   // is this rowId reply-eligible (on the server)?
    var onSwipeReply: (String) -> Void = { _ in }          // swipe past threshold released â†’ reply to this rowId
    /// Multi-action swipe (2026-11-08, gated): the slots this row offers, nil = the plain reply swipe.
    var swipeMenu: (String) -> MultiSwipe.Menu? = { _ in nil }
    /// Released on Forward or the bottom slot (Reply still goes through `onSwipeReply`).
    var onSwipeAction: (String, MultiSwipe.Slot) -> Void = { _, _ in }
    var loadingOlder: Bool = false             // show the top spinner while older messages page in
    // Composer bar height (SwiftUI-measured). Extra clearance at the VISUAL BOTTOM so the newest message
    // clears the bar: the list is full-bleed UNDER the composer, so the composer's own safe-area inset is
    // not folded for us. It goes into contentInset.bottom; see updateInsets().
    var composerBarHeight: CGFloat = 0
    var voiceControl: Int = 0                  // 0 none · 1 pause · 2 continue — the recording's floating control
    var onVoiceControlTap: () -> Void = {}
    // Bumped by ThreadView from inside a SWIFTUI context-menu action (e.g. Select). UIKit's
    // context-menu callbacks cannot see SwiftUI-presented menus, so this is how the controller learns
    // "a menu is dismissing right now" and holds cell reloads until the animation is over.
    var menuActionTick: Int = 0
    /// Bumped by ThreadView the instant Send is tapped — before it clears the input and the reply
    /// banner. The list holds its offset until the row lands; see `noteSendTick`.
    var sendTick: Int = 0
    // Height of the top overlay (pinned-message bar) the list runs UNDER. The floating date pill drops below
    // it so it isn't hidden behind the pin (the reference app behavior). 0 â†’ pill sits at its normal top position.
    var topOverlayHeight: CGFloat = 0
    /// (lift, side): how far the composer stands above the keyboard, and its side inset — both
    /// measured where the controller places the bar, so SwiftUI's floating overlays sit on the
    /// bar's own edges without computing them a second time.
    var onTopInset: (CGFloat) -> Void = { _ in }   // reports the GEOMETRIC nav-bar overlap (UIKit safe area â€” reliable)
    // Whether the floating jump-to-latest button should be on screen. Reported on its own instead of
    // being derived from `isAtBottom`, because the two answer different questions: isAtBottom decides
    // whether the reader gets MOVED (44pt, and half the conversation reads it), while the button is
    // only an affordance and now waits far longer. See `shouldShowJumpButton`. Defaulted, so the
    // announcements list, which has no such button, passes nothing.
    /// How far the composer stands above the keyboard, and its side inset, for the floating
    /// overlays that SwiftUI still draws. See the note at the report site.
    var onComposerGeometry: (CGFloat, CGFloat) -> Void = { _, _ in }
    var onJumpButtonVisibility: (Bool) -> Void = { _ in }
    @Binding var isAtBottom: Bool
    @Binding var scrollTarget: String?         // set to a rowId to scroll it into view (reply/search jump), then cleared
    // Day label for the floating date pill, resolved from a rowId. Called from scrollViewDidScroll and
    // rendered by a UIKit pill INSIDE the controller â€” so scrolling no longer writes SwiftUI state (a
    // per-tick `topVisibleId` binding write re-ran the whole ThreadView tree mid-scroll = the round-trip
    // that made scrolling feel unstable). Reading repo.items here is a pure read; it triggers no re-render.
    var dayLabelFor: (String) -> String?
    // ⛔ THE COMPOSER IS PLACED BY THIS CONTROLLER NOW, not by SwiftUI's `safeAreaBar` — see
    // `bottomBarContainer`. Its STATE still comes from ThreadView, which owns the text, the
    // banners and every action; only the PLACEMENT moved, which is the whole fix.
    var composerState: ChatComposerState? = nil
    var composerActions: ChatComposerActions? = nil
    var composerRecorder: AudioRecorder? = nil
    /// The system layout margin (16/20 per device), read by ThreadView's `SystemChromeReader`. The
    /// bar's side and bottom insets are DERIVED from it and the keyboard by the controller itself —
    /// see `positionBottomBar` — so the rest/keyboard switch happens inside the keyboard's animation.
    var composerMargin: CGFloat = 20
    /// The conversation id. The UIKit rows decrypt their own thumbnails, so they need the key's
    /// scope — the SwiftUI rows got it from the closure that built them.
    var cid: String = ""

    /// ⛔ **THE THIRD DARK-MODE LEVER — owner, 2026-09-02: a chat with a wallpaper is always dark.**
    ///
    /// The other two are in `ThreadView`: the `dark` flag it passes into every model, and a
    /// `\.colorScheme` override for its SwiftUI children. Neither reaches here. **A hosted UIKit
    /// view resolves a dynamic `UIColor` from its OWN trait collection**, and this side of the chat
    /// is full of them — `BubblePalette.receivedFill`, `.label`, `.secondaryLabel`, every colour the
    /// composer's bar draws itself in. Left alone they would answer for the phone's appearance while
    /// the SwiftUI half answered dark, and the chat would draw itself in two appearances at once.
    ///
    /// ⚠️ ONE FLAG COVERS BOTH UIKIT SURFACES because the composer moved INTO this controller — the
    /// bar is a subview of `vc.view`, and `overrideUserInterfaceStyle` cascades to subviews. If the
    /// bar is ever hosted separately again, it needs its own.
    ///
    /// ⚠️ Declared LAST, so the memberwise init's argument order at the call site is unchanged for
    /// everything above it.
    var forceDark: Bool = false
    /// Disable Sharing › No Screenshots: the list draws inside the secure canvas (owner, 2026-10-03).
    /// Declared after `forceDark` for the same argument-order reason.
    var noScreenshots: Bool = false
    /// The chat list's long-press peek: no header there, so no header blur over the top messages
    /// (owner, 2026-10-11). The opened chat keeps its blur. Declared last for the same reason.
    var hidesHeaderBlur: Bool = false
    /// ⛔ WHY THE ROWS CHANGED — owner 2026-10-21, the open jump. The cache's rows show first and the
    /// server's window lands later; without a reason the list read that swap as a live arrival and
    /// glided or let rows move. Anything but `.live` keeps the reader where they are: at the newest
    /// message if they were there, else on their anchor row. `updateReasonVersion` is the repo's
    /// `itemsVersion`, so one reason is spent on the one update it came with. Declared last, as above.
    var updateReason: MessageListUpdateReason = .live
    var updateReasonVersion: Int = -1
    /// The repo's `itemsVersion` whose rows fade in (~0.2 s): the Undo of a Clear Messages (owner
    /// 2026-11-21), so the rows come back softly instead of popping in. -1 = none. Declared last, as above.
    var fadeInVersion: Int = -1
    /// Customize screenshot (owner 2026-11-13): the rows that were really on screen when the phone
    /// took a screenshot, top to bottom. nil = this list does not offer it (peek, channels).
    /// Declared last, as above.
    var onScreenshotRows: (([String]) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> MessageListController {
        let vc = MessageListController()
        vc.coordinator = context.coordinator
        context.coordinator.controller = vc
        vc.loadViewIfNeeded()   // force viewDidLoad now so collectionView + dataSource exist before apply
        vc.liftsOverTabBar = context.environment.inSplitDetail
        return vc
    }

    func updateUIViewController(_ vc: MessageListController, context: Context) {
        context.coordinator.parent = self
        vc.loadViewIfNeeded()
        // The tab bar stays over the right-hand pane of a wide window; the composer rests on it.
        if vc.liftsOverTabBar != context.environment.inSplitDetail {
            vc.liftsOverTabBar = context.environment.inSplitDetail
        }
        vc.setCaptureProtected(noScreenshots)
        vc.setHeaderBlurHidden(hidesHeaderBlur)
        vc.headerIsWholeChat = headerIsWholeChat
        vc.isChannel = isChannel
        vc.setHistoryHeader(historyHeader, key: historyHeaderKey)
        // The dark pin, before anything reads a colour. `.unspecified` is the way back to the
        // phone's own appearance, NOT `.light` — a chat whose wallpaper is removed has to start
        // following the system again rather than being pinned the other way.
        // ⚠️ Assigned only on a change: setting it re-resolves every dynamic colour in the subtree
        // and fires `traitCollectionDidChange` on every live cell, and this method runs on every
        // SwiftUI update — typing flags, presence dots and keyboard focus all land here.
        let wanted: UIUserInterfaceStyle = forceDark ? .dark : .unspecified
        if vc.overrideUserInterfaceStyle != wanted { vc.overrideUserInterfaceStyle = wanted }
        // ⛔ THE SEND HOLD IS ARMED BEFORE THE COMPOSER IS APPLIED. Since the bar moved into the
        // controller, `applyComposer` is where the reply banner's collapse actually happens (the
        // bar re-lays out, reports its new height, and the container shrinks on the spot). The tick
        // used to be noted thirty lines further down — AFTER that shrink — so the hold was not in
        // place when the clearance dropped, the bottom-pinned offset followed the bar down, and the
        // glide then carried it back up. His report, 2026-08-26, keyboard open: "tap Reply, press
        // Send, the message briefly moves underneath the composer and then jumps back into place."
        vc.noteSendTick(sendTick)
        // BEFORE apply: the bar's own height feeds the list's bottom clearance, and a clearance a
        // pass late is a reader left short.
        if let st = composerState, let acts = composerActions, let rec = composerRecorder {
            vc.applyComposer(state: st, actions: acts, recorder: rec, margin: composerMargin)
        } else {
            // Selection, search, blocked, a message request: SwiftUI draws the bar for those, so
            // ours must leave rather than sit under it. See `hideComposer`.
            vc.hideComposer()
        }
        let provided = rowModelsProvider?()
        let rowModels = provided?.0 ?? self.rowModels
        let uikitModelsVersion = provided?.1 ?? self.uikitModelsVersion
        vc.animateStyleChange(to: rowModels.values.first?.plain, in: cid)
        vc.rowModels = rowModels   // BEFORE apply: measure + cell provider see the same frozen routing
        // ⛔ WARM EVERY PICTURE'S PLACEHOLDER OFF THE MAIN THREAD, HERE, BEFORE ANY OF THEM IS
        // DEQUEUED. Measured from his log, 2026-08-30: media rows averaged 2.0ms and peaked at
        // 8.3ms — a whole frame at 120Hz — while text averaged 0.5ms. The peak is the FIRST
        // appearance of a picture, which decodes its own blurhash or its inline thumbnail inside
        // the cell, on the main thread, in the frame it lands. Both results are cached, so the
        // cache only ever made the second appearance free and left the first one as expensive as
        // it always was.
        //
        // ⚠️ THE TEXT STACK WAS THE WRONG SUSPECT, and this comment is here so nobody re-suspects
        // it. UILabel typesetting on the main thread is the textbook answer and it is what I was
        // about to rewrite; the measurement said 0.5ms and sent the work here instead.
        vc.warmMediaPlaceholders(rowModels)
        vc.cid = cid
        vc.uikitMenu = uikitMenu
        vc.onUikitDoubleTap = onUikitDoubleTap
        vc.hostedDoubleTap = hostedDoubleTap
        vc.onTapLink = onTapLink
        vc.onTapQuote = onTapQuote
        vc.onTapStoryQuote = onTapStoryQuote
        vc.onTapMedia = onTapMedia
        vc.onTapPill = onTapPill
        vc.onTapAlbumTile = onTapAlbumTile
        vc.onTapFile = onTapFile
        vc.onToggleVoice = onToggleVoice
        vc.onTapStoryReplyCard = onTapStoryReplyCard
        vc.onTapLinkCard = onTapLinkCard
        vc.onTapLinkProfile = onTapLinkProfile
        vc.onTapLocation = onTapLocation
        vc.onTapPollResults = onTapPollResults
        vc.onTapQuotes = onTapQuotes
        vc.onTapForwardSource = onTapForwardSource
        vc.onTapContactCard = onTapContactCard
        vc.onTapContactMessage = onTapContactMessage
        vc.onTapReactions = onTapReactions
        vc.onTapReactionPill = onTapReactionPill
        vc.onTapShare = onTapShare
        vc.onTapRetry = onTapRetry
        vc.failedActions = failedActions
        vc.onCancelUpload = onCancelUpload
        vc.onToggleSelect = onToggleSelect
        vc.onTapSender = onTapSender
        vc.onTapCallRow = onTapCallRow
        vc.onTapPinNotice = onTapPinNotice
        vc.onTapNoticeAction = onTapNoticeAction
        vc.customMenuActions = customMenuActions
        vc.customReactConfig = customReactConfig
        vc.onCustomReact = onCustomReact
        vc.onMenuCloseKeyboard = onMenuCloseKeyboard
        vc.onMenuRestoreKeyboard = onMenuRestoreKeyboard
        vc.setComposerBarHeight(composerBarHeight)
        vc.onVoiceControlTap = onVoiceControlTap
        vc.onComposerGeometry = onComposerGeometry
        vc.setVoiceControl(voiceControl)
        vc.onReadingPosition = onReadingPosition
        vc.onViewportRows = onViewportRows
        vc.onScreenshotRows = onScreenshotRows
        vc.initialScrollOffset = initialScrollOffset
        vc.setTopOverlayHeight(topOverlayHeight)
        // (`noteSendTick` is at the top of this method — it has to precede `applyComposer`.)
        vc.noteMenuActionTick(menuActionTick)   // BEFORE setSelecting/apply: arm the dismissal grace first
        vc.setSelectionState(selecting: selecting, wasSelecting: wasSelecting)
        vc.initialScrollId = initialScrollId
        vc.initialScrollTopInset = initialScrollTopInset
        vc.setHoldFirstLand(holdFirstLand)   // after the id and offset it will land with, before the apply
        vc.setLiveWindowSettled(liveWindowSettled)   // before the apply that carries the server window
        vc.canSwipeReply = canSwipeReply
        vc.onSwipeReply = onSwipeReply
        vc.swipeMenu = swipeMenu
        vc.onSwipeAction = onSwipeAction
        vc.dayLabelFor = dayLabelFor
        vc.onTopInset = onTopInset
        vc.setLoadingOlder(loadingOlder)
        vc.rowSignatures = rowSignatures
        // The scroll target RIDES the apply (a jump is a scroll ACTION attached to the load, landed
        // atomically with it). Calling scrollTo after apply was a race: for a jump into older history
        // (ensureLoaded â†’ page older), apply's async completion ran AFTER the scroll had already happened
        // and stomped it ("reply/search jump doesn't work").
        // owner audit 2026-10-06 chat #85: the binding is only cleared on the next runloop turn, so
        // any other update in the same turn handed the same target in again and the jump ran twice
        // (a second glide on top of the first). A target is consumed once; the async clear below
        // re-arms it, so tapping the same quote again later still jumps.
        let coord = context.coordinator
        let freshTarget: String? = (scrollTarget != nil && scrollTarget == coord.consumedScrollTarget)
            ? nil : scrollTarget
        if let t = scrollTarget { coord.consumedScrollTarget = t }
        vc.noteUpdateReason(updateReason, version: updateReasonVersion)   // before the apply it describes
        vc.noteFadeIn(version: fadeInVersion, itemsVersion: updateReasonVersion)
        vc.apply(rowIds: rowIds, scrollTarget: freshTarget)
        // Belt-and-braces from the 325 field failure: push geometry-neutral model changes (read ticks)
        // STRAIGHT onto the visible uikit cells â€” even if the reconfigure chain misses, ticks repaint.
        // Only when the models actually changed: `repaintIfMetaChanged` reads nothing but the model, so an
        // identical dictionary can have nothing to repaint, and this used to walk every visible cell on
        // every body run.
        if vc.lastRepaintedModelsVersion != uikitModelsVersion {
            vc.lastRepaintedModelsVersion = uikitModelsVersion
            vc.repaintUikitCells()
        }
        if freshTarget != nil {
            DispatchQueue.main.async {
                scrollTarget = nil   // one-shot
                coord.consumedScrollTarget = nil
            }
        }
    }

    final class Coordinator {
        var parent: NativeMessageList
        weak var controller: MessageListController?
        /// The jump already handed to the list and not yet cleared from the binding (chat #85).
        var consumedScrollTarget: String?
        init(_ parent: NativeMessageList) { self.parent = parent }
    }
}

/// TRUE WHILE A ROW IS BEING RENDERED BY THE OFF-SCREEN SIZER rather than by a real cell.
///
/// ⛔ THE SIZER RENDERS THE SAME VIEW AS THE CELL, SIDE EFFECTS AND ALL — owner, 2026-08-25, on the
/// chat reopening in the wrong place. `measure()` hands `parent.row(id)` to a `UIHostingController`
/// that lives in the view hierarchy (at alpha 0, deliberately, so it inherits traits). SwiftUI does
/// not know that host is a measuring rig: it fires `onAppear` for whatever is in it. The row's
/// `onAppear` inserts its id into ThreadView's visible-rows set and schedules the "where I left off"
/// save — so measuring a row told the app that row was ON SCREEN, and the position it then persisted
/// was a row nobody was looking at.
///
/// Rows read this and skip anything that reports visibility. Nothing about their LAYOUT changes, which
/// is the point: the measurement has to stay identical to the render, and only the side effect goes.
private struct MeasuringRowKey: EnvironmentKey { static let defaultValue = false }

/// THE WIDTH THE ROW IS BEING LAID OUT AT, from the list, for anything in a row that sizes itself
/// against "the width". `MessageBubble.maxBubbleWidth` used to read `AppWindow.bounds.width`,
/// which equals the list on a phone and is wrong the moment the list is narrower than the screen
/// (iPad multitasking, Stage Manager). Set identically on the sizer and on the cell, so measurement
/// and render still agree; only the number they agree on is now the right one.
private struct RowWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 0 }

extension EnvironmentValues {
    var isMeasuringRow: Bool {
        get { self[MeasuringRowKey.self] }
        set { self[MeasuringRowKey.self] = newValue }
    }
    var rowWidth: CGFloat {
        get { self[RowWidthKey.self] }
        set { self[RowWidthKey.self] = newValue }
    }
}

/// Report a row's on-screen visibility, except when the off-screen sizer is the one rendering it.
struct RowVisibilityReporter: ViewModifier {
    @Environment(\.isMeasuringRow) private var isMeasuring
    var onVisible: () -> Void
    var onHidden: () -> Void
    func body(content: Content) -> some View {
        content
            .onAppear { if !isMeasuring { onVisible() } }
            .onDisappear { if !isMeasuring { onHidden() } }
    }
}

// Per-cell rendered-height report (SwiftUI truth). Scoped per hosting cell, so cells never interfere.
private struct RowHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

// Hardened collection view: Auto Layout transiently zeroes frames during presentation, and accepting a
// zero size destroys the contentOffset/scroll state.
//
// The pre-inversion file also overrode contentOffset to reject UIScrollView's internal pre-content
// reset to zero, which snapped a top-down list to its very first message. That override is NOT back:
// it was a blanket refusal, and a blanket refusal also eats a legitimate scroll to the top. If the
// snap reappears, the answer is the layout's `targetContentOffset(forProposedContentOffset:)`
// (the reference app's route), not this class.
/// When a message long-press last lifted. Read by ThreadView's tap-to-close-keyboard, which hears the
/// same lift; see `MessageListController.handleCustomPress`.
@MainActor enum MessagePressStamp {
    static var last = Date.distantPast
}

/// When a tap last landed ON a message bubble. Read by ThreadView's tap-to-close-keyboard, which
/// keeps the keyboard for it; see `MessageListController.stampBubbleTap`.
@MainActor enum MessageBubbleTouch {
    static var last = Date.distantPast
}

final class HardenedCollectionView: UICollectionView {
    /// True while this view lays out its cells (dequeues, willDisplay, didEndDisplaying happen
    /// inside), and `onDidLayout` runs once at the end of every pass. The run-avatar placement
    /// rides on it: one pass per layout instead of one per cell (perf audit 2026-11-11, L10).
    private(set) var isLayingOut = false
    var onDidLayout: (() -> Void)?

    override func layoutSubviews() {
        isLayingOut = true
        super.layoutSubviews()
        isLayingOut = false
        onDidLayout?()
    }

    override var frame: CGRect {
        get { super.frame }
        set { if newValue.width > 0, newValue.height > 0 { super.frame = newValue } }
    }
    override var bounds: CGRect {
        get { super.bounds }
        set { if newValue.width > 0, newValue.height > 0 { super.bounds = newValue } }
    }
    /// ⛔ NO SCROLL POSITION BEFORE THERE IS CONTENT — the reference app's own guard, read from
    /// their `ConversationCollectionView` and ported 2026-08-25.
    ///
    /// ⚠️ A WRITE OF ZERO-OR-LESS INTO AN EMPTY LAYOUT IS NEVER A READER'S INTENT. It is a stray
    /// correction landing in the gap between a reset and the first measure — the layout has no
    /// frames yet, so every bound computes to the top — and it parks the list at the top of an
    /// empty list, which is precisely where the first real content then appears. The size guards
    /// above cover the same window for geometry; this covers it for position.
    override var contentOffset: CGPoint {
        get { super.contentOffset }
        set {
            if contentSize.height < 1, newValue.y <= 0 { return }
            super.contentOffset = newValue
        }
    }
}

/// The bottom bar's container, which reports any touch inside itself. See `bottomBarContainer`.
final class BarTouchView: UIView {
    var onTouch: (() -> Void)?
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let v = super.hitTest(point, with: event)
        // A real finger only — a nil event is a layout-time query, the same rule
        // `VoiceBubbleView.hitTest` follows.
        if event != nil, bounds.contains(point) { onTouch?() }
        return v
    }
}

final class MessageListController: UIViewController, UICollectionViewDelegate, UIGestureRecognizerDelegate {
    var coordinator: NativeMessageList.Coordinator!
    private var collectionView: UICollectionView!

    /// The diffable list normally reconfigures without animations. Fade only on
    /// an effective change to this chat, leaving selection, playback and scrolling intact.
    func animateStyleChange(to plain: Bool?, in chat: String) {
        guard chat == cid, let plain, let previous = rowModels.values.first?.plain,
              previous != plain else { return }
        hideParkedDate()
        guard let list = collectionView, list.window != nil, !UIAccessibility.isReduceMotionEnabled else { return }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = 0.4
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        list.layer.add(fade, forKey: "messageStyle")
    }
    private var layout: MessageLayout!

    // MARK: History header (the group card at the start of the chat)

    /// ⛔ A SUBVIEW OF THE LIST, NOT A ROW — Kasim 2026-10-22: the group's welcome card stays at the
    /// top of the history after messages arrive. A fake row would go through every id-keyed table
    /// here (heights, plans, routes, the date pill, the anchors); instead the layout starts the rows
    /// `headerHeight` lower (`MessageLayout.headerHeight`) and the card sits in that space, scrolling
    /// with the content. Only shown once the whole history is loaded (the caller decides), so it is
    /// never wedged between pages.
    private var historyHeaderHost: UIHostingController<AnyView>?
    private var historyHeaderKey: String?
    private var historyHeaderWidth: CGFloat = 0
    var headerIsWholeChat = false
    var isChannel = false
    /// A quote card's channel warmed once its row has stayed on screen (`scheduleQuoteWarm`): the
    /// pending wait per row id, and the channels already warmed from this list.
    private var quoteWarmWork: [String: DispatchWorkItem] = [:]
    private var quoteWarmed = Set<String>()

    func setHistoryHeader(_ content: AnyView?, key: String?) {
        guard key != historyHeaderKey else { return }
        historyHeaderKey = key
        if let content {
            if let host = historyHeaderHost {
                host.rootView = content
            } else {
                let host = UIHostingController(rootView: content)
                host.view.backgroundColor = .clear
                // Hidden until it stands where it will stay (see `placeHistoryHeader`).
                host.view.alpha = 0
                addChild(host)
                collectionView.addSubview(host.view)
                host.didMove(toParent: self)
                historyHeaderHost = host
            }
        } else if let host = historyHeaderHost {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
            historyHeaderHost = nil
        }
        historyHeaderWidth = 0   // re-measure
        layoutHistoryHeader()
        if content != nil { remeasureHistoryHeaderSoon() }
    }

    /// ⛔ THE CARD CAME ONLY WITH THE KEYBOARD — owner 2026-10-28: after a cold start the group card
    /// stayed away until the keyboard opened (typing changes the group doc, so the key changed and
    /// the card was measured again). The first measure runs while the new host is not on screen yet
    /// and can come back far too short (zero). Measured again on the next passes, until it is a real
    /// height or the tries run out (the card is never under 40 pt).
    private var headerRemeasureTries = 0
    private func remeasureHistoryHeaderSoon() {
        headerRemeasureTries = 0
        scheduleHeaderRemeasure()
    }
    private func scheduleHeaderRemeasure() {
        let delay = headerRemeasureTries == 0 ? 0.0 : 0.12
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.historyHeaderHost != nil else { return }
            self.headerRemeasureTries += 1
            self.historyHeaderWidth = 0
            self.layoutHistoryHeader()
            self.placeHistoryHeader()
            // Always a second pass (a short first measure is not always zero), then only while short
            // or still not shown.
            let waiting = self.layout.headerHeight < 40 || self.historyHeaderHost?.view.alpha == 0
            if self.headerRemeasureTries < 2 || (waiting && self.headerRemeasureTries < 8) { self.scheduleHeaderRemeasure() }
        }
    }

    /// ⛔ THE CARD SHOWS ONCE IT IS IN PLACE (owner 2026-11-01, three screenshots: nothing, then the
    /// card under the header, then at the bottom). It is made at the top of the list, and a short
    /// chat only sits at the bottom once the top inset is written, so for a moment it was drawn under
    /// the header. A reader at the newest is put there first, then the card comes in. The last
    /// try shows it wherever it is: late is better than missing.
    private func placeHistoryHeader() {
        guard let host = historyHeaderHost, host.view.alpha == 0 else { return }
        let lastTry = headerRemeasureTries >= 7
        guard lastTry || (layout.headerHeight >= 40 && view.window != nil) else { return }
        updateInsets()
        if (lastKnownDistanceFromBottom ?? 0) <= Self.atNewestTolerance {
            UIView.performWithoutAnimation {
                collectionView.setContentOffset(CGPoint(x: 0, y: maxContentOffsetY), animated: false)
            }
        }
        let top = view.convert(host.view.frame, from: collectionView).minY
        guard top >= view.safeAreaInsets.top || lastTry else { return }
        // ⛔ AN EMPTY CHANNEL'S CARD IS NOT LATE (owner 2026-11-02: "you fixed only a channel with
        // posts"). The card lives inside the list, and the list stays invisible until its first rows
        // land. With no rows coming that was `scheduleEmptyReveal`'s 0.6 s. Known empty, the card is
        // the final picture, so the list shows now, with no fade.
        guard !didReveal else {
            UIView.animate(withDuration: 0.15) { host.view.alpha = 1 }
            return
        }
        host.view.alpha = 1
        if headerIsWholeChat, currentIds.isEmpty { reveal() }
    }

    /// Measures the card at the list's width and moves the rows by the difference, keeping every
    /// row where it is on screen (the offset follows the rows down or up by the same amount).
    private func layoutHistoryHeader() {
        let w = collectionView.bounds.width
        var height: CGFloat = 0
        if let host = historyHeaderHost {
            guard w > 0 else { return }   // asked again from viewDidLayoutSubviews once there is a width
            if w != historyHeaderWidth {
                historyHeaderWidth = w
                height = ceil(host.sizeThatFits(in: CGSize(width: w, height: .greatestFiniteMagnitude)).height)
                host.view.frame = CGRect(x: 0, y: 0, width: w, height: height)
            } else {
                height = host.view.frame.height
            }
        }
        let delta = height - layout.headerHeight
        guard abs(delta) > 0.5 else { return }
        let keep = collectionView.contentOffset
        layout.headerHeight = height
        layout.generation += 1
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        UIView.performWithoutAnimation {
            collectionView.setContentOffset(CGPoint(x: keep.x, y: keep.y + delta), animated: false)
        }
        updateInsets()
    }
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
    private var reg: UICollectionView.CellRegistration<UICollectionViewCell, String>!

    // LAYOUT ORDER IS CHRONOLOGICAL: index 0 is the OLDEST loaded message and the newest is last, the
    // same order ThreadView hands us. Nothing is reversed anywhere.
    private var currentIds: [String] = []
    private var heights: [String: CGFloat] = [:]   // rowId -> exact measured height (cell-size cache)
    private var measuredWidth: CGFloat = 0
    private var hostWidth: CGFloat = 0             // final cell width, pinned into each hosted row's first layout

    // Off-screen SwiftUI sizer: hosts a row and returns its exact height for a given width (no display).
    // A child VC so it inherits our trait collection (Dynamic Type), matching the on-screen render.
    private let sizer = UIHostingController(rootView: AnyView(Color.clear))

    // Load-older indicator: a small spinner pinned at the top of the screen while older messages page in.
    // A fixed overlay, not a cell and not an inset, so it can never disturb the exact-frame layout.
    private let topSpinner = UIActivityIndicatorView(style: .medium)
    /// Zero-height, invisible, pinned to `view.keyboardLayoutGuide.topAnchor`. Its resolved
    /// frame is the only way to ask "is the system guide actually moving on this OS" — see
    /// `adoptSystemKeyboardGuide`.
    private let keyboardTracker = UIView()

    /// The top inset the first landing was computed against, and whether that landing is still
    /// waiting to be re-applied against a corrected one. See `repinIfTopInsetArrived`.
    private var landedTopInset: CGFloat?
    private var awaitingInitialRepin = false

    private var didFirstLand = false          // the first open has been positioned
    /// The 2 s reveal wait gave up on a land that never came: the land goes to the newest row, past
    /// any hold and any saved or unread target (see `emptyRevealTick`).
    private var firstLandForcedNewest = false
    private var didReveal = false             // hidden until the first frame is final
    private var scheduledEmptyReveal = false  // one-shot fallback for a genuinely-empty / slow-decrypt chat
    private var sendAnimating = false         // an animated send/receive glide is in flight
    private var needsRefreshOnSettle = false  // a refresh blocked by an ANIMATION â†’ coalesced, lands when it ends
    /// A row in this chat has carried a run photo (groups only); until then no pass is ever made.
    private var chatHasRunAvatars = false
    private var runAvatarPinNeeded = false
    private var pendingSettleHeights: Set<String> = []   // rows whose height changed while an animation blocked us
    var initialScrollId: String?              // first-unread rowId â†’ the FIRST open lands here
    var initialScrollOffset: CGFloat?         // and where in the viewport it should sit, if restored
    var initialScrollTopInset: CGFloat?       // and the top inset that offset was measured against
    var onReadingPosition: (ChatReadingPosition?) -> Void = { _ in }
    var onViewportRows: ([String]) -> Void = { _ in }
    var onScreenshotRows: (([String]) -> Void)? = nil
    /// See the SwiftUI side's `holdFirstLand`. Read by `performFirstLandIfReady` only, so it means
    /// nothing once the first land has happened.
    private var holdFirstLand = false
    func setHoldFirstLand(_ hold: Bool) {
        guard hold != holdFirstLand else { return }
        holdFirstLand = hold
        if hold { firstLandWasHeld = true }
        // A release has to ask for the land itself: the apply that would have landed may already be
        // behind us. Next turn, not now, so the apply in this same update (if there is one) has put
        // its snapshot in first; the row being landed on may be in that very apply. Idempotent by
        // `didFirstLand`, so an apply completion getting there first costs nothing.
        if !hold, !didFirstLand {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // An EMPTY chat with a stale saved position: the hold skipped the empty-state reveal
                // and the land bails on no rows, so without this the chat stayed blank (check,
                // 2026-10-07). The same one-shot reveal the unheld path schedules.
                if self.currentIds.isEmpty { self.scheduleEmptyReveal() } else { self.performFirstLandIfReady() }
            }
        }
    }
    /// The first land waited for a saved row to be paged in (diagnostics only, see `reopenLog`).
    private var firstLandWasHeld = false

    /// See the SwiftUI side's `liveWindowSettled` and `armLandingHold`. When the server's window
    /// arrives inside the hold, the hold is cut back to the plain 1.2s after the land, but never to
    /// less than 0.4s from now: that window is applied in this same update, and its apply completion
    /// is one of the movers the hold has to catch.
    private var liveWindowSettled = true
    func setLiveWindowSettled(_ settled: Bool) {
        guard settled != liveWindowSettled else { return }
        liveWindowSettled = settled
        if settled { PerfTrace.mark("chat_open_server_settled") }   // owner 2026-10-21 timing log
        guard settled, didFirstLand, Date() < landingHoldUntil else { return }
        landingHoldUntil = max(landedAt.addingTimeInterval(1.2), Date().addingTimeInterval(0.4))
        reopenLog("server window settled inside the hold; hold ends in \(Int(landingHoldUntil.timeIntervalSinceNow * 1000))ms")
    }

    /// ⛔ THE REASON FOR THE NEXT LAND — owner 2026-10-21, the open jump. A non-live reason (the
    /// cache's rows, the server's window replacing them, a re-decrypt, a page of history) waits here
    /// until an apply actually lands it, so a land parked behind the gate keeps it. A live update
    /// arriving while a non-live one still waits does not overwrite it: both land in the one apply,
    /// and holding the reader still is the safe answer for the pair (the reference app's reload
    /// marks every visible row stationary).
    private var pendingUpdateReason: MessageListUpdateReason?
    private var lastUpdateReasonVersion = Int.min
    func noteUpdateReason(_ reason: MessageListUpdateReason, version: Int) {
        guard version != lastUpdateReasonVersion else { return }
        lastUpdateReasonVersion = version
        if reason != .live { pendingUpdateReason = reason }
    }
    /// A Clear Messages' Undo (owner 2026-11-21): the rows that come back fade in. Armed only when
    /// the update it names is the one arriving now, spent by the next land that changes the rows.
    private var lastFadeInVersion = -1
    private var fadeInNextLand = false
    func noteFadeIn(version: Int, itemsVersion: Int) {
        guard version >= 0, version != lastFadeInVersion else { return }
        lastFadeInVersion = version
        if version == itemsVersion { fadeInNextLand = true }
    }
    /// A cross-fade from what the list showed to what it shows next, on the list's own layer: only
    /// what changed (the rows) visibly fades; the background is the same on both sides.
    private func fadeInIfArmed() {
        guard fadeInNextLand else { return }
        fadeInNextLand = false
        // A fade, not a move, so it stays under Reduce Motion too.
        let t = CATransition()
        t.type = .fade
        t.duration = 0.2
        t.timingFunction = CAMediaTimingFunction(name: .easeOut)
        collectionView.layer.add(t, forKey: "clearUndoFadeIn")
    }

    /// The reason the apply landing now carries, spent by that apply.
    private func takeUpdateReason() -> MessageListUpdateReason {
        defer { pendingUpdateReason = nil }
        return pendingUpdateReason ?? .live
    }

    /// ⚠️ TEMPORARY DIAGNOSTICS for the first-open-only reopen jump (owner, 2026-10-07: "only the
    /// first time I open the chat after opening the app"). Silent except for five seconds after a
    /// first land, so a device log of one reopen names which mover moved the reader, by how much and
    /// when. REMOVE once the cause is confirmed on a phone.
    private var landedAt = Date.distantPast
    private static var opensThisRun: [String: Int] = [:]
    /// Debug builds only (release audit 2026-11-10).
    private func reopenLog(_ what: @autoclosure () -> String) {
        #if DEBUG
        let t = Date().timeIntervalSince(landedAt)
        guard t >= 0, t <= 5 else { return }
        NSLog("[REOPEN] +%4.0fms %@", t * 1000, what())
        #endif
    }
    var lastRepaintedModelsVersion = -1       // -1 so the first update always repaints

    // Rows whose rendered height the SIZER can never reproduce (async content, e.g. link-preview cards).
    private var sizerRefused = Set<String>()
    /// The height a refused row actually RENDERED at. Once the sizer has been proven wrong for a row,
    /// this is that row's height everywhere — `measure()` returns it, so the apply path and the report
    /// path cannot hand the layout two different answers. See `reportHeight`.
    private var renderedHeights: [String: CGFloat] = [:]
    // ⛔ THE BOTTOM BAR LIVES HERE NOW — the reference app's own arrangement, read from their
    // `ConversationViewController+BottomBar.swift`: the bar is a subview of the CONVERSATION
    // controller and its bottom is pinned to the keyboard, so UIKit moves it inside the keyboard's
    // animation — the same animation this list's insets already ride. One clock, nothing to
    // coordinate.
    //
    // ⚠️ AND IT PINS TO `keyboardLayoutGuide.topAnchor`, EXACTLY AS THEIRS DOES. An earlier note
    // here said we could not, on the strength of build 682, where the guide never moved inside this
    // hosted controller — but that measurement predates the priming in `viewDidLoad`
    // (`_ = view.keyboardLayoutGuide`), which is the reference's own documented workaround for the
    // iOS 26 regression where a guide first read late reports the home-indicator height. Everything
    // that stood in for the guide — the notification observers, the band, the report, the finger
    // feeder — is deleted. See `keyboardOverlap`.
    //
    // ⚠️ AND THEIRS DOES NOT ATTACH EVERY BAR. `ConversationBottomBar.shouldAttachToKeyboardLayoutGuide`
    // is false for their blocking/error panels, which pin to the screen bottom instead — there is no
    // keyboard when you cannot type. Ours keeps its blocked / request / muted bars in SwiftUI for
    // the same reason.
    /// ⛔ THE MARGINS AROUND THE BAR ARE STILL THE BAR — his screenshot, 2026-08-28: tapping beside
    /// the "+", beside Send, or in the strip under the field closes the keyboard.
    ///
    /// `ChatComposerView.hitTest` already claims every point inside the BAR, control or bare padding,
    /// which fixed the gaps between its buttons. But the bar is inset from the screen edges by the
    /// composer margin and sits above the home indicator, and all of that belongs to this CONTAINER,
    /// not to the bar — so a tap there stamped nothing and the conversation's deferred dismissal went
    /// ahead. He circled exactly that band.
    ///
    /// Theirs has no such band to get wrong: their tap-to-dismiss is attached to the collection view,
    /// so no part of the input area is inside the recogniser at all. Ours cannot move the gesture
    /// there — that was tried and he rejected the feel of it on an A/B (builds 408-411) — so the same
    /// boundary is drawn from the other side, and this is where it has to end: the outermost view
    /// that is "the input area".
    let bottomBarContainer = BarTouchView()
    private var bottomBarHeight: NSLayoutConstraint?
    private var barLeading: NSLayoutConstraint?
    private var barTrailing: NSLayoutConstraint?
    private var barBottom: NSLayoutConstraint?
    private var barHeightC: NSLayoutConstraint?
    /// The container's top, tied to the bar's. Deactivated while the composer is hidden so the
    /// container can collapse — a hidden view still takes part in Auto Layout. See `hideComposer`.
    private var barTopPin: NSLayoutConstraint?
    /// The system layout margin, from ThreadView. The bar's insets are derived from it in
    /// `positionBottomBar`, which is the ONE writer of the bar's constraints.
    private var composerMargin: CGFloat = 20
    /// Under the pill when the bar rides the keyboard: the reference app's own vMargin,
    /// 0.5 * (56 - 40). Unchanged from the SwiftUI placement (ThreadView's `composerKeyboardGap`).
    private static let composerKeyboardGap: CGFloat = 8
    /// The pad above the pill, inside the bar's container: their toolbar's vMargin, the same
    /// 0.5 * (56 - 40) = 8. Was 6 (the 2026-08-26 audit).
    private static let barTopPad: CGFloat = 8
    /// How far the pill sinks below the safe-area line at rest, into the indicator band, the way
    /// the system bars sit (owner's number, 2026-08-24; ThreadView's `composerRestDip`).
    private static let composerRestDip: CGFloat = 5
    /// The composer, once ThreadView hands it over. Nil for the announcements list, which has none.
    private(set) weak var composerBar: UIView?


    /// A send has begun and its row has not landed yet: hold the offset so the composer's own
    /// shrink cannot walk the content down before the glide walks it back up. See `updateInsets`.
    private var sendHoldUntil = Date.distantPast
    private var lastSendTick = 0
    private var popGestureHooked = false                 // interactive-pop target attached once
    // The recognizer we attached to, so it can be released again. It belongs to the NAVIGATION
    // controller, which outlives every pushed thread, and a recognizer retains its targets — leaving
    // this attached kept the whole controller (its cells, height cache, sizer, repository and every
    // decrypted message) alive for the session, once per chat opened (audit).
    private weak var hookedPopGesture: UIGestureRecognizer?
    private var scrollWorkTimer: Timer?                  // 0.1s debounce for pagination + isAtBottom writes
    private var userScrolledSinceTimer = false           // the debounced work only pages on USER scrolls
    // Every programmatic animated scroll is tracked: while one is in flight, no land may invalidate the
    // layout under it. A 5s watchdog force-clears the flag if UIKit cancels the animation without a
    // completion callback â€” a wedged flag would block lands forever.
    private var programmaticScrollAnimating = false
    private var scrollAnimationWatchdog: Timer?
    private var lastLoadOlderAt = Date.distantPast       // pagination throttle (2s window)
    private var isDisappearing = false        // swipe-back / pop in progress â†’ freeze all content-offset work
    /// Where the reader was when this screen was covered by a pushed one (the profile, the gallery).
    /// `nil` means they were at the newest message, where the bound is the honest answer instead.
    private var anchorOnDisappear: ChatReadingPosition?
    /// ⛔ THEIR `isViewCompletelyAppeared`, AND `isDisappearing` WAS ONLY HALF OF IT. Theirs is set in
    /// `viewDidAppear` and cleared in `viewWillDisappear`, and it gates the lockstep shift alone
    /// (`} else if isViewCompletelyAppeared {`). Ours cleared its flag on the way out but raised it
    /// again in `viewWillAppear` — so coming BACK from a pushed screen the lockstep ran for the whole
    /// return transition, which is exactly the window where the keyboard is being restored and the
    /// composer re-measured, and offsets were written from geometry that had not settled. The leaving
    /// half stays `isDisappearing`, which must freeze more than the lockstep; this is the arriving half.
    private var isViewCompletelyAppeared = false
    /// ⛔ THE CLEARANCE THE READER LAST ACTUALLY HAD, and the honest input to the lockstep shift.
    ///
    /// Reading the delta off the content inset — raw OR adjusted, they are the same number — measures
    /// the wrong thing, and this is the real remainder of his 2026-08-27 report. `oldInsets.bottom`
    /// was written against the safe area of an EARLIER pass, while `safe.bottom` is read now, so when
    /// SwiftUI flaps the hosted safe area at the focus instant the difference contains the flap:
    /// `Δclearance − Δsafe` rather than `Δclearance`. The list did not move — the clearance is
    /// identical — and a scrolled reader was shifted by the flap anyway.
    ///
    /// The clearance is the number the reader actually experiences (the container's height: keyboard
    /// plus composer plus gap), it is immune to which safe area any particular pass happened to see,
    /// and after the plain subtraction it is exactly what the adjusted inset equals.
    ///
    /// ⚠️ IT IS ONLY ADVANCED WHEN THE SHIFT WAS ACTUALLY MADE, OR WAS GENUINELY NOT OWED. Every
    /// stand-down in `updateInsets` writes the insets and then returns — a send hold, a context menu,
    /// a view that has not finished appearing — and because that method is edge-triggered
    /// (`guard didChangeInsets`) the very next pass sees nothing to do and the shift is lost for good.
    /// Leaving this value behind on those paths turns the debt into something the next pass can still
    /// see and pay.
    private var lastAppliedClearance: CGFloat?
    private var lastStableOffset: CGFloat = 0 // last user/our-intent offset â†’ screenshot-capture recovery
    // Selection-mode animation coordination: the land that CARRIES the checkbox change passes (even
    // mid-motion), then further lands defer until the slide animation window closes â€” a reconfigure
    // mid-slide clobbered the checkbox animation.
    private enum SelectionAnimationState { case idle, willAnimate, animating }
    private var selectionAnimationState: SelectionAnimationState = .idle
    private var isSelecting = false
    /// The pair the rows are actually rendered from, mirroring their `isShowingSelectionUI` /
    /// `wasShowingSelectionUI`. Leaving selection moves through it TWICE — (false, true) slides the
    /// circle out, then (false, false) removes it — and both passes have to reach every visible cell.
    private var selectionUIState: (selecting: Bool, wasSelecting: Bool) = (false, false)

    /// ⛔ ARMED OFF THE WHOLE PAIR, NOT OFF A FLAG THIS CONTROLLER KEEPS FOR ITSELF.
    ///
    /// What this replaced was `guard s != isSelecting`, where `isSelecting` was a second copy of the
    /// truth living on the controller. If it ever disagreed with the screen — the controller
    /// outliving a state reset, two updates coalescing into one — the exit never armed the selection
    /// branch and fell back to an ordinary signature diff, which is one of the ways a checkbox got
    /// stranded. The pair is recomputed from the model on every pass, so there is nothing to drift.
    func setSelectionState(selecting: Bool, wasSelecting: Bool) {
        let next = (selecting: selecting, wasSelecting: wasSelecting)
        guard next != selectionUIState else { return }
        selectionUIState = next
        isSelecting = selecting
        selectionAnimationState = .willAnimate   // the next land carries the checkboxes â€” let it through
    }

    // THE SWIFTUI CONTEXT MENU IS INVISIBLE TO UIKIT'S CALLBACKS â€” the third and, read from the user's
    // screenshot, the ACTUAL cause of the stranded selection blur. `contextMenuVisible` is fed by the
    // collection view delegate (willDisplay/willEnd ContextMenu), which only fires for menus the
    // COLLECTION VIEW presents â€” the UIKit text cells. Media, album, voice and reply bubbles are
    // SwiftUI cells whose `.contextMenu` presents through its own interaction on the hosted view: those
    // callbacks never fire, `contextMenuVisible` stays false, and the Select action's every-cell reload
    // landed exactly mid-dismissal â€” destroying the cell the lifted preview was animating back into,
    // stranding the system's full-screen blur (the sharp album strip at the top of the screenshot IS
    // the orphaned preview). The two earlier fixes were real but only covered the UIKit-menu path.
    //
    // SwiftUI cannot tell us when its menu's dismissal ENDS, but the action closure tells us exactly
    // when it BEGINS â€” actions run as the menu starts to dismiss. So the action marks a grace window
    // sized to UIKit's dismissal animation, canLandLoad holds every land inside it, and a scheduled
    // settleFlush lands the deferred work the moment it closes.
    private var lastMenuActionTick = 0
    private var menuDismissGraceUntil = Date.distantPast
    private var menuDismissArmedAt = Date.distantPast
    func noteMenuActionTick(_ t: Int) {
        guard t != lastMenuActionTick else { return }
        let isFirstObservation = lastMenuActionTick == 0 && t != 0
        lastMenuActionTick = t
        guard !isFirstObservation || t == 1 else { return }   // adopting a mid-flight tick on (re)attach is not an action
        // 0.6s BACKSTOP: UIKit's dismissal spring runs ~0.4-0.5s and a LARGE lifted preview (an album
        // mosaic) rides the long end. This window is a GATE, not a schedule — and it normally ends
        // EARLY, the moment the menu's own window hides (menuWindowDidHide), which is the same instant
        // the reference app's animator completion fires. The timer only covers the case that notification never
        // comes. (User report on the timer-only version: "the checkmark is coming late" — checkboxes
        // sat on the full 0.65s even though the menu was gone at ~0.4.)
        menuDismissArmedAt = Date()
        menuDismissGraceUntil = Date().addingTimeInterval(0.6)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) { [weak self] in self?.settleFlush() }
    }

    // The moment a SwiftUI context menu's dismissal actually ENDS: its menu lives in its own UIWindow,
    // and that window becoming hidden is the completion callback SwiftUI never gives us. Ends the grace
    // and lands the deferred selection reload immediately. The 0.25s floor shields against an unrelated
    // window hiding right after the action; our own window never counts.
    @objc private func menuWindowDidHide(_ note: Notification) {
        guard Date() < menuDismissGraceUntil else { return }
        guard Date().timeIntervalSince(menuDismissArmedAt) > 0.25 else { return }
        guard (note.object as? UIWindow) !== view.window else { return }
        menuDismissGraceUntil = .distantPast
        settleFlush()
    }

    var rowSignatures: [String: String] = [:] // set before each apply â€” per-row content signature
    private var lastRowSigs: [String: String] = [:]  // signatures at the last apply â†’ diff to find changed rows

    // Swipe-to-reply: ONE pan gesture on the collection view drags the touched cell's bubble left and
    // reveals a reply arrow, instead of a SwiftUI drag gesture per bubble (which fought the scroll pan and
    // jittered). Callbacks are fed from SwiftUI.
    var canSwipeReply: (String) -> Bool = { _ in false }
    var onSwipeReply: (String) -> Void = { _ in }
    var swipeMenu: (String) -> MultiSwipe.Menu? = { _ in nil }
    var onSwipeAction: (String, MultiSwipe.Slot) -> Void = { _, _ in }
    var rowModels: [String: MessageRowModel] = [:]   // frozen routing snapshot (set before every apply)
    /// The plans behind those models. One per (row, width), so the height pass and the cell's own
    /// layout are literally the same value object — see RowPlanStore.
    /// This chat's store, kept between opens (`RowPlanStore.forChat`), so a reopen does not lay every
    /// row out again before the push can start. Swapped in when the chat id arrives, which is before
    /// the first apply.
    private(set) var planStore = RowPlanStore()
    var cid: String = "" {                            // the conversation, for the rows' own image loads
        didSet {
            guard cid != oldValue, !cid.isEmpty else { return }
            revealStart = CACurrentMediaTime()
            planStore = RowPlanStore.forChat(cid)
        }
    }
    private var revealStart: CFTimeInterval?
    var uikitMenu: (String) -> UIMenu? = { _ in nil }
    var onUikitDoubleTap: (String) -> Void = { _ in }
    var hostedDoubleTap: (String) -> Bool = { _ in false }
    /// The tapped link and the row it sits in (a story link's card in that row is the open's anchor).
    var onTapLink: (URL, String?) -> Void = { _, _ in }
    var onTapQuote: (String) -> Void = { _ in }
    var onTapStoryQuote: (_ rowId: String, _ replyId: String) -> Void = { _, _ in }
    var onTapMedia: (String) -> Void = { _ in }
    var onTapPill: (String) -> Void = { _ in }
    var onTapAlbumTile: (_ rowId: String, _ index: Int) -> Void = { _, _ in }
    var onTapFile: (String) -> Void = { _ in }
    var onToggleVoice: (String) -> Void = { _ in }
    var onTapStoryReplyCard: (String) -> Void = { _ in }
    var onTapLinkCard: (String) -> Void = { _ in }
    var onTapLinkProfile: (String) -> Void = { _ in }
    var onTapLocation: (String) -> Void = { _ in }
    var onTapPollResults: (String) -> Void = { _ in }   // 2026-10-19 the poll footer
    var onTapQuotes: (String) -> Void = { _ in }        // 2026-11-06 a channel post's quotes bar
    var onTapForwardSource: (String) -> Void = { _ in } // 2026-11-10 "Forwarded from <source>"
    var onTapContactCard: (String) -> Void = { _ in }
    var onTapContactMessage: (String) -> Void = { _ in }
    var onTapReactions: (String) -> Void = { _ in }
    /// A tap on one pill: (row id, emoji). True = handled (a channel reacts), so no sheet opens.
    var onTapReactionPill: (String, String) -> Bool = { _, _ in false }
    var onTapShare: (String) -> Void = { _ in }   // a channel post's share button (2026-10-29)
    var onTapRetry: (String) -> Void = { _ in }
    /// The failed-send question, anchored to the red badge (2026-09-27). nil = fall back to onTapRetry.
    var failedActions: (String) -> FailedMessageActions? = { _ in nil }
    var onCancelUpload: (String) -> Void = { _ in }
    var onToggleSelect: (String) -> Void = { _ in }
    var onTapSender: (String) -> Void = { _ in }
    var onTapCallRow: (String) -> Void = { _ in }
    var onTapPinNotice: (String) -> Void = { _ in }
    var onTapNoticeAction: (String, String) -> Void = { _, _ in }
    // CUSTOM LONG-PRESS MENU (experiment — CMContextMenu.swift). Fed from SwiftUI like every callback.
    var customMenuActions: (String) -> [CMAction] = { _ in [] }
    var customReactConfig: (String) -> (emojis: [String], selected: String?, extras: Bool, more: Bool)? = { _ in nil }
    var onCustomReact: (String, CMReactionSelection) -> Void = { _, _ in }
    var onMenuCloseKeyboard: () -> Bool = { false }
    var onMenuRestoreKeyboard: () -> Void = {}
    private var customPress: UILongPressGestureRecognizer!   // the driver: 0.2s, streams into the overlay
    // One active presentation at a time. sourceView is the REAL bubble (hidden while the menu is up);
    // squeezeToken cancels a squeeze whose press ended before the 0.2s ripened.
    private var activeMenu: (overlay: CMOverlay, sourceView: UIView, keyboardWasUp: Bool)?
    private weak var activeMenuCell: UICollectionViewCell?   // its touches are cut while the menu is up
    private var squeezeToken = 0
    /// The pressed row's name, mark, role chip and forwarded line, hidden with its bubble while
    /// the menu is up (see `setSqueeze`).
    private var menuRiders: [UIView] = []
    // Route each id was last CONFIGURED with (uikit vs SwiftUI cell). A content change that flips the
    // route needs reloadItems (re-dequeue the other cell class) â€” reconfigureItems reuses the same cell
    // instance, which can't switch renderers.
    private var configuredRoutes: [String: Bool] = [:]
    private var doubleTapGesture: UITapGestureRecognizer!
    /// A trackpad or mouse right click on a bubble opens the long-press menu. Touches never fire it.
    private var secondaryClick: UITapGestureRecognizer!
    private var bubbleTapStamp: UITapGestureRecognizer!
    /// When a call card last opened the lobby (`rowCellDidTapCallJoin`'s debounce).
    private var lastCallJoinAt: CFTimeInterval = 0
    private var lastNoticeActionAt: CFTimeInterval = 0

    @objc private func stampBubbleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let loc = g.location(in: collectionView)
        guard let ip = collectionView.indexPathForItem(at: loc) else { return }
        let id = dataSource.itemIdentifier(for: ip)
        if let cell = collectionView.cellForItem(at: ip) as? MessageRowCell {
            let p = collectionView.convert(loc, to: cell.previewBubble)
            if cell.previewBubble.bounds.contains(p) {
                MessageBubbleTouch.last = Date()
                if let id { lastBubbleTapUp = (id, CACurrentMediaTime()) }
            }
        } else if let id, let rect = CMBubbleRects.rect(id),
                  rect.contains(g.location(in: nil)) {
            MessageBubbleTouch.last = Date()   // a hosted SwiftUI row, by its published rect
            lastBubbleTapUp = (id, CACurrentMediaTime())
        }
    }
    /// The last single tap that lifted off a bubble, and when. A finger that comes down on the SAME
    /// row within the double-tap window is the second half of a double tap, not a long press: the
    /// menu's 0.2s press must not ripen on it (see `gestureRecognizerShouldBegin`).
    private var lastBubbleTapUp: (id: String, at: CFTimeInterval)?
    /// When the finger the long press is tracking went down (`shouldReceive`).
    private var pressDownAt: CFTimeInterval = 0
    /// How close the second touch-down must follow the first lift to count as a double tap. The
    /// system's own tap counter allows about this much; the reference app waits 0.3s.
    private static let doubleTapWindow: CFTimeInterval = 0.35
    private var holdPress: UILongPressGestureRecognizer!     // passive: marks the context-menu lift window
    private var interactionHoldUntil = Date.distantPast      // lands defer while a long-press is in flight
    private var contextMenuVisible = false                   // UIKit says a context menu is on screen
    private var contextMenuSourceId: String?                 // the row that menu lifted from
    private var uikitReg: UICollectionView.CellRegistration<MessageRowCell, String>!
    private var swipePan: UIPanGestureRecognizer!
    private weak var swipingCell: UICollectionViewCell?
    private var swipingId: String?
    private var swipeArrow: UIImageView?
    private var swipeTriggered = false         // crossed the reply threshold this drag (haptic + fire on release)
    // Multi-action swipe (gated, see `MultiSwipe`). All nil / zero on the plain reply path.
    private var swipeActionMenu: MultiSwipe.Menu?
    private var swipeCapsule: SwipeActionCapsule?
    private var swipeAnchorY: CGFloat = 0         // the pan's y when the threshold was crossed
    /// Their `swipeActionOffsetThreshold`, verbatim. Ours was 50.
    private static let swipeThreshold: CGFloat = 55

    // Floating date pill (the sticky day header), rendered in UIKit and updated directly from
    // scrollViewDidScroll â€” NOT via a SwiftUI binding. Shows the topmost visible row's day while scrolling,
    // fades ~1.2s after scrolling stops. This is what removes the per-scroll SwiftUI round-trip.
    var dayLabelFor: (String) -> String? = { _ in nil }
    private let datePill: UIVisualEffectView = {
        if #available(iOS 26.0, *) { return UIVisualEffectView(effect: UIGlassEffect()) }
        return UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
    }()
    private var datePillTop: NSLayoutConstraint!   // top constant grows by the pinned-bar height when pinned
    private var topOverlayHeight: CGFloat = 0
    private var composerBarH: CGFloat = 0
    /// THE REFERENCE APP'S `lastKnownDistanceFromBottom`, and the whole answer to "what happens to the
    /// reader when the geometry changes". Recorded whenever the reader (or one of our own scroll
    /// intents) puts the list somewhere; consulted whenever an inset, the keyboard, the composer or the
    /// safe area moves the bounds. Zero means "at the newest message", which is where a keyboard open
    /// must keep them: the composer rides up, and the last bubble stays just above it.
    ///
    /// ⛔ THE LIST SLID UNDER THE KEYBOARD IN BUILD 674 — owner, 2026-08-25, screenshot. Un-inverting
    /// moved the safe-area terms out of `updateInsets` (UIKit folds them correctly now), and with them
    /// went the only thing that made that method NOTICE a keyboard: its early-return compared our two
    /// contentInset values, which a keyboard does not change. The adjusted inset grew by 300pt, the
    /// offset stayed, and the content sat under the keys. Reading the live "am I at the newest?" at that
    /// moment is no good either, because the bound has already moved. A distance recorded BEFORE the
    /// change is the only honest answer, which is exactly why theirs keeps one.
    ///
    /// ⚠️ OPTIONAL, as theirs is. `nil` is "nothing has been recorded yet", which is a different fact
    /// from "recorded as zero" and must not be spelled the same way: a non-optional zero default made
    /// "never asked" indistinguishable from "at the newest message" for every reader of this value.
    /// It is nil only before the first land, and the first land positions the reader itself.
    private var lastKnownDistanceFromBottom: CGFloat?
    /// Theirs: safe-area changes are debounced (0.01s, last only) because an interactive dismiss
    /// updates the safe area "rapidly in quick succession". The layout path is never debounced.
    private var safeAreaInsetsWork: DispatchWorkItem?

    /// Record where the reader is, as a distance from the newest message. Cheap; called often.
    private func recordDistanceFromBottom() {
        guard didFirstLand else { return }
        lastKnownDistanceFromBottom = max(0, maxContentOffsetY - collectionView.contentOffset.y)
    }

    /// ⚠️ AT REST ONLY, NEVER PER FRAME. This walks the viewport for the top-most row and asks the
    /// layout for its attributes, and it used to hang off `recordDistanceFromBottom`, which runs on
    /// EVERY scroll tick — sixty to a hundred and twenty of those a second, in exactly the frames
    /// that need headroom, with the equality dedupe useless because the offset changes every frame.
    /// (It cost a `UserDefaults` write per tick as well, back when the position went to disk; the
    /// store is in memory for one app run now, and the rule is the same either way.) Theirs saves from a
    /// 0.1s timer gated on `!isUserScrolling, !isWaitingForDeceleration`, and writes asynchronously.
    /// Ours is called from the two settle points instead. `recordDistanceFromBottom` stays per-tick,
    /// because it is one subtraction.
    ///
    /// ⛔ THE READING POSITION, FOR REOPENING THE CHAT. Theirs saves the last visible interaction and
    /// how much of it was on screen, then restores to that exact place on the next open. Ours is the
    /// same pair — the top-most visible row and how far its top sits below the viewport's top edge —
    /// reported from here because `recordDistanceFromBottom` already runs at every moment the list
    /// has come to rest, which is exactly when the answer is worth writing down.
    ///
    /// ⚠️ AT THE NEWEST MESSAGE IT REPORTS NIL, and nil is not "unknown", it is "the bottom". A chat
    /// left at the newest should open at the newest, which is what no stored position already means;
    /// storing a sentinel for it would be a second way to say the same thing and the two could
    /// disagree. Theirs takes the same view — a reader within a screenful of the end short-circuits
    /// to the bottom of the load window rather than restoring a row.
    private func reportReadingPosition() {
        reportViewportRows()   // every settle point that reports a position reports the rows too
        // Not while the chat is still landing (the hold): a position measured mid-settle would be
        // saved over the one that was just restored, and the next reopen would land on the drift.
        guard didFirstLand, !isDisappearing, Date() >= landingHoldUntil else { return }
        if isAtNewest || rowsHiddenBelow(atMost: Self.meaningfulScrollRows) < Self.meaningfulScrollRows {
            onReadingPosition(nil); return
        }
        guard let ip = viewportIndexPaths().first,
              let id = dataSource.itemIdentifier(for: ip),
              let attr = collectionView.layoutAttributesForItem(at: ip) else { return }
        let viewportTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        onReadingPosition(ChatReadingPosition(rowId: id,
                                              offsetFromTop: attr.frame.minY - viewportTop,
                                              topInset: collectionView.adjustedContentInset.top))
    }

    /// The rows on screen, for the voice-note auto-download window. Unlike the reading position this
    /// is wanted during the landing hold too: a note is just as visible while the chat settles.
    private func reportViewportRows() {
        guard didFirstLand, !isDisappearing else { return }
        let ids = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        guard !ids.isEmpty else { return }
        onViewportRows(ids)
    }

    /// ⛔ A SMALL SCROLL IS NOT A READING POSITION — owner, 2026-10-04: "a ~50px scroll near the
    /// bottom is kept exactly when I come back; it must not be. 2-3 messages out of view, keep it;
    /// one message partly hidden, don't". Measured in messages, not points: the rows lying wholly
    /// below the visible area. Under this many, the chat reopens at the newest, as if left there;
    /// at or over it, the saved position is restored exactly as before.
    static let meaningfulScrollRows = 2

    /// How many rows sit entirely below the visible area, counted from the newest up and stopping
    /// at `cap` (only "fewer than the threshold or not" is asked, so it never walks the whole list).
    private func rowsHiddenBelow(atMost cap: Int) -> Int {
        let viewportBottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.adjustedContentInset.bottom
        var hidden = 0
        var section = collectionView.numberOfSections - 1
        while section >= 0, hidden < cap {
            var item = collectionView.numberOfItems(inSection: section) - 1
            while item >= 0, hidden < cap {
                guard let attr = collectionView.layoutAttributesForItem(at: IndexPath(item: item, section: section)),
                      attr.frame.minY >= viewportBottom else { return hidden }
                hidden += 1
                item -= 1
            }
            section -= 1
        }
        return hidden
    }
    private let dateLabel = UILabel()
    private var dateFadeWork: DispatchWorkItem?
    private var lastDateId: String?
    var onTopInset: ((CGFloat) -> Void)?      // ThreadView positions the date pill / pinned bar with this
    var onComposerGeometry: ((CGFloat, CGFloat) -> Void)?   // (lift, side) for SwiftUI's overlays
    /// ⛔ HOW FAR THE COMPOSER RISES ABOVE THE KEYBOARD (or above the safe-area line at rest): the
    /// container's height less the keyboard band. SwiftUI's floating overlays — the jump-to-latest
    /// arrow, the reaction jump, the other side's recording bubble — sit above the bar by this.
    ///
    /// They used to need no such number: the bar was SwiftUI's `safeAreaBar`, so it GREW the bottom
    /// safe area and a `.padding(.bottom, 10)` landed above it for free. The bar is UIKit's now and
    /// the SwiftUI slot is a zero-height spacer, so that padding started from the keyboard instead
    /// and the arrow came down on top of the mic button — his report, 2026-08-26, and the same shape
    /// of failure as the pause button in `positionVoiceControl`.
    ///
    /// The second number is the bar's SIDE inset, so the overlays sit on the bar's own edge. It used
    /// to be recomputed in ThreadView from the keyboard's notification — a second copy of
    /// `positionBottomBar`'s arithmetic, a pass behind it.
    private var lastReportedLift: CGFloat = -1
    private var lastReportedSide: CGFloat = -1
    private var lastReportedTop: CGFloat = -1

    /// An album tile X'd mid-upload: the bubble drops it now (owner, 2026-09-29), not when the send
    /// lands. `MessageRowModelBuilder.albumBody` leaves cancelled tiles out; this re-measures and
    /// redraws the rows on screen when the set changes, which no repository emission would do.
    private var cancelledTilesWatch: AnyCancellable?
    /// A playlist the reader just opened (owner 2026-11-21). When its height lands and the opened
    /// bubble's bottom is under the composer, the list glides it into view (`revealOpenedPlaylist`).
    /// Set straight from the post, before ThreadView's re-render brings the new height here.
    private var playlistOpenWatch: AnyCancellable?
    /// A bubble effect waiting for its row (`BubbleEffects`, owner 2026-11-29).
    private var bubbleFxWatch: AnyCancellable?
    private var revealRow: (id: String, at: CFTimeInterval)?
    /// A playlist the reader just opened OR folded, until its new height lands in `refreshVisible`,
    /// which then moves the list round it by measurement (`slideRoundToggledPlaylist`).
    private var playlistToggle: (id: String, at: CFTimeInterval)?

    override func viewDidLoad() {
        super.viewDidLoad()
        bubbleFxWatch = NotificationCenter.default.publisher(for: .bubbleEffectQueued)
            .sink { [weak self] note in
                guard let self, (note.object as? String) == self.cid else { return }
                self.runWaitingBubbleEffects()
            }
        playlistOpenWatch = NotificationCenter.default.publisher(for: .musicPlaylistToggled)
            .sink { [weak self] note in
                guard let self, let id = note.object as? String else { return }
                self.playlistToggle = (id: id, at: CACurrentMediaTime())
                if MusicPlaylistUI.isExpanded(id) {
                    self.revealRow = (id: id, at: CACurrentMediaTime())
                } else {
                    self.revealRow = nil
                }
            }
        cancelledTilesWatch = MediaSend.shared.$cancelledItems
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                let ids = self.collectionView.indexPathsForVisibleItems
                    .compactMap { self.dataSource.itemIdentifier(for: $0) }
                ids.forEach { self.invalidateRenderedHeight($0) }
                self.refreshVisible(ids)
            }
        layout = MessageLayout()
        // ⛔ THE HEIGHT IS RESOLVED THROUGH THE DATA SOURCE, NEVER THROUGH `currentIds` — owner,
        // 2026-08-25, reporting rows that jump and draw on top of each other while scrolling.
        //
        // ⚠️ TWO SOURCES OF TRUTH, AND THEY DISAGREE FOR A WINDOW. `prepare()` walks
        // `0..<collectionView.numberOfItems`, i.e. the COLLECTION VIEW's idea of the list. This closure
        // used to index `currentIds`, which `apply()` assigns BEFORE handing the snapshot over — so
        // between those two statements the collection view still holds the OLD order while this array
        // holds the NEW one, and index i means two different rows to the two of them.
        //
        // While the list was inverted that was harmless: history was APPENDED, so indices 0..<oldCount
        // still meant the same rows and the frames came out identical. Top-down, history is PREPENDED —
        // index 0 becomes a different message — so every frame in the rebuild got some other row's
        // height. Rows land in the wrong places and a tall row inside a short frame spills over its
        // neighbour: exactly the jumping and overlapping he photographed.
        //
        // Asking the data source removes the second source entirely. `itemIdentifier(for:)` and
        // `numberOfItems` are the same object's view of the world, so they cannot disagree: mid-window
        // the rebuild produces correct OLD frames, and the moment the snapshot lands the count/generation
        // guard rebuilds correct NEW ones.
        layout.heightForItem = { [weak self] index in
            guard let self,
                  let id = self.dataSource.itemIdentifier(for: IndexPath(item: index, section: 0))
            else { return 44 }
            return self.heights[id] ?? 44
        }
        // Chat #26: content changes re-read the arrow and isAtBottom (a 0.1s timer, never inline).
        // Not before the reveal: the open positions the list itself and must not be second-guessed.
        layout.onFramesRebuilt = { [weak self] in
            guard let self, self.didReveal else { return }
            self.scheduleScrollWorkTimer()
        }
        collectionView = HardenedCollectionView(frame: view.bounds, collectionViewLayout: layout)
        (collectionView as? HardenedCollectionView)?.onDidLayout = { [weak self] in self?.flushRunAvatarPin() }
        collectionView.isPrefetchingEnabled = false   // off until first appearance (faster, jank-free open)
        collectionView.backgroundColor = .clear
        collectionView.alpha = 0   // invisible until the first render is final â€” never shows a mid-measure frame
        collectionView.delegate = self
        collectionView.keyboardDismissMode = .interactive
        // ⛔ NO SYSTEM SCROLL-TO-TOP — owner 2026-10-12, with a recording: a tap on the empty strip
        // between the header and the pinned bar (or the top of the messages) flew the chat to its
        // very first message. That is UIKit's scroll-to-top, which this list never switched off and
        // which the bar sends to its content scroll view. The reference app turns it off on its
        // list (`scrollsToTop = false`) and its header swallows that strip; a tap there does nothing.
        collectionView.scrollsToTop = false
        // `.always`: UIKit folds the safe area in on the correct sides now that nothing is mirrored.
        // The nav bar lands in adjustedContentInset.top and the home indicator in .bottom. NOT the
        // keyboard: the SwiftUI side ignores the keyboard region for this list (see `nativeList` in
        // ThreadView for the clamp-jump that came with it), so the keyboard reaches this view only
        // through `view.keyboardLayoutGuide`, inside the keyboard's own animation block.
        // updateInsets() adds the rest: the keyboard band, the pinned bar and the composer.
        collectionView.contentInsetAdjustmentBehavior = .always
        // THE SYSTEM'S SCROLL EDGE EFFECTS ARE ON, UNTOUCHED (owner, 2026-08-25). This is the iOS 26
        // Liquid Glass blur under the header he asked for, and it is the whole reason the list is
        // top-down again (see the file comment). They were hidden here from 2026-07-29, after three
        // device attempts on the inverted list washed the entire chat; the verdict that stood here
        // recommended exactly this un-inversion. Nothing is configured: `.automatic` on both edges is
        // what the reference app's list has, because it sets nothing either.
        // ⛔ EXCEPT THE BOTTOM ONE, ON HIS ORDER — 2026-08-25, build 682, screenshot of a wall of
        // frost over the chat: "remove chat bottom blur, don't touch top header". The bottom edge
        // effect covers the whole clearance band above the composer, and our clearance is large.
        // The TOP one stays: it is the header blur he asked for.
        collectionView.bottomEdgeEffect.isHidden = true
        // ⛔ AND THE TOP ONE TOO, NOW — owner, 2026-10-03: the header blur is ours
        // (`ChatHeaderBlurView`, added just below), because the system's arrives only after the
        // push. Both at once would be a blur on a blur.
        collectionView.topEdgeEffect.isHidden = true
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(collectionView)
        NSLayoutConstraint.activate([
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        // The header's blur, part of this page from its first frame (see `ChatHeaderBlurView`).
        // Over the list, under the composer; sized in `viewDidLayoutSubviews` from the bar.
        view.addSubview(headerBlur)

        bottomBarContainer.translatesAutoresizingMaskIntoConstraints = false
        bottomBarContainer.backgroundColor = .clear
        // The container paints nothing and must not swallow touches meant for the list; its
        // SUBVIEW (the composer) takes its own.
        view.addSubview(bottomBarContainer)
        // ⛔ THEIR SHAPE, AND THE HEIGHT IS THE WHOLE POINT. The container's BOTTOM is the view's
        // bottom — not the keyboard's top — so it spans from the bar's top all the way down and its
        // height ALREADY CONTAINS THE KEYBOARD. That is what lets the content inset be one
        // expression rather than a sum of parts that arrive a beat apart:
        //
        //     newInsets.bottom = bottomBarContainer.frame.height - collectionView.safeAreaInsets.bottom
        //
        // Ours used to assemble `keyboardBand + composerBarH + 12`, and this file's own notes record
        // what that cost: "the clearance is assembled from parts arriving a beat apart… a reader
        // pinned before a late part is left that part short".
        // ⛔ LOW PRIORITY, AND THAT IS THE WHOLE POINT. Once the bar exists, the container's height
        // is fully determined by three REQUIRED constraints: its bottom is the view's, its top is
        // the bar's top less `barTopPad`, and the bar has its own height and bottom. This constant
        // is a fourth answer to the same question, and Auto Layout may satisfy it by breaking one
        // of the others — including the top pin, which leaves the bar's upper part (the reply
        // banner, and its X) OUTSIDE the container's bounds. A view does not hit-test outside its
        // own bounds, and the container does not clip, so the banner drew normally and its close
        // button was dead. His report, 2026-08-26: "Reply X button is not working."
        //
        // At `defaultLow` the constant can never break anything: it only answers when there is no
        // bar at all (the announcements list), where nothing else gives the container a height.
        let containerHeight = bottomBarContainer.heightAnchor.constraint(equalToConstant: 0)
        containerHeight.priority = .defaultLow
        bottomBarHeight = containerHeight
        NSLayoutConstraint.activate([
            bottomBarContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomBarContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBarContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            containerHeight,
        ])

        // Touched once here first: theirs notes that on iOS 26 a guide first read late reports the
        // home-indicator height (34) instead of the keyboard's, and that reading it early fixes it.
        _ = view.keyboardLayoutGuide

        // ⛔ OUR OWN KEYBOARD GUIDE — see `keyboardGuide` for why the system one alone is not
        // enough: it tracks the keys on iOS 26 inside this hosted controller and does not on iOS 27.
        view.addLayoutGuide(keyboardGuide)
        let kbHeight = keyboardGuide.heightAnchor.constraint(equalToConstant: 0)
        keyboardGuideHeight = kbHeight
        NSLayoutConstraint.activate([
            keyboardGuide.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboardGuide.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboardGuide.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            kbHeight,
        ])
        // The system guide's live position, OBSERVED rather than trusted: a zero-height view pinned
        // to it, whose resolved frame a layout pass can read. Where it moves, it feeds our guide.
        keyboardTracker.isUserInteractionEnabled = false
        keyboardTracker.isHidden = true
        keyboardTracker.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(keyboardTracker)
        NSLayoutConstraint.activate([
            keyboardTracker.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            keyboardTracker.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            keyboardTracker.heightAnchor.constraint(equalToConstant: 0),
            keyboardTracker.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
        ])

        // ⛔ THE KEYBOARD IS `view.keyboardLayoutGuide`, AND THAT IS THE WHOLE OF IT. Theirs, on iOS 16
        // and up: the bottom bar's bottom anchor is constrained to the guide's top and there is no
        // other keyboard code in the conversation view at all — no observers, no stored height, no
        // animation bookkeeping. UIKit moves the guide inside the keyboard's own animation, the
        // constraint dirties this view's layout, `viewDidLayoutSubviews` therefore runs INSIDE that
        // animation, and `updateInsets` recomputes the list's clearance from the container's height
        // there. The interactive dismiss follows the finger for free, for the same reason.
        //
        // The composer takes that constraint in `applyComposer`. Nothing to build here.

        // Single swipe-to-reply pan. Its delegate gates it to horizontal-left drags so vertical scrolling
        // is never hijacked, and it coexists with the scroll pan.
        swipePan = UIPanGestureRecognizer(target: self, action: #selector(handleSwipePan(_:)))
        swipePan.delegate = self
        // A two-finger trackpad swipe arrives as a scroll, not a touch; letting the continuous kind
        // in makes swipe-to-reply work there too. Touches are unaffected.
        swipePan.allowedScrollTypesMask = .continuous
        collectionView.addGestureRecognizer(swipePan)

        // Double-tap quick-react for UIKit-routed rows (the SwiftUI rows carry their own gesture).
        // ⛔ A TAP ON A BUBBLE KEEPS THE KEYBOARD — owner, 2026-09-29: "tapping my outgoing or an
        // incoming message closes the keyboard; close it only on the empty area or when I scroll
        // down". ThreadView's tap-to-close hears every tap; this listener stamps the ones that land
        // on a bubble (`MessageBubbleTouch`), and the close stands down for them, the same shape
        // as the composer and voice-control stamps. It cancels nothing and blocks nothing.
        bubbleTapStamp = UITapGestureRecognizer(target: self, action: #selector(stampBubbleTap(_:)))
        bubbleTapStamp.cancelsTouchesInView = false
        bubbleTapStamp.delaysTouchesEnded = false
        bubbleTapStamp.delegate = self
        collectionView.addGestureRecognizer(bubbleTapStamp)

        doubleTapGesture = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTapGesture.numberOfTapsRequired = 2
        doubleTapGesture.delegate = self
        collectionView.addGestureRecognizer(doubleTapGesture)

        // PASSIVE long-press observer (never consumes touches): marks the context-menu lift window so
        // canLandLoad blocks content lands during it â€” a reconfigure landing mid-lift replaced the menu's
        // source view (flickering / vanishing long-press menu).
        holdPress = UILongPressGestureRecognizer(target: self, action: #selector(handleHoldWindow(_:)))
        holdPress.minimumPressDuration = 0.25
        holdPress.cancelsTouchesInView = false
        holdPress.delegate = self
        collectionView.addGestureRecognizer(holdPress)

        // THE CUSTOM MENU DRIVER (experiment — CMContextMenu.swift). the reference app's press: 0.2s to begin,
        // squeeze while it ripens, then the SAME press keeps streaming into the overlay so a finger
        // can slide onto a row or an emoji and lift to select. cancelsTouchesInView stays true (the
        // default): once the menu ripens, the touch belongs to it, not to the row underneath.
        customPress = UILongPressGestureRecognizer(target: self, action: #selector(handleCustomPress(_:)))
        customPress.minimumPressDuration = 0.2
        customPress.delegate = self
        collectionView.addGestureRecognizer(customPress)

        // Right click (trackpad or mouse): the same menu, opened at once with no squeeze, since there
        // is no finger to hold. `buttonMaskRequired = .secondary` means a touch can never trigger it.
        secondaryClick = UITapGestureRecognizer(target: self, action: #selector(handleSecondaryClick(_:)))
        secondaryClick.buttonMaskRequired = .secondary
        collectionView.addGestureRecognizer(secondaryClick)

        // Off-screen sizer, in the hierarchy (0-alpha) so it inherits traits for accurate measurement.
        // CRITICAL: it must NOT reserve safe area. It's a child of this controller, and the list runs
        // under the nav bar, so this controller's view has a top safe-area inset â€” a plain
        // UIHostingController would ADD that inset to every measured row height, inflating the gap under
        // every bubble. safeAreaRegions = [] measures the row content ONLY.
        addChild(sizer)
        if #available(iOS 16.4, *) { sizer.safeAreaRegions = [] }
        sizer.view.alpha = 0
        sizer.view.isUserInteractionEnabled = false
        sizer.view.frame = .zero
        view.addSubview(sizer.view)
        sizer.didMove(toParent: self)

        topSpinner.hidesWhenStopped = true
        topSpinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(topSpinner)
        NSLayoutConstraint.activate([
            topSpinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            topSpinner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 10),
        ])

        // Floating date pill (top-center, below the nav bar). A UIKit capsule updated in scrollViewDidScroll.
        datePill.translatesAutoresizingMaskIntoConstraints = false
        datePill.layer.cornerRadius = 15
        datePill.layer.cornerCurve = .continuous
        datePill.clipsToBounds = true
        datePill.alpha = 0
        datePill.isUserInteractionEnabled = false
        dateLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        dateLabel.textColor = .label
        dateLabel.translatesAutoresizingMaskIntoConstraints = false
        datePill.contentView.addSubview(dateLabel)
        view.addSubview(datePill)
        datePillTop = datePill.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6)
        NSLayoutConstraint.activate([
            datePill.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            datePillTop,
            datePill.heightAnchor.constraint(equalToConstant: 30),
            dateLabel.centerYAnchor.constraint(equalTo: datePill.contentView.centerYAnchor),
            dateLabel.leadingAnchor.constraint(equalTo: datePill.contentView.leadingAnchor, constant: 14),
            dateLabel.trailingAnchor.constraint(equalTo: datePill.contentView.trailingAnchor, constant: -14),
        ])

        // Context-menu dismissal end detector — see menuWindowDidHide. Registered permanently; the
        // handler is inert outside an armed menu-dismissal grace window.
        NotificationCenter.default.addObserver(self, selector: #selector(menuWindowDidHide(_:)),
                                               name: UIWindow.didBecomeHiddenNotification, object: nil)
        // ⛔ KEYBOARD OBSERVERS ARE BACK, AND HIS OS SPLIT IS WHY. Theirs has none on iOS 16+
        // because the system guide is reliable for them; ours is reliable on iOS 26 and dead on
        // iOS 27 inside this SwiftUI-hosted controller, so the notification is the one feeder that
        // works on both. It writes the same guide the system feeder writes — see `keyboardGuide`.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)),
                                               name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardWillHideNote(_:)),
                                               name: UIResponder.keyboardWillHideNotification, object: nil)
        // 2026-09-27, the composer left high after a screenshot — see `keyboardDidHideNote`.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidHideNote(_:)),
                                               name: UIResponder.keyboardDidHideNotification, object: nil)
        // 2026-10-21, the composer left HIGH with a gap over the keys — see `keyboardDidShowNote`.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidShowNote(_:)),
                                               name: UIResponder.keyboardDidShowNotification, object: nil)
        // 2026-11-11, sticker panel -> keys left the bar behind the keys — see `keyboardDidChangeFrameNote`.
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardDidChangeFrameNote(_:)),
                                               name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        // Returning with the keys up — see `appWillEnterForeground`. Both, deliberately: the first is
        // before the snapshot is replaced, the second catches a restore that lands after it.
        NotificationCenter.default.addObserver(self, selector: #selector(appWillEnterForeground),
                                               name: UIApplication.willEnterForegroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appDidBecomeActive),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        // THE DOWN ARROW'S DIRECT LINE (owner 2026-08-13, third report, still dead on build 570 with
        // all three earlier fixes in it).
        //
        // Everything tried so far assumed the request was arriving and something downstream was
        // undoing it. Two fixes to the scroll itself and an arrival check that FORCES the offset half
        // a second later did not change what he sees, and the only honest reading left is that the
        // request never gets here at all. It had five layers to survive: a SwiftUI @State, a
        // Binding into the representable, an updateUIView pass, an apply() with its own early
        // returns and id comparison, and finally the intent gate — and the binding that carries it
        // is ONE-SHOT, cleared a runloop later, so anything that drops it drops it for good.
        //
        // So the button gets a wire straight to this controller. No state, no binding, no apply, no
        // id comparison: post, receive, scroll. The old path stays for the reply/search jumps, which
        // legitimately ride the load.
        NotificationCenter.default.addObserver(self, selector: #selector(jumpToNewestRequested),
                                               name: .chatListJumpToNewest, object: nil)
        // Customize screenshot (owner 2026-11-13). Only this controller knows which rows were on
        // screen at the moment of the screenshot, so it answers the system notification itself.
        NotificationCenter.default.addObserver(self, selector: #selector(screenshotTaken),
                                               name: UIApplication.userDidTakeScreenshotNotification, object: nil)

        // The chat's text follows the phone's text size (see BubbleMetrics). Read before the first
        // plan is made; a change re-measures every row exactly as a width change does.
        BubbleMetrics.contentSizeCategory = traitCollection.preferredContentSizeCategory
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (vc: MessageListController, _) in
            vc.textSizeDidChange()
        }

        buildDataSource()
    }

    /// Larger Text changed. Every plan and height was measured with the old fonts, so they all go,
    /// through the same reset a width change runs. Each live list runs its own: the font setting is
    /// shared, but the measured heights are per list.
    private func textSizeDidChange() {
        BubbleMetrics.contentSizeCategory = traitCollection.preferredContentSizeCategory
        let w = collectionView.bounds.width
        guard w > 0, measuredWidth > 0 else { return }   // nothing measured yet: the first land will
        // ⛔ THE READER'S PLACE, THE WAY A ROTATION KEEPS IT — owner audit 2026-10-06 chat #29: every
        // row changes height here, and without an anchor the offset was simply kept, so the reader
        // landed on whatever row now sat there. Same capture and the same put-back as
        // `viewWillTransition`: bottom-biased anchors before the re-measure, the newest message for a
        // reader who was at it.
        let wasAtNewest = didFirstLand && isAtNewest
        let anchors = (!didFirstLand || wasAtNewest) ? [] : continuityAnchors(relativeToTop: false)
        // The saved rendered heights were proven at the old text size, so they are not re-read.
        remeasureAll(width: w, reseedRenderedHeights: false)
        guard didFirstLand else { return }
        collectionView.layoutIfNeeded()
        if wasAtNewest { perform(.newest(animated: false)) }
        else { verifyAnchor(anchors) }
    }

    /// One live list at a time answers this. A pushed-then-popped thread leaves its controller alive
    /// until ARC catches up, and a controller with no window has no reader to move.
    /// The rows a person could actually see when the screenshot was taken, top to bottom. Not
    /// `indexPathsForVisibleItems` alone: the list keeps extra pre-rendered cells alive above and
    /// below the viewport, and those were never in the picture. Skipped for a chat whose content is
    /// protected (the screenshot came out blank there anyway) and for a list that is not on screen.
    @objc private func screenshotTaken() {
        guard let report = onScreenshotRows, collectionView.window != nil,
              didFirstLand, !isDisappearing, !captureOn else { return }
        let viewport = collectionView.bounds
        let ids = collectionView.indexPathsForVisibleItems
            .compactMap { ip -> (String, CGFloat)? in
                guard let frame = collectionView.layoutAttributesForItem(at: ip)?.frame,
                      frame.intersects(viewport),
                      let id = dataSource.itemIdentifier(for: ip) else { return nil }
                return (id, frame.minY)
            }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
        guard !ids.isEmpty else { return }
        report(ids)
    }

    @objc private func jumpToNewestRequested() {
        guard collectionView.window != nil else { return }
        // Only the down-arrow posts this (see the observer above), so it is user-initiated by
        // definition and does not wait for a finger to lift.
        // owner audit 2026-10-06 chat #10: the arrow is the newest word. A jump to a message still
        // parked here (waiting for a land) would otherwise run after it and pull the reader back up.
        pendingScrollTarget = nil
        perform(.newest(animated: true, userInitiated: true))
    }

    func setLoadingOlder(_ loading: Bool) {
        if loading { topSpinner.startAnimating() } else { topSpinner.stopAnimating() }
    }

    /// ⛔ DECODE EVERY PICTURE'S PLACEHOLDER BEFORE ITS ROW IS ASKED FOR, OFF THE MAIN THREAD.
    ///
    /// A media cell builds its placeholder inline: `InlineThumbCache.image(...)` if the message
    /// carried a tiny thumbnail, else `BlurHash.decode(...)`. Both are cached, and both fill their
    /// cache ON DEMAND — inside the cell, on the main thread, in the frame the row lands. The cache
    /// therefore only ever made the SECOND appearance free.
    ///
    /// His log, 2026-08-30: media rows averaged 2.0ms and peaked at 8.3ms against an 8.3ms frame,
    /// while text averaged 0.5ms. The peaks are first appearances and the averages are cache hits,
    /// which is the same statement twice.
    ///
    /// ⚠️ ONE PASS PER MODEL SET, NOT PER SCROLL TICK. `warmedPlaceholders` remembers what has been
    /// asked for, so re-applying the same conversation costs a Set lookup rather than another walk.
    /// The work itself is idempotent — every warm is a cache probe first — but the walk is not free
    /// and this runs from `updateUIViewController`, which SwiftUI calls often.
    ///
    /// ⚠️ UTILITY, NOT USER-INITIATED. This must never compete with the scroll it exists to protect:
    /// being late costs one slow row, being greedy costs the frames themselves.
    func warmMediaPlaceholders(_ models: [String: MessageRowModel]) {
        var jobs: [(String, String?, String?)] = []   // (cacheId, base64, blurhash)
        for (id, m) in models where !warmedPlaceholders.contains(id) {
            guard case .bubble(let b) = m.content else { continue }
            switch b.body {
            case .media(let mb):
                jobs.append((mb.thumbCacheId, mb.inlineThumbBase64, mb.blurhash))
            case .album(let ab):
                jobs.append((ab.thumbCacheId, ab.inlineThumbBase64, ab.blurhash))
            default: continue
            }
            warmedPlaceholders.insert(id)
        }
        guard !jobs.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            for (cacheId, base64, hash) in jobs {
                if let base64, !base64.isEmpty {
                    InlineThumbCache.warm(id: cacheId, base64: base64)
                } else if let hash, !hash.isEmpty {
                    // Populates BlurHash's own decode cache; the result is discarded here on purpose.
                    _ = BlurHash.decode(hash)
                }
            }
        }
    }
    /// Row ids whose placeholder has already been queued. Bounded by the conversation's loaded
    /// window, which is what `rowModels` holds.
    private var warmedPlaceholders = Set<String>()

    private func buildDataSource() {
        reg = UICollectionView.CellRegistration<UICollectionViewCell, String> { [weak self] cell, _, id in
            let content = self?.coordinator.parent.row(id) ?? AnyView(EmptyView())
            // PIN the row to the FINAL cell width on its very first layout pass. A freshly configured
            // UIHostingConfiguration lays its SwiftUI out before the cell has its final frame, so Text
            // computed line breaks at a transient narrower width and never re-wrapped â€” the "newest
            // message wraps narrow with empty space until the next send re-renders it" bug. Proposing the
            // known width up-front means the first wrap IS the final wrap.
            let hostW = self?.hostWidth ?? 0
            cell.contentConfiguration = UIHostingConfiguration {
                content
                    .frame(width: hostW > 0 ? hostW : nil)
                    .environment(\.rowWidth, hostW)   // same number the sizer measured with
                    .background(GeometryReader { g in
                        Color.clear.preference(key: RowHeightKey.self, value: g.size.height)
                    })
                    .onPreferenceChange(RowHeightKey.self) { h in
                        self?.reportHeight(h, for: id)
                    }
            }
            .margins(.all, 0)
            cell.backgroundConfiguration = UIBackgroundConfiguration.clear()
        }
        // Native UIKit row registration (the migration path).
        uikitReg = UICollectionView.CellRegistration<MessageRowCell, String> { [weak self] cell, _, id in
            // A forced route (see the router's crash guard) can land here with no model. Blank the
            // cell rather than leave a recycled one showing another message until the repair.
            guard let self, let m = self.rowModels[id], self.collectionView.bounds.width > 0 else {
                cell.blank()
                return
            }
            // (The per-row timing that stood here was the 2026-08-30 scroll measurement. It went out
            // with the scroll log on 2026-09-25, the question it asked being answered.)
            let plan = self.planStore.plan(for: m, width: self.collectionView.bounds.width)
            cell.delegate = self
            cell.reactionGrowsFromBottom = self.reactionGrowsFromBottom
            let cfgStart = Self.scrollDiag ? CACurrentMediaTime() : 0
            cell.configure(m, plan: plan, cid: self.cid)
            if Self.scrollDiag { self.noteScrollConfigure(m, since: cfgStart) }
            // Safety net: UIKit rows never report a rendered height (they cannot drift on their own —
            // the plan IS the height), but an OFFSCREEN content change can leave a stale cached
            // number. Verify at dequeue and adopt if the cache drifted.
            //
            // This used to be a jump. It called a reconcile that invalidated the layout and then SKIPPED
            // the offset correction whenever the list was moving, so frames shifted under a fast scroll
            // with nothing holding the reader. It is safe now for a structural reason: adoptHeight routes
            // through the layout, and a row further from the origin than the reader cannot move them at
            // all, which is every row you are scrolling towards in a conversation.
            // owner audit 2026-10-06 chat #57: a plan height has no rendering noise (it IS the
            // frame the cell lays out in), so any real drift is adopted, not only drift over 2pt.
            if let cached = self.heights[id], abs(cached - plan.height) > 0.5 {
                self.queueDequeueHeight(plan.height, for: id)   // one batch per turn (audit L5)
            }
        }
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: collectionView) { [weak self] cv, ip, id in
            guard let self else { return UICollectionViewCell() }
            // ROUTER: native UIKit cell when the message is supported (plain 1:1 delivered text), else the
            // SwiftUI hosting cell. Routing reads the FROZEN snapshot dict, never live view state.
            let desired = self.rowModels[id] != nil
            // CRASH GUARD (.ips build 542, SIGABRT mid fast chat). A queued reconfigure can execute
            // LATER than the code that queued it — UIKit holds a prefetched cell's reconfigure until
            // the cell scrolls in. If the route flipped in that gap (a send confirming, a re-sort
            // moving the date pill or the cluster caps), dequeueing the new class here hands the
            // reconfigure a different cell type than the one it is refreshing, and UIKit aborts the
            // app. So: serve the class this id's cell was LAST configured with — always legal — and
            // swap renderers with a real reload one runloop later.
            let route = self.configuredRoutes[id] ?? desired
            if route != desired { self.scheduleRouteRepair(id) }
            self.configuredRoutes[id] = route
            if route {
                return cv.dequeueConfiguredReusableCell(using: self.uikitReg, for: ip, item: id)
            }
            return cv.dequeueConfiguredReusableCell(using: self.reg, for: ip, item: id)
        }
        // Install section 0 IMMEDIATELY (empty) so the very first layout pass never sees a section-less
        // data source â€” an empty new chat previously reached prepare() with zero sections and crashed.
        var initial = NSDiffableDataSourceSnapshot<Int, String>()
        initial.appendSections([0])
        dataSource.apply(initial, animatingDifferences: false)
    }

    // MARK: - Measurement (pre-measured cell size)

    // Exact height of a row for the given width, measured off-screen.
    private func measure(_ id: String, width: CGFloat) -> CGFloat {
        // Native UIKit row: this is not a measurement in the old sense at all. It asks for the row's
        // PLAN — the same value object the cell provider will lay the row out from, cached per
        // (row, width) — and returns its height. Measurement and render cannot disagree because
        // there is only one of them.
        if let m = rowModels[id], width > 0 {
            return planStore.plan(for: m, width: width).height
        }
        // A ROW THE SIZER HAS BEEN PROVEN WRONG ABOUT KEEPS WHAT IT RENDERED. Asking again would return
        // the same wrong number; the render is the only measurement of such a row that was ever true.
        if let rendered = renderedHeights[id] { return rendered }
        // Measure EXACTLY as the cell renders: the cell wraps its content in `.frame(width: hostWidth)`,
        // so the sizer must apply the SAME explicit width frame â€” not just a sizeThatFits width proposal.
        // The two constraint mechanisms wrap Text differently in edge cases, and any disagreement made the
        // layout frame not match the rendered cell â†’ overlap, and a permanent rendered-vs-measured
        // mismatch that reconciled forever.
        // `.isMeasuringRow` mutes the row's visibility side effects for this pass; see the key's note.
        // It changes nothing about layout, so the measurement stays identical to the render.
        sizer.rootView = AnyView(coordinator.parent.row(id).frame(width: width)
            .environment(\.isMeasuringRow, true)
            .environment(\.rowWidth, width))
        let size = sizer.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        return ceil(size.height)
    }

    // Ensure every id in `ids` has a cached height (measured at the current width). No-op once cached.
    //
    // ⛔ THE FIRST OPEN MEASURES ONE SCREEN, NOT THE WHOLE WINDOW — owner, 2026-09-28: "I want the chat
    // to open immediately when I tap it, like the reference app… do not measure 60–200 messages before
    // the chat can open". This runs inside the SwiftUI update that starts the push, so every row it
    // lays out is time the slide waits for. The reference app's first load is one screen of rows
    // (`initialLoadCount`, screen height / 35pt, about 24). `landingOnly` does the same: it measures the
    // landing row and outwards from it until a screen and a half is covered on each side, and gives
    // every other row an ESTIMATE, recorded in `estimatedIds`. Those rows are off screen by
    // construction; `settleEstimatedHeights` measures them after the slide, holding the reader still
    // with the same continuity anchor every off-screen re-measure uses, and a row scrolled into view
    // before then corrects itself at dequeue (`adoptHeight`, the cell registration's safety net).
    private func measureMissing(_ ids: [String], width: CGFloat, landingOnly: Bool = false) {
        guard width > 0 else { return }
        seedRenderedHeights(width: width)
        guard landingOnly, !ids.isEmpty else {
            for id in ids where heights[id] == nil { heights[id] = measure(id, width: width) }
            measuredWidth = width
            return
        }
        let center = initialScrollId.flatMap { ids.firstIndex(of: $0) } ?? ids.count - 1
        let screen = collectionView.bounds.height > 0 ? collectionView.bounds.height : AppWindow.bounds.height
        let budget = screen * 1.5
        func exact(_ i: Int) -> CGFloat {
            let id = ids[i]
            if let h = heights[id], !estimatedIds.contains(id) { return h }
            let h = measure(id, width: width)
            heights[id] = h
            estimatedIds.remove(id)
            return h
        }
        _ = exact(center)
        var below: CGFloat = 0
        var i = center + 1
        while i < ids.count, below < budget { below += exact(i); i += 1 }
        var above: CGFloat = 0
        var j = center - 1
        while j >= 0, above < budget { above += exact(j); j -= 1 }
        for id in ids where heights[id] == nil {
            // What this row rendered at last time is the best guess there is; a plain bubble otherwise.
            heights[id] = renderedHeights[id] ?? Self.estimatedRowHeight
            estimatedIds.insert(id)
        }
        measuredWidth = width
    }

    /// Rows whose height is a guess, waiting for `settleEstimatedHeights`. Never on screen at the land.
    private var estimatedIds = Set<String>()
    private static let estimatedRowHeight: CGFloat = 60
    private var settlingEstimates = false

    /// ⛔ THE REST OF THE WINDOW, AFTER THE SLIDE. The rows `measureMissing(landingOnly:)` guessed,
    /// measured a dozen at a time, newest first (the ones a reader reaches first scrolling up), one
    /// batch per runloop turn so no single frame carries them. Never under a finger, never inside an
    /// inset pass or a blocked land: those retry shortly. The reader is held still by the
    /// bottom-biased continuity anchor, exactly as `remeasureOffscreenChanged` does it, so a guessed
    /// row above them taking its real height moves nothing they can see.
    private func settleEstimatedHeights() {
        let width = collectionView.bounds.width
        estimatedIds.formIntersection(currentIds)
        guard !estimatedIds.isEmpty, width > 0 else { settlingEstimates = false; return }
        settlingEstimates = true
        let moving = collectionView.isTracking || collectionView.isDragging || collectionView.isDecelerating
        if moving || isUpdatingInsets || !canLandLoad {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.settleEstimatedHeights() }
            return
        }
        let batch = currentIds.reversed().filter { estimatedIds.contains($0) }.prefix(12)
        collectionView.layoutIfNeeded()
        let anchors = continuityAnchors(relativeToTop: false)
        let before = frameMinY(for: currentIds)
        var moved = false
        for id in batch {
            estimatedIds.remove(id)
            let h = measure(id, width: width)
            if abs((heights[id] ?? h) - h) > 0.5 { moved = true }
            heights[id] = h
        }
        if moved {
            let after = frameMinY(for: currentIds)
            layout.generation += 1
            if let first = batch.compactMap({ dataSource.indexPath(for: $0)?.item }).min() {
                layout.markRestack(from: first)
            }
            layout.invalidateLayout()
            if let landed = continuityDelta(anchors, before: before, after: after), abs(landed.delta) > 0.5 {
                reopenLog("MOVER settleEstimatedHeights anchor delta \(String(format: "%.1f", landed.delta)) held=\(Date() < landingHoldUntil)")
                collectionView.layoutIfNeeded()
                let y = clampOffset(collectionView.contentOffset.y + landed.delta)
                if abs(collectionView.contentOffset.y - y) > 0.5 {
                    UIView.performWithoutAnimation {
                        collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
                    }
                }
            }
            reassertLandingIfHeld()   // a guessed row above a just-landed reader: the landing, not the anchor, is the truth
        }
        DispatchQueue.main.async { [weak self] in self?.settleEstimatedHeights() }
    }

    /// ⛔ START FROM WHAT THIS CHAT ALREADY PROVED, instead of re-learning it with a visible jump.
    ///
    /// `sizerRefused` and `renderedHeights` die with this controller, so before this every re-entry
    /// measured the same rows with the same sizer, got the same wrong numbers, landed on them, and
    /// then corrected — and a correction is only invisible for a reader at the newest message. A
    /// reader restored mid-history saw it as the jitter he reported. See `RenderedHeightStore`.
    ///
    /// Seeded once per width. A width change clears the flag along with the caches it invalidates.
    private var seededRenderedHeights = false
    private func seedRenderedHeights(width: CGFloat) {
        guard !seededRenderedHeights, !cid.isEmpty, width > 0 else { return }
        seededRenderedHeights = true
        // Only heights whose row still has the content it rendered with (chat #59, see the store).
        let known = RenderedHeightStore.shared.heights(cid: cid, width: width, signatures: rowSignatures)
        guard !known.isEmpty else { return }
        // Only for rows this list still holds — a store entry for a message that has since been
        // deleted is dead weight, and `measure()` would never ask for it anyway.
        for (id, h) in known {
            renderedHeights[id] = h
            sizerRefused.insert(id)
        }
    }

    /// Remember a proven height so the next open of this chat does not have to discover it again.
    private func rememberRenderedHeight(_ h: CGFloat, for id: String) {
        RenderedHeightStore.shared.record(cid: cid, width: collectionView.bounds.width, id: id, height: h,
                                          signature: rowSignatures[id])
    }

    /// ⛔ A RENDERED HEIGHT DESCRIBES CONTENT, AND DIES WITH IT.
    ///
    /// `measure()` returns `renderedHeights[id]` for a refused row without asking the sizer anything,
    /// which is exactly right while the row still holds what it rendered — and exactly wrong the
    /// moment it does not. A reaction landing, an edit, a photo resolving, a tombstone replacing a
    /// message: all of them change the height, and none of them could get past a cached number.
    ///
    /// Called only from the two paths that re-measure BECAUSE the content signature changed, never
    /// from a plain refresh — a selection flip re-renders every visible row without changing any of
    /// their content, and clearing there would throw away the truth and re-measure with the sizer
    /// that was already proven wrong about it.
    private func invalidateRenderedHeight(_ id: String) {
        guard renderedHeights.removeValue(forKey: id) != nil else { return }
        sizerRefused.remove(id)
        RenderedHeightStore.shared.forget(cid: cid, id: id)
    }

    // Frame minY per row for an id order, exactly what MessageLayout will produce (y-accumulated heights
    // from the oldest). Used to build the before/after maps of the scroll-continuity token.
    /// ⛔ A ROW THAT CHANGED WHILE OFF SCREEN STILL CHANGED HEIGHT — his report, 2026-08-26, with a
    /// photograph of the unread divider stacked into the bubbles around it, and the second time that
    /// exact picture has been sent.
    ///
    /// Every path that lands content asks `rowSignatures` which rows changed, and every one of them
    /// asked it about the VISIBLE rows only — then wrote `lastRowSigs = rowSignatures`, marking the
    /// off-screen changes as seen. That is right for RECONFIGURE (reconfiguring a cell you cannot
    /// see is wasted work, and reconfiguring every visible cell on every emission was the flashing),
    /// and wrong for MEASUREMENT, which is not about cells at all.
    ///
    /// The unread divider is the case that proves it: the chat opens at the newest message and
    /// `anchorUnread` then marks the first unread, which is by definition a screen or more above the
    /// reader. That row grows by ~33pt, nothing re-measures it, and when the reader scrolls up the
    /// cell draws a divider inside a frame that never made room for it.
    ///
    /// The reader is held still by the same anchor the load paths use: rows above them that changed
    /// height move their content, and the delta puts it back.
    private func remeasureOffscreenChanged(_ changed: [String], visible: Set<String>) {
        // owner audit 2026-10-06 chat #31: the VISIBLE changed rows go on to `refreshVisible`, whose
        // `measure()` returned the stale rendered height for a row the sizer was once wrong about (photo,
        // album, voice). The frame kept the old size, the new content drew over the next bubble, and
        // only the late height report fixed it a frame later. Both callers pass every changed row
        // here before refreshing, so the rendered height dies with the content for all of them, the
        // same as the ids-changed path and the cancelled-tile watcher already do.
        for id in changed where visible.contains(id) { invalidateRenderedHeight(id) }
        let width = collectionView.bounds.width
        guard width > 0 else { return }
        let offscreen = changed.filter { !visible.contains($0) }
        guard !offscreen.isEmpty else { return }
        collectionView.layoutIfNeeded()
        // A row changing height in place, which is their `.loadSameLocation`: bottom-biased.
        let anchors = continuityAnchors(relativeToTop: false)
        let before = frameMinY(for: currentIds)
        var moved = false
        for id in offscreen {
            invalidateRenderedHeight(id)   // reached only for rows whose content signature changed
            let h = measure(id, width: width)
            guard abs((heights[id] ?? h) - h) > 0.5 else { continue }
            heights[id] = h
            moved = true
        }
        guard moved else { return }
        let after = frameMinY(for: currentIds)
        layout.generation += 1
        layout.invalidateLayout()
        guard let landed = continuityDelta(anchors, before: before, after: after),
              abs(landed.delta) > 0.5 else { return }
        collectionView.layoutIfNeeded()
        // ⛔ NEVER INSIDE ANOTHER WRITER'S PASS. This is the one offset write in the file that had no
        // stand-down at all, and it is reachable from `apply`'s same-ids path — which an inset update
        // can be running underneath. Writing here then hands the rest of that update an offset it did
        // not measure. (A finger is deliberately NOT excluded: unlike `verifyAnchor`, this correction
        // is the only thing keeping the reader still when an OFF-SCREEN row above them changes
        // height, and skipping it would move them rather than merely fail to hold them.)
        guard !isUpdatingInsets else { return }
        let y = clampOffset(collectionView.contentOffset.y + landed.delta)
        guard abs(collectionView.contentOffset.y - y) > 0.5 else { return }
        // owner audit 2026-10-06 chat #40: `setContentOffset(_:animated:)` is the call `stopScrolling()`
        // uses to END a fling, so a row above changing height mid-fling stopped the list dead. Under a
        // finger or a coast the offset is shifted through the plain property instead, which moves the
        // content by the delta and leaves the deceleration (and the pan) running. At rest, unchanged.
        if collectionView.isDecelerating || collectionView.isDragging || collectionView.isTracking {
            UIView.performWithoutAnimation {
                collectionView.contentOffset = CGPoint(x: 0, y: y)
            }
            return
        }
        UIView.performWithoutAnimation {
            collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
        }
    }

    /// ⛔ A CHANGED ROW JUST OFF SCREEN IS STILL A LIVE CELL — owner, 2026-09-27, a screenshot after
    /// picking a wallpaper on Auto: the new bubble colour on the rows at the bottom, the OLD colour on
    /// the row just above them.
    ///
    /// With prefetching on, UIKit builds cells before they scroll in and keeps cells that just scrolled
    /// out, and neither kind is in `indexPathsForVisibleItems`. Every path here reconfigured the
    /// visible rows only, so a prefetched cell kept the content it was built with and was shown as-is
    /// when the reader scrolled to it. reconfigureItems is the call made for this: it re-runs the
    /// registration on a prefetched cell, and does nothing for a row that has no cell. Heights are
    /// `remeasureOffscreenChanged`'s job and are already settled by the time this runs.
    private func reconfigureOffscreenChanged(_ changed: [String], visible: Set<String>) {
        let offscreen = changed.filter { !visible.contains($0) }
        guard !offscreen.isEmpty else { return }
        var snapshot = dataSource.snapshot()
        // Against the snapshot, never `currentIds`: reconfigureItems aborts on an id it does not hold.
        let present = Set(snapshot.itemIdentifiers)
        let split = splitByRouteFlip(offscreen.filter(present.contains))
        guard !split.reconfigure.isEmpty || !split.reload.isEmpty else { return }
        if !split.reconfigure.isEmpty { snapshot.reconfigureItems(split.reconfigure) }
        queueReload(split.reload, into: &snapshot)
        dataSource.apply(snapshot, animatingDifferences: false)
    }

    private func frameMinY(for ids: [String]) -> [String: CGFloat] {
        var out = [String: CGFloat](minimumCapacity: ids.count)
        var y: CGFloat = 0
        for id in ids {
            out[id] = y
            y += heights[id] ?? 44
        }
        return out
    }

    // Late rendered-height report from a hosted cell.
    private func reportHeight(_ h: CGFloat, for id: String) {
        let hh = ceil(h)
        guard hh > 0 else { return }
        // owner audit 2026-10-06 chat #58: a hosted cell can still report while its row is leaving
        // (a delete, a trim). Writing that id into `heights`, `renderedHeights` and the store kept
        // heights for rows the list no longer holds, which the leave-time pruning had already passed.
        guard currentIds.contains(id) else { return }
        if let old = heights[id] {
            guard abs(old - hh) > 2 else { return }   // ignore sub-pixel noise
        } else {
            heights[id] = hh
            return
        }
        // ⛔ BEFORE THE REVEAL, RECORD IT — DO NOT THROW IT AWAY.
        //
        // This used to be a bare `guard didReveal else { return }`, and the comment on it ("never
        // re-lay-out during the open — the pre-measure owns it") was right about the LAYOUT and wrong
        // about the KNOWLEDGE. A row disagreeing with the sizer during the open is the single most
        // useful thing this list can learn, and dropping it meant the same disagreement was
        // rediscovered a moment later, after the reveal, where the correction is something the reader
        // can see. Nothing here touches the layout: the numbers are recorded, and the reveal-time and
        // scroll-time paths use them from then on — including the next time this chat is opened.
        guard didReveal else {
            sizerRefused.insert(id)
            renderedHeights[id] = hh
            rememberRenderedHeight(hh, for: id)
            return
        }
        // ⛔ AND NEVER SYNCHRONOUSLY, BECAUSE THIS IS A RENDER PASS. `reportHeight` is called from a
        // SwiftUI `onPreferenceChange` inside the cell's own update, and the tail of this method
        // invalidates the layout and calls `layoutIfNeeded()`. Doing that from inside a layout/render
        // pass re-enters UIKit's layout while it is still walking the previous one, which is a
        // documented way to get inconsistent frames — bubbles landing on top of one another mid-scroll.
        // The reference app never invalidates layout from a cell at all; a size change there goes
        // through a fresh load. One runloop hop is the cheap equivalent of that rule.
        DispatchQueue.main.async { [weak self] in self?.applyReportedHeight(hh, for: id) }
    }

    /// The tail of `reportHeight`, one runloop tick later. Re-checks staleness because the row may have
    /// been re-measured, replaced or trimmed in the gap.
    private func applyReportedHeight(_ hh: CGFloat, for id: String) {
        guard isViewLoaded, !isDisappearing, currentIds.contains(id) else { return }
        guard let cached = heights[id], abs(cached - hh) > 2 else { return }
        guard canLandLoad else { needsRefreshOnSettle = true; pendingSettleHeights.insert(id); return }
        let w = collectionView.bounds.width
        guard w > 0 else { return }
        // ⛔ A REFUSED ROW TAKES THE HEIGHT IT RENDERED AT — owner, 2026-08-25, bubbles drawn on top of
        // one another. This used to `return` for a refused row and, before that, adopt the SIZER's
        // number for every row: so a row the sizer measured SHORT kept a short frame while its content
        // drew at full height, and `MessageLayout` refuses self-sizing, so the overflow landed on the
        // next bubble. `sizerRefused` then guaranteed it was never revisited: permanent overlap.
        //
        // ⚠️ THE JUSTIFICATION THAT USED TO STAND HERE IS STALE, and it is worth knowing why. It said a
        // LinkPreviewCard "renders nothing until an async fetch completes". That has not been true since
        // previews started travelling WITH the message (see `ThreadView`, the card is built from
        // `message.linkPreview` and there is no viewer-side fetch). Audited today, EVERY bubble type
        // measures deterministically — images and video from stored width/height, albums from a pure
        // solver, voice from stated constants. So this branch should now be close to dead. It is kept
        // as a net, not a routine path: if a row ever does render at a height the sizer cannot produce,
        // the render is what the person can see, and the layout must agree with it rather than with a
        // number that has already been proven wrong.
        //
        // ⚠️ THE OLD COMMENT'S FEAR WAS REAL BUT ITS FIX WAS BACKWARDS. Two authorities did fight:
        // reportHeight adopted the render, the apply path re-measured with the sizer and put the wrong
        // number back, and the pair reconciled forever. The answer is not to crown the wrong one — it is
        // to make there be ONE. `renderedHeights` records the truth for that row and `measure()` returns
        // it, so both paths now say the same thing and the loop cannot form. It also self-terminates:
        // once adopted, the next report matches the cache and returns at the guard above.
        if sizerRefused.contains(id) {
            renderedHeights[id] = hh
            rememberRenderedHeight(hh, for: id)
            adoptHeight(hh, for: id)
            return
        }
        let sized = measure(id, width: w)
        if abs(sized - hh) > 2 {
            sizerRefused.insert(id)
            renderedHeights[id] = hh
            rememberRenderedHeight(hh, for: id)
            adoptHeight(hh, for: id)   // the render is the truth for this row from here on
            return
        }
        adoptHeight(sized, for: id)
    }

    // MARK: - The single position owner

    // ADOPT A NEW HEIGHT FOR ONE ROW, KEEPING THE READER STILL.
    //
    // This is the only path by which a height changes after a row has been measured, and it is the whole
    // late-height story: there is no second mechanism, no capture/restore, no post-hoc setContentOffset.
    //
    // The correction rides `contentOffsetAdjustment` on the invalidation context, so it lands in the same
    // layout transaction as the frame change, never a frame late. The delta is zero unless the changed row
    // lies ABOVE the reader's anchor; a row below the viewport moves nothing they can see.
    private func adoptHeight(_ h: CGFloat, for id: String) {
        adoptHeights([id: h])
    }

    // ⛔ ONE LAYOUT PASS FOR EVERY ROW THAT CORRECTED IN THE SAME TURN — perf audit 2026-11-11, L5.
    // A fling into rows that only had an estimate brings several of them in during one frame, and
    // each used to run its own anchor capture, two whole-list position maps, a full re-stack and a
    // `layoutIfNeeded`. The reference app's list does the same thing with one transaction: every
    // size change queued together is applied in one layout, with one offset correction. Here the
    // dequeue corrections are collected (`queueDequeueHeight`) and land together, and the layout
    // re-stacks only from the first changed row down (`MessageLayout.markRestack`).
    //
    // For a single row this is exactly the old path, step for step.
    private func adoptHeights(_ batch: [String: CGFloat]) {
        guard collectionView.bounds.height > 0, !batch.isEmpty else { return }
        var changes: [(id: String, from: CGFloat, to: CGFloat)] = []
        for (id, h) in batch {
            RxTrace.log("adoptHeight id=\(id.suffix(5)) h=\(h) cached=\(heights[id] ?? -1)")
            // owner audit 2026-10-06 chat #57: 0.5, not 2. The 2pt noise filter belongs to the SwiftUI
            // height REPORTS and is applied there (`reportHeight`, `applyReportedHeight`) before they
            // get here; here it also swallowed exact plan drifts of 1-2pt, leaving the frame off for good.
            if let cached = heights[id], abs(cached - h) > 0.5 { changes.append((id, cached, h)) }
        }
        guard !changes.isEmpty else { return }
        guard canLandLoad else {
            for c in changes { pendingSettleHeights.insert(c.id) }
            needsRefreshOnSettle = true
            return
        }
        let growth = changes.reduce(CGFloat(0)) { $0 + ($1.to - $1.from) }
        let firstItem = changes.compactMap { dataSource.indexPath(for: $0.id)?.item }.min()
        func bumpGeneration() {
            layout.generation += 1
            if let firstItem { layout.markRestack(from: firstItem) }
        }
        // ⛔ A READER AT THE NEWEST FOLLOWS THE NEW BOTTOM — his report, 2026-08-27: send or receive
        // a photo or video and the list ends up off the bottom, jump arrow showing.
        //
        // Everything below this preserves an ANCHOR: the row the reader is looking at is held
        // visually still while the content changes around it. That is right for someone reading
        // history and wrong for someone sitting at the newest message, because "hold the anchor
        // still" while a media row below it grows taller means the bottom moves away from them by
        // exactly the growth — the newest message slides under the fold and the arrow appears.
        //
        // ⚠️ THE REFERENCE ALREADY SAYS THIS, and `updateInsets` already carries their line for the
        // inset case: "If we were scrolled to the bottom, don't do any fancy math. Just stay at the
        // bottom." This is the same rule at the other site that moves content — a row adopting its
        // real rendered height, which for a photo or video is the normal course of events.
        //
        // Asked BEFORE the height lands, for the same reason the anchors are: afterwards the bound
        // has already moved and a reader who was at it no longer looks like one.
        if isAtNewest {
            // owner audit 2026-10-06 chat #60: under a live finger or a fling a setContentOffset
            // resets the pan and kills the fling. The bottom is followed through the layout's own
            // contentOffsetAdjustment instead, which UIScrollView honours under a pan (the anchored
            // branch below relies on the same). The shift is how far the bound itself moves: the
            // whole height change for a chat taller than the screen, nothing for a short one.
            if collectionView.isDragging || collectionView.isTracking || collectionView.isDecelerating {
                let raw = safeContentHeight + collectionView.adjustedContentInset.bottom - collectionView.bounds.height
                let shift = max(minContentOffsetY, raw + growth) - max(minContentOffsetY, raw)
                for c in changes { heights[c.id] = c.to }
                bumpGeneration()
                let ctx = UICollectionViewLayoutInvalidationContext()
                if shift != 0 { ctx.contentOffsetAdjustment = CGPoint(x: 0, y: shift) }
                layout.invalidateLayout(with: ctx)
                collectionView.layoutIfNeeded()
                return
            }
            for c in changes { heights[c.id] = c.to }
            bumpGeneration()
            layout.invalidateLayout()
            collectionView.layoutIfNeeded()
            let bound = maxContentOffsetY
            if abs(collectionView.contentOffset.y - bound) > 0.5 {
                collectionView.setContentOffset(CGPoint(x: 0, y: bound), animated: false)
                lastStableOffset = bound   // chat #60: like every other offset write here
            }
            recordDistanceFromBottom()
            return
        }
        // Captured BEFORE the height lands, so the anchors describe the layout the reader is
        // looking at rather than the one being built (their token is taken before the update too).
        //
        // ⛔ BOTTOM-BIASED, AND THIS IS THE SITE THE 2026-08-27 BUG RAN THROUGH. A row adopting its
        // real rendered height is a change in place; the rows that do it while the reader comes back
        // down a conversation sit BELOW the top of the viewport, so a top-biased anchor could not see
        // them move and returned a zero correction while the content grew taller.
        let anchors = continuityAnchors(relativeToTop: false)
        let beforeY = frameMinY(for: currentIds)
        for c in changes { heights[c.id] = c.to }
        let afterY = frameMinY(for: currentIds)
        bumpGeneration()
        let landed = continuityDelta(anchors, before: beforeY, after: afterY)
        let delta = landed?.delta ?? 0
        let ctx = UICollectionViewLayoutInvalidationContext()
        if delta != 0 { ctx.contentOffsetAdjustment = CGPoint(x: 0, y: delta) }
        layout.invalidateLayout(with: ctx)
        collectionView.layoutIfNeeded()
        var anchorName = "NONE"
        if let l = landed, let a = l.anchor { anchorName = String(a.id.suffix(6)) }
        for c in changes {
            reopenLog("MOVER adoptHeight id=\(c.id.suffix(5)) \(String(format: "%.1f", c.from)) -> \(String(format: "%.1f", c.to)) anchor=\(anchorName) delta=\(String(format: "%.1f", delta)) batch=\(changes.count)")
        }
        if delta != 0 { verifyAnchor(landed?.anchor) }
    }

    /// Dequeue-time corrections (the cell registration's safety net), collected and applied as one
    /// batch on the next main-queue turn: the same async hop each one used to take alone, so the
    /// correction still never runs inside the dequeue that found it. See `adoptHeights`.
    private var queuedDequeueHeights: [String: CGFloat] = [:]
    private var dequeueHeightFlushScheduled = false

    private func queueDequeueHeight(_ h: CGFloat, for id: String) {
        queuedDequeueHeights[id] = h
        guard !dequeueHeightFlushScheduled else { return }
        dequeueHeightFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.dequeueHeightFlushScheduled = false
            let batch = self.queuedDequeueHeights
            self.queuedDequeueHeights = [:]
            self.adoptHeights(batch)
        }
    }

    // The row the reader's position is measured against. WHICH visible row that is depends on the
    // caller's bias — see `continuityAnchors(relativeToTop:)`. Top-biased (a page of older history, a
    // rotation-free mid-drag refresh) it is the row closest to the origin, and a change above it is
    // what moves the reader. Bottom-biased, the default everywhere else and the reference app's rule
    // for every load but `.loadOlder`, it is the last row on screen, so a change anywhere above it is
    // compensated and the bottom of the viewport is what stays still.
    //
    // A cascade rather than a single pick, so a row that is deleted or trimmed in the same update falls
    // through to the next candidate instead of giving up.
    /// ⛔ THE BIAS FLIPS WITH THE KIND OF CHANGE — the reference app's rule, and ours had only half of
    /// it. Their `ScrollContinuity` carries an `isRelativeToTop` flag, and their own comment explains
    /// both settings: relative to the top means "the top-most visible interaction should remain the
    /// same distance from the top of the chat history", relative to the bottom means "the bottom-most
    /// visible interaction should remain the same distance from the top of the keyboard". They pick
    /// the first ONLY for a page of older history and the second for everything else — a new message,
    /// a row re-measuring, a load in place. Their search order is the same list either way, reversed
    /// for the bottom bias: *"Honor the scroll continuity bias. If we prefer continuity with regard
    /// to the bottom of the viewport, start with the last items."*
    ///
    /// Ours took the top-most rows in every case, and that is the shortfall injector behind the
    /// owner's 2026-08-27 report. Coming back down a conversation, the rows that render for the first
    /// time and adopt a corrected height are the ones BELOW the top-most anchor — an anchor which
    /// therefore does not move, so the delta is zero, so the offset is held while the content grows
    /// taller under the reader and the newest message drifts out of reach.
    ///
    /// Both directions still fall back through the same cascade in `continuityDelta`: the bias only
    /// decides which end of the viewport is asked first.
    ///
    /// ⚠️ EVERY VISIBLE ROW IS A CANDIDATE, not the first six. Theirs walks the whole visible list in
    /// bias order and then falls through to any row present in both load windows; ours capped at six,
    /// and when all six leave in one update — deleting a screenful of selected messages does exactly
    /// that — `continuityDelta` finds nothing, returns a delta of zero, and the reader jumps by
    /// whatever moved above them. A viewport holds a dozen or so rows, so the cap bought nothing.
    /// (Their third tier, any row in the window, is still not implemented here.)
    ///
    /// ⛔ INSIDE THE LANDING HOLD THE RESTORED ROW IS ASKED FIRST — owner, builds 842/843, the reopen
    /// jump. A restored position is TOP-relative (`reportReadingPosition`: the top-most row and its
    /// distance below the top edge), while every mover here is bottom-biased. So when a visible row
    /// under the restored one took its real height during the open (a cold `RenderedHeightStore`
    /// after launch, a changed signature from the first server window), the bottom row was held and
    /// the restored row slid by the growth: inside `adoptHeight` for good, and in the apply only until
    /// its completion re-landed it, a frame after the screen had drawn. The reference app's continuity
    /// takes a preferred row before the visible list; while a restore is being held, that row is the
    /// one the reader was put on, so the correction lands in the same layout transaction.
    private func continuityAnchors(relativeToTop: Bool) -> [Anchor] {
        let visible = viewportIndexPaths()
        let ordered: [IndexPath] = relativeToTop ? visible : Array(visible.reversed())
        var anchors = ordered.compactMap { ip -> Anchor? in
            guard let id = dataSource.itemIdentifier(for: ip),
                  let attr = collectionView.layoutAttributesForItem(at: ip) else { return nil }
            return Anchor(id: id, distanceFromOrigin: attr.frame.minY - collectionView.contentOffset.y)
        }
        // The unread landing is top-aligned exactly like a restored one, and is preferred the same
        // way for as long as it is pinned (`pinUnreadLanding`).
        if isLandingHeld, landedTarget?.offset != nil || pinUnreadLanding,
           let restored = landedTarget?.id,
           let i = anchors.firstIndex(where: { $0.id == restored }) {
            anchors.insert(anchors.remove(at: i), at: 0)
        }
        return anchors
    }

    /// ⛔ THE FIRST ANCHOR THAT SURVIVED THE CHANGE, NOT THE FIRST ANCHOR — the reference app's
    /// fallback chain (`invalidationContentOffsetAdjustment`: preferred row → every visible row →
    /// any row present both before and after), ported 2026-08-25 after reading their layout.
    ///
    /// ⚠️ ONE ANCHOR IS A SINGLE POINT OF FAILURE, AND IT FAILS SILENTLY. The row a correction is
    /// measured against can be gone by the time the correction is computed — deleted, expired, or
    /// trimmed off the far end of the load window by the very update being landed. With one anchor
    /// there is then nothing to measure, the delta comes out ZERO, and the offset is left alone
    /// while the content above the reader has moved: a jump, arriving from the one path that exists
    /// to prevent jumps. The cascade was already written and only the load path used it.
    ///
    /// ⛔ THREE TIERS, AS THEIRS HAS. `applyContentOffsetAdjustmentIfNecessary` tries the preferred
    /// anchor, then every visible row in bias order, and then — the tier we were missing — ANY row
    /// present in both the before and after windows, again in bias order, with their own comment:
    /// *"Fail over to trying to use any interaction in the before & after load windows."*
    ///
    /// Ours stopped after the visible rows, and when every one of them leaves in a single update the
    /// delta came out zero and the reader jumped by whatever had moved above them. Deleting a
    /// screenful of selected messages does exactly that, and so does a trim that takes the whole
    /// viewport. The third tier costs one dictionary walk on a path that has already given up.
    ///
    /// ⚠️ THE THIRD TIER CANNOT PRODUCE AN `Anchor`, and that is not a defect. An `Anchor` carries
    /// `distanceFromOrigin`, which only means something for a row that was ON SCREEN when the anchors
    /// were captured; a row from the far end of the window has no such distance. So the delta is
    /// returned with a nil anchor: the correction is applied, and `verifyAnchor` — which re-pins
    /// against a remembered on-screen position — correctly does nothing afterwards.
    private func continuityDelta(_ anchors: [Anchor],
                                 before: [String: CGFloat],
                                 after: [String: CGFloat]) -> (delta: CGFloat, anchor: Anchor?)? {
        for a in anchors {
            guard let b = before[a.id], let f = after[a.id] else { continue }
            return (f - b, a)
        }
        // Tier three: any row that survived the update, walked in document order (oldest first).
        // ⚠️ Theirs walks this tier in BIAS order and ours does not — the bias lives with the anchor
        // list, which by definition has already failed by the time we are here. For a delta it makes
        // no difference which surviving row is measured, because every one of them moved by the same
        // amount unless content changed BETWEEN them, and a tier-three fallback is already the case
        // where the viewport's own rows are gone.
        for (id, b) in before.sorted(by: { $0.value < $1.value }) {
            guard let f = after[id] else { continue }
            return (f - b, nil)
        }
        return nil
    }

    /// Re-pin against the first anchor that still resolves, for the same reason.
    private func verifyAnchor(_ anchors: [Anchor]) {
        for a in anchors where dataSource.indexPath(for: a.id) != nil {
            verifyAnchor(a)
            return
        }
    }

    // Where one row sat, measured from the coordinate origin. The whole "keep the reader still" contract
    // is expressed in this one value: put that row back at that distance and nothing has moved.
    private struct Anchor {
        let id: String
        let distanceFromOrigin: CGFloat
    }

    // THE ONLY VERIFICATION NET IN THE FILE, and the only place outside a declared scroll intent that
    // writes contentOffset. It runs after a land that carried a non-zero adjustment: a page of history
    // landing above a reader, a row above them changing height, a deletion above them. It never runs
    // during a healthy scroll and it never runs when the adjustment was zero. A live finger is excluded because a pan re-derives the offset from its own baseline every
    // tick and would visibly fight a correction.
    private func verifyAnchor(_ anchor: Anchor?) {
        guard let anchor,
              !collectionView.isDragging, !collectionView.isTracking, !collectionView.isDecelerating,
              let ip = dataSource.indexPath(for: anchor.id),
              let attr = layout.layoutAttributesForItem(at: ip) else { return }
        let want = clampOffset(attr.frame.minY - anchor.distanceFromOrigin)
        if abs(collectionView.contentOffset.y - want) > 2 {
            RxTrace.log("verifyAnchor WRITE \(collectionView.contentOffset.y) -> \(want)")
            collectionView.setContentOffset(CGPoint(x: 0, y: want), animated: false)
            lastStableOffset = want
        }
    }

    // MARK: - Scroll intents
    //
    // Every deliberate move of the reader is one of these three. Nothing else in this file is allowed to
    // write contentOffset (the sole exception is verifyAnchor above, which enforces the reader NOT moving).
    // Each intent states what it wants, and one shared rule decides whether it may happen â€” instead of
    // fifteen call sites each inventing their own guard, which is how four unrelated bugs produced one
    // symptom.
    private enum ScrollIntent {
        /// `userInitiated` = the reader ASKED for this, by tapping the down-arrow. Automatic ones
        /// (own send, a width-change re-anchor) leave it false and keep the finger rule.
        case newest(animated: Bool, userInitiated: Bool = false)
        case message(String)          // reply / search jump to a specific row
        case initialPosition          // the very first landing, before the list is visible
    }

    // The one safety rule: never move the reader while their finger is on the glass. Deceleration is
    // deliberately NOT included (the reference app tracks it separately): a fling that is still coasting toward the
    // newest message should absolutely end up there. The first landing happens before the list is even
    // visible, so it is never gated.
    private func perform(_ intent: ScrollIntent) {
        switch intent {
        case .newest(let animated, let userInitiated):
            guard didFirstLand else { return }
            pinUnreadLanding = false   // the reader is being moved on: the unread pin must not pull them back
            // A TAP IS NOT A DROP. The finger rule stands for AUTOMATIC jumps — nothing moves the
            // reader while they are touching the glass — and they wait for the lift rather than
            // being dropped (see scrollViewDidEndDragging), because the binding that carries them
            // is one-shot.
            //
            // ⛔ BUT AN ASKED-FOR JUMP OUTRANKS THE FINGER — owner, 2026-08-24: "the arrow button
            // works only when the swipe is finished". Parking his tap was the whole delay. The rule
            // exists so an ARRIVING MESSAGE cannot yank the list out from under someone who is
            // reading; a thumb on the arrow is the reader asking to be moved, which is the opposite
            // situation, and deferring it makes the button feel broken rather than careful.
            //
            // Two fingers is all it takes to reach this: one still coasting the list, one on the
            // arrow. `scrollToOffset` kills the coast on its way past, so landing mid-fling is
            // already handled — this only stops us refusing the request in the first place.
            if !userInitiated {
                guard !isUserScrolling else {
                    pendingNewestJump = animated
                    // owner audit 2026-10-06 chat #8: a resting touch that never becomes a drag gets
                    // no drag-end callback, so the parked jump outlived it and fired at the end of
                    // some later, unrelated drag. Watch for the lift ourselves.
                    schedulePendingNewestJumpCheck()
                    return
                }
            }
            pendingNewestJump = nil
            scrollToOffset(maxContentOffsetY, animated: animated)
        case .message(let id):
            // owner audit 2026-10-06 chat #8: the reader asked for a specific message, so an
            // automatic jump to the newest parked before it is stale and must not fire later.
            pendingNewestJump = nil
            pinUnreadLanding = false   // a jump to a message ends the unread pin, as a finger does
            guard let ip = dataSource.indexPath(for: id),
                  let attr = collectionView.layoutAttributesForItem(at: ip) else { return }
            // The reference messenger's jump: the flash fires when the scroll animation ENDS, or at
            // once when no scroll is needed (owner, 2026-10-08). Held here until then.
            pendingJumpHighlight = id
            defer { if !programmaticScrollAnimating { performJumpHighlightIfNeeded() } }
            // Centre-if-not-entirely-on-screen: when the target row is already fully visible, don't move
            // at all â€” repeated next/prev taps between two on-screen results then feel stable instead of
            // re-centering the list on every tap.
            let visible = CGRect(x: 0,
                                 y: collectionView.contentOffset.y + collectionView.adjustedContentInset.top,
                                 width: collectionView.bounds.width,
                                 height: collectionView.bounds.height
                                    - collectionView.adjustedContentInset.top
                                    - collectionView.adjustedContentInset.bottom)
            if visible.contains(attr.frame) { return }
            // owner audit 2026-10-06 chat #9: centre in the VISIBLE band (the same rect as the test
            // above), not the full bounds. With the keyboard up the bottom inset is far larger than
            // the top, and centring in the bounds put the row half a keyboard low, under the composer.
            let bandShift = (collectionView.adjustedContentInset.bottom - collectionView.adjustedContentInset.top) / 2
            scrollToOffset(clampOffset(attr.frame.midY - collectionView.bounds.height / 2 + bandShift),
                           animated: true)
        case .initialPosition:
            // Nothing unread: the newest message, which is the bottom of the content.
            guard let target = initialScrollId,
                  let ip = dataSource.indexPath(for: target),
                  let attr = layout.layoutAttributesForItem(at: ip) else {
                collectionView.setContentOffset(CGPoint(x: 0, y: maxContentOffsetY), animated: false)
                lastStableOffset = maxContentOffsetY
                return
            }
            // ⛔ TWO KINDS OF LANDING, AND THE OFFSET SAYS WHICH. A first-unread row lands near the
            // top with 12pt of breathing room under the nav bar — a placement chosen for reading
            // forward. A RESTORED reading position lands at exactly the offset it was left at, which
            // is the whole point of having remembered it: theirs restores the last visible
            // interaction to its own on-screen position, not to a fresh one.
            // Both are "how far below the viewport's top edge this row should sit", which is exactly
            // what `reportReadingPosition` measured, so the two are the same quantity and the
            // arithmetic is one line for both.
            let belowTop = initialScrollOffset ?? 12
            let y = clampOffset(attr.frame.minY - collectionView.adjustedContentInset.top - belowTop)
            collectionView.setContentOffset(CGPoint(x: 0, y: y), animated: false)
            lastStableOffset = y
        }
    }

    private func scrollToOffset(_ y: CGFloat, animated: Bool, sendCurve: Bool = false) {
        stopSendGlideLink()   // any new move replaces a send glide in flight
        let target = clampOffset(y)
        guard abs(collectionView.contentOffset.y - target) > 0.5 else { return }
        lastStableOffset = target
        // ⛔ THE DESTINATION IS RECORDED HERE, BEFORE THE MOVE, AND IT HAS TO BE. `recordDistanceFromBottom`
        // only ever ran on the UNANIMATED branch below and on finger-driven scrolls — during an
        // animated glide none of `isDragging` / `isTracking` / `isDecelerating` is set, so
        // `scrollViewDidScroll` skips its record for every frame of it. The recorded place therefore
        // still described where the reader was BEFORE the jump, and `restoreReaderPosition` reads
        // exactly that value to decide whether they belong at the newest message: jump from the
        // newest to a quoted message a screen up, and the stale zero said "this reader is at the
        // bottom", so the landing was snapped straight back down. A jump states where the reader
        // asked to be; that is what the record must hold from the moment it is issued.
        //
        // It also fixes the send glide honestly rather than by accident: a glide aimed at the bound
        // records zero, so if the composer shrinks mid-flight and the landing comes up short, the
        // net still knows this reader belongs at the newest message and closes the gap.
        lastKnownDistanceFromBottom = max(0, maxContentOffsetY - target)
        if animated {
            // KILL THE COAST FIRST. An animated setContentOffset issued while the list is still
            // decelerating is swallowed: UIScrollView keeps driving the offset from its own fling and our
            // animation never takes. That is the reported "tap the down arrow mid-swipe and nothing
            // happens, it only works once the scrolling stops". The intent gate above deliberately allows
            // a jump during deceleration (finger down only), so the refusal was never ours — it was UIKit.
            // Writing the offset it already has, unanimated, ends the deceleration in place. This is
            // the reference app's `stopScrolling()` verbatim, and like theirs it is UNCONDITIONAL: they
            // never test isDecelerating, because the flag can read false while an animation is still in
            // flight, and re-writing an offset that is already at rest costs nothing.
            // ⚠️ THE MARK COMES FIRST, AND THAT ORDERING IS THE WHOLE OF THE SECOND REPORT (owner
            // 2026-08-13: still dead mid-scroll on a build that has the coast-kill above). Killing
            // the coast makes UIKit fire `scrollViewDidEndDecelerating` immediately, and that
            // callback runs `settleFlush()` — so with the mark still down, `canLandLoad` was true
            // inside it and whatever land had been parked went through right there, its async
            // snapshot completion arriving in the middle of the glide we were about to start and
            // putting the reader back. The kill worked; what came in through the door it opened did
            // not. Marked first, that same callback sees an animation in flight and defers.
            scrollingAnimationDidStart()   // lands defer until the glide completes
            stopScrolling()
            // owner audit 2026-10-06 chat #41: remember where THIS glide is going and when it set
            // off, so an end callback that belongs to the glide it just replaced can be told apart.
            glideTarget = target
            glideStartedAt = CACurrentMediaTime()
            // AND THEN CHECK THAT IT ACTUALLY HAPPENED. Everything above is a chain of things that
            // each have to hold; this asks the only question that matters — am I there? — and puts
            // the reader there if not. Skipped the moment the reader takes over or a newer move
            // supersedes this one, so it can never fight a hand on the glass.
            glideSeq &+= 1
            let seq = glideSeq
            if sendCurve {
                startSendGlide(from: collectionView.contentOffset.y, to: target, seq: seq)
            } else {
                startingGlide = true
                collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: true)
                startingGlide = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.checkGlideArrival(seq: seq, target: target, lastY: nil)
            }
        } else {
            collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
            recordDistanceFromBottom()
        }
    }

    // MARK: - Land-when-safe
    //
    // the reference app's actual gate (CVLoadCoordinator.loadLandWhenSafe â†’ canLandLoad, read from their source
    // 2026-07-27). Note what is NOT in it: isDragging, isTracking, isDecelerating. Loads land WHILE your
    // finger is down; the reader is kept still by the layout, not by refusing the work.
    //
    // A page of history landing above a live finger is held still by the layout's own
    // contentOffsetAdjustment inside the batch update, which UIScrollView honours under a pan; the
    // reference app lands loads mid-drag the same way.
    private var canLandLoad: Bool {
        if selectionAnimationState == .animating { return false }
        // the reference app's `contextMenuVisible`, from UIKit's own callbacks. NO selection exception here: the land
        // that opens selection mode is exactly the one that must wait, because it reloads the cell the
        // menu is animating back into.
        if contextMenuVisible { return false }
        // The same rule for SWIFTUI-presented menus, which UIKit's callbacks cannot see â€” the action
        // closure marks this window as its menu starts dismissing (see noteMenuActionTick).
        if Date() < menuDismissGraceUntil { return false }
        // Belt to the same braces, covering the press before UIKit decides a menu is happening.
        if Date() < interactionHoldUntil { return false }
        // Our send glide and any programmatic animated scroll.
        if sendAnimating || programmaticScrollAnimating { return false }
        // A reply swipe owns its cell's transform; a relayout under it moves the thing being dragged.
        if swipingCell != nil { return false }
        return true
    }

    // the reference app's `viewState.isUserScrolling`: FINGER DOWN ONLY. Deceleration is tracked separately and
    // deliberately does not count.
    private var isUserScrolling: Bool { collectionView.isDragging || collectionView.isTracking }

    /// THEIR ANSWER TO THIS EXACT PROBLEM, read from their own list source (`ListView.stopScrolling()`,
    /// and the `ignoreScrollingEvents` guard at the top of their `scrollViewDidScroll`). Ending a
    /// fling means writing the offset the scroller already has, and that write makes UIKit call
    /// straight back into our delegate — so they raise a flag first and their own callbacks go deaf
    /// for the length of it. Every one of their programmatic offset writes is wrapped this way, not
    /// only this one.
    ///
    /// Ours needed it for the same reason and did not have it: the callback the stop fires runs
    /// `restoreReaderPosition()` and `settleFlush()`, either of which can move the reader, and both
    /// were running INSIDE the stop that was supposed to be clearing the way for a jump.
    private var ignoringScrollEvents = false

    private func stopScrolling() {
        let was = ignoringScrollEvents
        ignoringScrollEvents = true
        collectionView.setContentOffset(collectionView.contentOffset, animated: false)
        ignoringScrollEvents = was   // restore, never assume false — theirs nests too
    }

    /// A jump-to-newest that arrived while a finger was down, waiting for the lift. `nil` = none.
    private var pendingNewestJump: Bool?
    private var newestJumpCheckScheduled = false

    /// owner audit 2026-10-06 chat #8: the parked jump's own lift detector. `scrollViewDidEndDragging`
    /// only fires for a touch that became a drag; a finger that rested and lifted got no callback, so
    /// the jump stayed parked and fired at the end of a later drag, minutes on, after the reader had
    /// scrolled up on purpose. This checks every 0.1s while the jump is parked: once no finger is down
    /// it runs the jump, exactly as the drag-end flush does. It stops as soon as anything has taken the
    /// jump (drag end, a user jump, a jump to a message) because those clear `pendingNewestJump`.
    private func schedulePendingNewestJumpCheck() {
        guard !newestJumpCheckScheduled else { return }
        newestJumpCheckScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self else { return }
            self.newestJumpCheckScheduled = false
            guard self.pendingNewestJump != nil else { return }
            if self.isUserScrolling { self.schedulePendingNewestJumpCheck(); return }
            // A long-press menu or a reply swipe owns the touch: the jump stays parked and the menu's
            // or swipe's own end releases it (chat #64). Polling on would only fire it under the menu.
            if self.pressOrSwipeOwnsTouch { return }
            self.releaseParkedNewestJump()
        }
    }
    /// Bumped by every animated glide so a late arrival check can tell whether it is still the
    /// current one — see scrollToOffset.
    private var glideSeq: Int = 0
    /// The offset the glide in flight is flying to, and when it set off. `nil` = no glide.
    private var glideTarget: CGFloat?
    private var glideStartedAt: CFTimeInterval = 0
    /// True only inside the animated `setContentOffset` that starts a glide: an end callback UIKit
    /// delivers from in there belongs to the animation being replaced, never to the new one.
    private var startingGlide = false

    /// THE GLIDE'S ARRIVAL CHECK, half a second after it set off.
    ///
    /// ⛔ THE SAME STAND-DOWNS EVERY OTHER OFFSET WRITER HONOURS. This checked only for a finger, so:
    /// tap jump-to-latest, flick the list within half a second, and at t=0.5 the reader is coasting
    /// with no finger down and no NEW scroll issued — so `glideSeq` still matches and this hard-wrote
    /// the old target, killing the fling. Deceleration is a reader in motion. A context menu is up
    /// means nothing may move (the menu's snapshot is anchored to a frame from before). And a
    /// controller on its way out should write nothing at all.
    ///
    /// owner audit 2026-10-06 chat #6: standing down used to leave `programmaticScrollAnimating` set,
    /// and UIKit does not report the end of a glide the reader interrupted, so every land waited for
    /// the 5s watchdog. A reader in motion now ENDS the glide (without writing); a menu or a
    /// disappearing screen clears the flag quietly.
    ///
    /// owner audit 2026-10-06 chat #61: (a) a glide UIKit already reported finished is not completed
    /// a second time (the flag is the proof), (b) the target is re-clamped, because the bound can have
    /// moved since the glide set off (the composer shrinking), and (c) a glide that is still moving at
    /// this point is let finish instead of being cut short: the offset is sampled a frame apart and
    /// only written once it has stopped changing.
    private func checkGlideArrival(seq: Int, target: CGFloat, lastY: CGFloat?) {
        guard seq == glideSeq, programmaticScrollAnimating else { return }
        if collectionView.isDragging || collectionView.isTracking || collectionView.isDecelerating {
            glideInterruptedByReader()
            return
        }
        if contextMenuVisible || isDisappearing {
            endGlideQuietly()
            return
        }
        let y = collectionView.contentOffset.y
        let want = clampOffset(target)
        // There, and UIKit's end callback was lost: complete it as that callback would have.
        if abs(y - target) <= 2 || abs(y - want) <= 2 {
            sendAnimating = false
            scrollingAnimationDidComplete()
            return
        }
        if let lastY, abs(y - lastY) <= 0.5 {
            collectionView.setContentOffset(CGPoint(x: 0, y: want), animated: false)
            lastStableOffset = want
            sendAnimating = false
            scrollingAnimationDidComplete()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.checkGlideArrival(seq: seq, target: target, lastY: y)
        }
    }

    // MARK: - The send transition (the reference app's 13.1, owner 2026-10-25)
    //
    // Read from their `ChatMessageTransitionNode` at release-13.1. The shipped preset is `.bezier`:
    // 0.3s, the bubble's bottom travels from the input field's bottom on a custom vertical curve,
    // its leading edge from the field's leading edge on an ease-out horizontal curve, and the list
    // scrolls on the SAME vertical curve and duration so the bubbles above rise with it. (Their
    // spring "squash and pop" preset sits behind a debug flag that defaults to off; it is not what
    // the app ships, so it is not copied.)
    //
    // ⛔ THE BUBBLE GROWS OUT OF THE FIELD, BEHIND THE GLASS (owner 2026-10-26, with a video of the
    // system Messages app): the flying bubble starts at the composer pill's full size with the text
    // where it was typed, then shrinks into the finished bubble while it moves right and up. It is
    // drawn between the list and the bottom bar, so the composer's glass stays on top of it and the
    // composer itself never changes. The row's own bubble is hidden for the 0.3s and shown at the end.
    // (The first version moved the finished bubble from the field's left edge, so a small bubble
    // was seen at the left rising first and only then sliding over.)

    static let sendDuration: CFTimeInterval = 0.3
    static let sendVerticalCurve = CAMediaTimingFunction(controlPoints: 0.19919472913616398, 0.010644531250000006,
                                                          0.27920937042459737, 0.91025390625)
    static let sendHorizontalCurve = CAMediaTimingFunction(controlPoints: 0.23, 1.0, 0.32, 1.0)

    private var sendGlideLink: CADisplayLink?
    private var sendGlide: (from: CGFloat, to: CGFloat, start: CFTimeInterval, seq: Int)?

    /// The field the newest row's text left from, when that row is a text bubble this phone just
    /// sent. Taken once from the composer, so a later land cannot fly the same send twice.
    private func textSendSource(for id: String?) -> ChatComposerView.TextSendSource? {
        guard let id, case .bubble(let b)? = rowModels[id]?.content,
              b.isMe || (b.wide && b.meta.tick == .sending) else { return nil }
        switch b.body {
        case .text, .jumbomoji, .voice: break
        default: return nil
        }
        return (composerBar as? ChatComposerView)?.takeTextSendSource()
    }

    /// One send in flight: the bubble-coloured shape, the picture of the finished bubble riding in
    /// it, where it started (this view's coordinates) and the row it lands on.
    private final class SendFlight {
        let id: String
        let shape = UIView()
        let picture: UIView
        let pill: CGRect
        let textX: CGFloat
        let start: CFTimeInterval
        weak var hidden: MessageRowCell?
        var link: CADisplayLink?
        init(id: String, picture: UIView, pill: CGRect, textX: CGFloat, start: CFTimeInterval) {
            self.id = id; self.picture = picture; self.pill = pill; self.textX = textX; self.start = start
        }
    }
    private var sendFlight: SendFlight?

    /// The list scrolls to the newest on the send curve while the bubble flies from the field to its
    /// row. Every frame reads the row's live place, so the flight lands exactly where the scroll puts it.
    private func flyOwnSendIntoPlace(id: String, source: ChatComposerView.TextSendSource) {
        pinUnreadLanding = false
        pendingNewestJump = nil
        guard let ip = dataSource.indexPath(for: id),
              collectionView.layoutAttributesForItem(at: ip) != nil else {
            perform(.newest(animated: true)); return
        }
        scrollToOffset(maxContentOffsetY, animated: true, sendCurve: true)
        collectionView.layoutIfNeeded()
        endSendFlight()
        guard let cell = collectionView.cellForItem(at: ip) as? MessageRowCell,
              let bubble = cell.bubbleForFlight(in: view) else { return }
        let f = SendFlight(id: id, picture: bubble.picture, pill: view.convert(source.pill, from: nil),
                           textX: view.convert(CGPoint(x: source.textX, y: 0), from: nil).x,
                           start: CACurrentMediaTime())
        f.shape.isUserInteractionEnabled = false
        f.shape.backgroundColor = bubble.color
        f.shape.layer.cornerCurve = .continuous
        f.picture.isUserInteractionEnabled = false
        // Between the list and the bottom bar: the composer's glass is drawn over the flight.
        view.insertSubview(f.shape, belowSubview: bottomBarContainer)
        view.insertSubview(f.picture, aboveSubview: f.shape)
        cell.contentView.alpha = 0
        f.hidden = cell
        sendFlight = f
        // ⛔ RUN BY CORE ANIMATION, NOT FRAME BY FRAME (owner 2026-10-27: "it jumps 3 times, not
        // smooth"). The flight used to be placed by a display link on the main thread, and the send
        // itself (sealing, the write, the new row's layout) holds the main thread in exactly those
        // 0.3 s, so most frames were never drawn. The whole path is now handed to the render server
        // as keyframes sampled from the same two curves, which it plays at the screen's own rate
        // whatever the main thread is doing. The landing place is where the row will be once the
        // list's scroll to the newest has finished.
        let dstNow = cell.previewBubble.convert(cell.previewBubble.bounds, to: view)
        let dst = dstNow.offsetBy(dx: 0, dy: collectionView.contentOffset.y - clampOffset(maxContentOffsetY))
        animateSendFlight(f, to: dst)
    }

    /// The landing (owner 2026-10-27, the system Messages app): the bubble eases a little smaller as
    /// it arrives, then settles back to full size once it is in its row.
    static let sendLandScale: CGFloat = 0.94
    static let sendSettleDuration: CFTimeInterval = 0.24

    private func animateSendFlight(_ f: SendFlight, to dst: CGRect) {
        let steps = 36
        var shapeFrames: [CGRect] = [], radii: [CGFloat] = [], picFrames: [CGRect] = [], scales: [CGFloat] = []
        for i in 0...steps {
            let t = Double(i) / Double(steps)
            let g = sendFlightGeometry(f, dst: dst, t: t)
            shapeFrames.append(g.shape); radii.append(g.radius); picFrames.append(g.picture)
            // Full size until the last third, then down to the landing scale on an ease-in.
            let k = max(0, (t - 0.66) / 0.34)
            scales.append(1 - (1 - Self.sendLandScale) * CGFloat(k * k))
        }
        func keyframes(_ path: String, _ values: [Any]) -> CAKeyframeAnimation {
            let a = CAKeyframeAnimation(keyPath: path)
            a.values = values
            a.duration = Self.sendDuration
            a.calculationMode = .linear
            return a
        }
        let last = shapeFrames.count - 1
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak f] in
            guard let self, let f, self.sendFlight === f else { return }
            self.landSendFlight(f)
        }
        // Model values are the landing ones, so nothing snaps back when the animations end.
        f.shape.frame = shapeFrames[last]
        f.shape.layer.cornerRadius = radii[last]
        f.picture.frame = picFrames[last]
        let scaleT = CATransform3DMakeScale(Self.sendLandScale, Self.sendLandScale, 1)
        f.shape.layer.transform = scaleT
        f.picture.layer.transform = scaleT
        f.shape.layer.add(keyframes("position", shapeFrames.map { NSValue(cgPoint: CGPoint(x: $0.midX, y: $0.midY)) }), forKey: "fly.p")
        f.shape.layer.add(keyframes("bounds.size", shapeFrames.map { NSValue(cgSize: $0.size) }), forKey: "fly.s")
        f.shape.layer.add(keyframes("cornerRadius", radii), forKey: "fly.r")
        f.picture.layer.add(keyframes("position", picFrames.map { NSValue(cgPoint: CGPoint(x: $0.midX, y: $0.midY)) }), forKey: "fly.p")
        let scaleValues = scales.map { NSValue(caTransform3D: CATransform3DMakeScale($0, $0, 1)) }
        f.shape.layer.add(keyframes("transform", scaleValues), forKey: "fly.t")
        f.picture.layer.add(keyframes("transform", scaleValues), forKey: "fly.t")
        CATransaction.commit()
    }

    /// Arrived: the row's own bubble takes over at the landing scale and springs back to full size.
    private func landSendFlight(_ f: SendFlight) {
        let row = f.hidden
        endSendFlight()
        guard let bubble = row?.previewBubble else { return }
        let a = CASpringAnimation(keyPath: "transform.scale")
        a.fromValue = Self.sendLandScale
        a.toValue = 1
        a.mass = 1
        a.stiffness = 420
        a.damping = 22
        a.initialVelocity = 0
        a.duration = max(Self.sendSettleDuration, a.settlingDuration)
        bubble.layer.add(a, forKey: "send.settle")
    }

    /// The flight at time `t` (0...1). Sideways on the horizontal curve, up on the vertical one, the
    /// reference's two curves: the left edge closes in from the pill's to the bubble's, the bottom and
    /// height go from the pill's to the bubble's, and the text picture travels from where the typed
    /// text began to its place in the bubble. False once the row is gone.
    private func sendFlightGeometry(_ f: SendFlight, dst: CGRect, t: Double)
        -> (shape: CGRect, radius: CGFloat, picture: CGRect) {
        let h = CGFloat(Self.sendHorizontalCurve.value(at: t))
        let v = CGFloat(Self.sendVerticalCurve.value(at: t))
        func mix(_ a: CGFloat, _ b: CGFloat, _ k: CGFloat) -> CGFloat { a + (b - a) * k }
        let src = f.pill
        let minX = mix(src.minX, dst.minX, h), maxX = mix(src.maxX, dst.maxX, h)
        let maxY = mix(src.maxY, dst.maxY, v), height = mix(src.height, dst.height, v)
        let shape = CGRect(x: minX, y: maxY - height, width: maxX - minX, height: height)
        let radius = min(mix(20, BubbleMetrics.bigCorner, v), height / 2)
        // The picture is the finished bubble at its own size; its text starts where the typed text did.
        let picX = mix(f.textX - BubbleMetrics.hPad, dst.minX, h)
        let picture = CGRect(x: picX, y: shape.midY - dst.height / 2, width: dst.width, height: dst.height)
        return (shape, radius, picture)
    }

    /// The flight ends: the row's own bubble shows again and the flying views go.
    private func endSendFlight() {
        guard let f = sendFlight else { return }
        sendFlight = nil
        f.link?.invalidate()
        f.hidden?.contentView.alpha = 1
        f.shape.removeFromSuperview()
        f.picture.removeFromSuperview()
    }

    /// The scroll half. ⛔ RUN BY CORE ANIMATION, NOT FRAME BY FRAME (owner 2026-10-28: the bubble
    /// flies smoothly now but the other messages jump as they make room). The offset used to be
    /// written every frame from a display link on the main thread, and the send holds that thread in
    /// exactly these 0.3 s, so the older messages skipped frames under a smooth flight. The bubble got
    /// the same fix on 10-27 (`animateSendFlight`). Now the offset goes to the newest at once and the
    /// list's layer plays the way there as keyframes on the same vertical curve, ADDITIVE on top of
    /// the real offset, so a composer shrinking mid-flight still shows through instead of snapping at
    /// the end. `scrollViewDidScroll` gets the one final offset; the wallpaper slices follow it.
    private func startSendGlide(from: CGFloat, to: CGFloat, seq: Int) {
        sendGlide = (from, to, CACurrentMediaTime(), seq)
        collectionView.setContentOffset(CGPoint(x: 0, y: to), animated: false)
        let steps = 36
        let a = CAKeyframeAnimation(keyPath: "bounds.origin.y")
        a.values = (0...steps).map { i -> CGFloat in
            let k = CGFloat(Self.sendVerticalCurve.value(at: Double(i) / Double(steps)))
            return (from - to) * (1 - k)
        }
        a.isAdditive = true
        a.duration = Self.sendDuration
        a.calculationMode = .linear
        collectionView.layer.add(a, forKey: Self.sendGlideKey)
        // The blurred wallpaper under incoming bubbles was placed for the final offset; the same
        // values on its own position keep it still on the screen while the rows slide over it.
        let w = a.copy() as! CAKeyframeAnimation
        w.keyPath = "position.y"
        WallpaperBlurSliceView.followGlide(in: collectionView, animation: w, key: Self.sendGlideKey)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.sendDuration) { [weak self] in
            guard let self, let g = self.sendGlide, g.seq == seq, seq == self.glideSeq,
                  self.programmaticScrollAnimating else { return }
            self.stopSendGlideLink()
            self.sendAnimating = false
            self.scrollingAnimationDidComplete()
        }
    }
    private static let sendGlideKey = "send.glide"

    @objc private func sendGlideTick(_ link: CADisplayLink) {
        guard let g = sendGlide, g.seq == glideSeq, programmaticScrollAnimating else {
            stopSendGlideLink(); return
        }
        let t = min(1, max(0, (link.targetTimestamp - g.start) / Self.sendDuration))
        // Re-clamped every frame: the composer shrinking after a long send moves the bound mid-flight.
        let to = clampOffset(g.to)
        let y = g.from + (to - g.from) * CGFloat(Self.sendVerticalCurve.value(at: t))
        collectionView.setContentOffset(CGPoint(x: 0, y: t >= 1 ? to : y), animated: false)
        guard t >= 1 else { return }
        stopSendGlideLink()
        sendAnimating = false
        scrollingAnimationDidComplete()
    }

    private func stopSendGlideLink() {
        sendGlideLink?.invalidate()
        sendGlideLink = nil
        // A hand or a newer move ends the glide where the list really is.
        if sendGlide != nil {
            collectionView.layer.removeAnimation(forKey: Self.sendGlideKey)
            WallpaperBlurSliceView.followGlide(in: collectionView, animation: nil, key: Self.sendGlideKey)
        }
        sendGlide = nil
    }

    /// owner audit 2026-10-06 chat #6: clear the glide's gates without touching the reader's place.
    private func endGlideQuietly() {
        stopSendGlideLink()
        scrollAnimationWatchdog?.invalidate()
        scrollAnimationWatchdog = nil
        programmaticScrollAnimating = false
        sendAnimating = false
        glideTarget = nil
    }

    /// owner audit 2026-10-06 chat #6: the reader's hand ended a programmatic glide. UIKit sends no
    /// end callback for that, so the glide is closed here and whatever it held back may land (loads
    /// land under a finger by design, see Land-when-safe). Where the reader actually is gets recorded,
    /// not where the glide was going.
    private func glideInterruptedByReader() {
        guard programmaticScrollAnimating || sendAnimating else { return }
        endGlideQuietly()
        recordDistanceFromBottom()
        settleFlush()
    }

    private func scrollingAnimationDidStart() {
        programmaticScrollAnimating = true
        scrollAnimationWatchdog?.invalidate()
        // owner audit 2026-10-06 chat #6: in the common run-loop modes, so the net also fires while a
        // finger is scrolling (a default-mode timer waits for the scroll to end).
        let watchdog = Timer(timeInterval: 5, repeats: false) { [weak self] _ in
            self?.scrollingAnimationDidComplete()
        }
        RunLoop.main.add(watchdog, forMode: .common)
        scrollAnimationWatchdog = watchdog
    }

    /// The row a jump is heading to; flashed once the jump has landed. See `.message` in `perform`.
    private var pendingJumpHighlight: String?

    private func performJumpHighlightIfNeeded() {
        guard let id = pendingJumpHighlight else { return }
        pendingJumpHighlight = nil
        guard let ip = dataSource.indexPath(for: id),
              let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { return }
        cell.performJumpHighlight()
    }

    private func scrollingAnimationDidComplete() {
        scrollAnimationWatchdog?.invalidate()
        scrollAnimationWatchdog = nil
        programmaticScrollAnimating = false
        glideTarget = nil
        defer { performJumpHighlightIfNeeded() }   // after the landing is corrected below
        // ⛔ THE GLIDE WAS AIMED BEFORE THE COMPOSER SHRANK — the other half of the long-message gap.
        // `perform(.newest(animated:))` captures `maxContentOffsetY` when it starts, and on a long
        // send the composer collapses WHILE it is flying, which moves that bound. Landing on the old
        // one is short of the newest message by exactly the height the composer gave back, which is
        // the empty space he photographed. The clamp is already the app's stated invariant for this —
        // at rest the reader is never beyond the newest — so the landing simply has to consult it.
        //
        // ⚠️ AFTER the flags are cleared, never before: `restoreReaderPosition` stands down while
        // either animation flag is set, so calling it any earlier is a no-op.
        //
        // ⚠️ AND BEFORE `recordDistanceFromBottom` on the next line, which is why the order here is
        // not arbitrary: the glide's landing place is corrected first, and the corrected place is
        // what gets recorded as where the reader now is.
        restoreReaderPosition()
        recordDistanceFromBottom()   // a glide or jump has landed; this is where the reader now is
        // ⛔ AND THE SAVED READING POSITION, WHICH THIS LINE NOT BEING HERE WAS A REAL BUG — his
        // report, 2026-08-27: "when I open a chat it sometimes shows older messages instead of the
        // latest, and it does not happen every time."
        //
        // `reportReadingPosition` is what CLEARS the store when the reader is at the newest, and it
        // was wired only to the two drag settle points. Every programmatic landing came through here
        // instead — the jump arrow, a send glide, a jump to a quoted message, the auto-scroll when a
        // message arrives — so returning to the bottom by any of those left the middle-of-the-chat
        // row that had been saved on the way up still sitting on disk. The store is disk-backed, so
        // one such exit poisoned every future open of that conversation until the reader happened to
        // DRAG to the bottom. That is precisely the "not every time".
        reportReadingPosition()
        settleFlush()
        autoLoadMoreIfNeeded()
    }

    // Flush whatever was blocked by a genuine animation (see canLandLoad) once that animation ends.
    // Loads do not come through here â€” they retry on their own tight loop â€” so what is left is the tail of
    // work that a keyboard, selection, context-menu or send animation legitimately held back.
    /// One pending settle retry at a time. Without the flag a gate that stays shut for half a second
    /// would queue one of these per attempt; with it there is always exactly one in flight.
    private var settleRetryScheduled = false
    private func scheduleSettleRetry() {
        guard !settleRetryScheduled else { return }
        settleRetryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self else { return }
            self.settleRetryScheduled = false
            self.settleFlush()          // re-parks itself if the gate is still shut
        }
    }

    private func settleFlush() {
        guard canLandLoad else {
            // ⛔ A HELD-BACK SELECTION FLIP MUST COME BACK AND TRY AGAIN.
            //
            // This used to return here and nothing rescheduled it, so an exit that arrived while the
            // gate was shut (a context menu still dismissing, a send glide, a swipe in flight) waited
            // for some unrelated future land to carry it — and if none came, the checkboxes stayed.
            // Their equivalent is a load coordinator that retries on its own loop; this is the same
            // promise, made only for the work that cannot be left half done.
            if selectionAnimationState == .willAnimate || needsRefreshOnSettle { scheduleSettleRetry() }
            return
        }
        if let pending = pendingIdsApply {
            pendingIdsApply = nil
            apply(rowIds: pending, scrollTarget: nil)
            // The land may have STARTED an animation (send glide) â€” continuing into the reconfigure work
            // below would land content mid-animation, the exact violation the gate exists to prevent.
            guard canLandLoad else { return }
        }
        guard needsRefreshOnSettle else { return }
        needsRefreshOnSettle = false
        // A DEFERRED SELECTION FLIP MUST FLUSH AS A SELECTION FLIP. This path used to run only the
        // signature diff â€” and entering selection changes no row's CONTENT signature, so the deferred
        // every-cell reload silently became a no-op: the gate correctly held the land back and the flush
        // then dropped it, leaving `.willAnimate` stuck and the checkboxes missing until the next
        // unrelated land. Mirror apply()'s selection branch here.
        if selectionAnimationState == .willAnimate {
            landSelectionFlip()
            return
        }
        let visibleSet = Set(collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
        let allChanged = currentIds.filter { rowSignatures[$0] != lastRowSigs[$0] }   // content changes
        lastRowSigs = rowSignatures
        remeasureOffscreenChanged(allChanged, visible: visibleSet)              // heights are not about cells
        reconfigureOffscreenChanged(allChanged, visible: visibleSet)            // ready-made cells off screen
        let changed = allChanged.filter { visibleSet.contains($0) }
        let heightIds = pendingSettleHeights                                    // late height reports
        pendingSettleHeights.removeAll()
        let target = Array(Set(changed).union(heightIds))
        guard !target.isEmpty else { return }
        refreshVisible(target)
    }

    /// A selection flip lands as a refresh of EVERY live cell (see apply's selection branch).
    ///
    /// owner audit 2026-10-06 chat #34: both flip sites used to write `lastRowSigs = rowSignatures`
    /// and refresh only the visible cells, so a row OFF screen whose content changed in the same land
    /// (a reaction, an edit, the unread divider) was recorded as handled without being re-measured or
    /// reconfigured, and no later diff could find it again. The off-screen half of the ordinary
    /// signature diff now runs first. Parked late heights of visible rows are covered by the live
    /// refresh; parked heights of off-screen rows stay parked instead of being thrown away.
    private func landSelectionFlip() {
        beginSelectionAnimationWindow()
        let live = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        let liveSet = Set(live)
        let allChanged = currentIds.filter { rowSignatures[$0] != lastRowSigs[$0] }
        lastRowSigs = rowSignatures
        remeasureOffscreenChanged(allChanged, visible: liveSet)
        reconfigureOffscreenChanged(allChanged, visible: liveSet)
        pendingSettleHeights.subtract(liveSet)
        if !live.isEmpty { refreshVisible(live) }
    }

    // Split ids into (reconfigure, reload): a row whose RENDER ROUTE flipped since it was last configured
    // (uikit â†” SwiftUI â€” e.g. a plain text message gained a reaction) must be RELOADED so the other cell
    // class is dequeued; reconfigureItems reuses the same cell instance, which can't switch renderers.
    private func splitByRouteFlip(_ ids: [String]) -> (reconfigure: [String], reload: [String]) {
        var reconf: [String] = [], reload: [String] = []
        for id in ids {
            let newRoute = rowModels[id] != nil
            if let old = configuredRoutes[id], old != newRoute { reload.append(id) } else { reconf.append(id) }
        }
        return (reconf, reload)
    }

    // Queue a split's reload half. Clearing configuredRoutes FIRST is load-bearing: the provider
    // serves the last-configured class when an entry exists (the crash guard), and a reload replaces
    // the cell, so the fresh dequeue must be free to take the new class or the swap never happens.
    private func queueReload(_ ids: [String], into snapshot: inout NSDiffableDataSourceSnapshot<Int, String>) {
        guard !ids.isEmpty else { return }
        ids.forEach { configuredRoutes.removeValue(forKey: $0) }
        snapshot.reloadItems(ids)
    }

    // Repair channel for the provider's crash guard: ids that were served their OLD cell class to
    // satisfy an in-flight reconfigure, and now need a real reload to swap renderers. Async because
    // the provider runs inside UIKit's update pass — applying a snapshot there would re-enter it.
    private var routeRepairIds = Set<String>()
    private func scheduleRouteRepair(_ id: String) {
        let firstInBatch = routeRepairIds.isEmpty
        routeRepairIds.insert(id)
        guard firstInBatch else { return }
        DispatchQueue.main.async { [weak self] in self?.runRouteRepair() }
    }

    /// owner audit 2026-10-06 chat #35: the repair used to reload rows the moment it ran, outside the
    /// land gate (a reload under a dismissing context menu is what strands its blur, and one under a
    /// glide lands mid-flight) and outside the position owner (a repaired row above the reader that
    /// changed height moved them). It now waits for `canLandLoad` like every other land, and holds the
    /// reader with the same bottom-biased continuity anchor a row re-measuring in place uses. Ids that
    /// arrive while it waits join the same batch (`routeRepairIds` is not empty, so no second loop).
    private func runRouteRepair() {
        guard !routeRepairIds.isEmpty else { return }
        guard canLandLoad else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in self?.runRouteRepair() }
            return
        }
        let ids = routeRepairIds
        routeRepairIds.removeAll()
        var snap = dataSource.snapshot()
        let inSnapshot = Set(snap.itemIdentifiers)
        let present = ids.filter { inSnapshot.contains($0) }
        guard !present.isEmpty else { return }
        let listIsMoving = collectionView.isDragging || collectionView.isTracking || collectionView.isDecelerating
        let anchors = continuityAnchors(relativeToTop: false)
        let beforeY = frameMinY(for: currentIds)
        // The other renderer can measure differently — refresh the cache so the reload lands in
        // a frame of the right size.
        var heightChanged = false
        let width = collectionView.bounds.width
        if width > 0 {
            for id in present {
                let h = measure(id, width: width)
                if abs((heights[id] ?? 0) - h) > 2 { heights[id] = h; heightChanged = true }
            }
        }
        var delta: CGFloat = 0
        var landedAnchor: Anchor?
        if heightChanged {
            layout.generation += 1
            if let landed = continuityDelta(anchors, before: beforeY, after: frameMinY(for: currentIds)) {
                delta = landed.delta
                landedAnchor = landed.anchor
            }
            if delta != 0 { layout.pendingContentOffsetAdjustment = delta }
        }
        let expectedY = collectionView.contentOffset.y + delta
        queueReload(Array(present), into: &snap)
        dataSource.apply(snap, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.layout.pendingContentOffsetAdjustment = 0
            if delta != 0 { self.verifyAnchor(landedAnchor) }
        }
        // As in refreshVisible: at rest, take the shift in this turn if UIKit did not, so it is not
        // drawn one frame late. A moving list is left to the adjustment (verifyAnchor stands down too).
        if delta != 0 && !listIsMoving {
            collectionView.layoutIfNeeded()
            let target = clampOffset(expectedY)
            layout.pendingContentOffsetAdjustment = 0
            if abs(collectionView.contentOffset.y - target) > 0.5 {
                UIView.performWithoutAnimation {
                    collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                }
                lastStableOffset = target
            }
        }
    }

    /// Which way a row that a reaction resized is drawn growing, decided by `refreshVisible` and
    /// handed to each cell as it is configured. This screen's own, never shared with another chat.
    private var reactionGrowsFromBottom = true

    // Re-measure + reconfigure on-screen rows whose content changed, then let the layout absorb any height
    // change with the reader held still.
    //
    // WHILE THE LIST IS MOVING, ONLY ROWS INSIDE THE VIEWPORT ARE TOUCHED, and that is a correctness rule
    // rather than an optimisation. The anchor is the visible row nearest the origin, so a height change on
    // any row the reader can actually see produces a delta of exactly zero: rows above it grow away from
    // them, and the anchor's own frame origin does not move. A row BELOW the viewport is the only one that
    // can shift the reader, it is not on screen, and there is nothing to gain by landing it under a moving
    // finger. Those wait for the settle, where the correction is atomic and verified.
    private func refreshVisible(_ subset: [String]? = nil) {
        let width = collectionView.bounds.width
        // A playlist's chevron tapped a moment ago. The tap is over, so a touch the scroll view may
        // still count as tracking in this same turn is not a moving list.
        let freshToggle = playlistToggle.flatMap { t -> String? in
            guard CACurrentMediaTime() - t.at < 1.5, subset?.contains(t.id) == true else { return nil }
            return t.id
        }
        let listIsMoving = collectionView.isDragging || collectionView.isDecelerating
            || (collectionView.isTracking && freshToggle == nil)
        let reachable = listIsMoving
            ? viewportIndexPaths().compactMap { dataSource.itemIdentifier(for: $0) }
            : collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        let reachableSet = Set(reachable)
        var target = subset.map { s in s.filter(reachableSet.contains) } ?? reachable
        if listIsMoving, let subset {
            // Park what we deliberately skipped so it is not silently dropped.
            let skipped = subset.filter { !reachableSet.contains($0) }
            if !skipped.isEmpty {
                skipped.forEach { pendingSettleHeights.insert($0) }
                needsRefreshOnSettle = true
            }
        }
        target = target.filter { currentIds.contains($0) }
        guard !target.isEmpty else { return }
        // ⛔ A PLAYLIST OPENING OR FOLDING MOVES THE LIST BY WHAT IT MEASURES (owner 2026-11-21, a
        // screen recording: the posts above and the channel card jumped in one frame while the bubble
        // was still small, and the bubble then grew down from a top it had already left). The
        // reaction path predicts which way the row grows and slides the rows on one side; for this
        // tap the list instead writes down where every row on screen is drawn, lands the new height
        // and any correction of the offset in this turn, and slides EVERY row (the opened one too,
        // and the card above the history) from where it was drawn. The bubble grows from its top
        // inside its row; the row's own slide carries it, so at the newest message its bottom stays
        // still and anywhere else its top does, whichever the offset did. Reduce Motion: a crossfade.
        let toggleId = freshToggle.flatMap { target.contains($0) ? $0 : nil }
        if toggleId != nil { playlistToggle = nil }
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        var drawnBefore: [String: CGFloat] = [:]
        var toggledBottomBefore: CGFloat?
        var headerBefore: CGFloat?
        if let toggleId, !listIsMoving, !reduceMotion {
            let y0 = collectionView.contentOffset.y
            for cell in collectionView.visibleCells {
                guard let ip = collectionView.indexPath(for: cell),
                      let id = dataSource.itemIdentifier(for: ip) else { continue }
                drawnBefore[id] = cell.frame.minY - y0
                if id == toggleId { toggledBottomBefore = cell.frame.maxY - y0 }
            }
            if let hv = historyHeaderHost?.view { headerBefore = hv.frame.minY - y0 }
        }
        // Before-map first: any of these measurements may change a height, and the correction has to be
        // computed against the frames as they stand right now.
        let beforeY = frameMinY(for: currentIds)
        // ⛔ TOP-BIASED, AND THIS SITE ALONE KEEPS IT. Every other in-place re-measure is bottom-biased
        // to match the reference, but this one runs WHILE A FINGER IS ON THE GLASS and the rule above
        // is what makes that safe: it touches only rows inside the viewport, so with a top anchor the
        // changed row is always at or below the anchor and the delta is structurally zero. Bottom-
        // biasing it would make a reaction landing, a tick flipping or a preview resolving on any
        // visible row above the last one produce a real delta — written into
        // `pendingContentOffsetAdjustment`, which UIScrollView honours under a pan — and the
        // conversation would shift under the reader's thumb. The shortfall this leaves for a reader at
        // the newest message is exactly what `restoreReaderPosition`'s second invariant now closes, so
        // nothing is lost by keeping the guarantee that costs nothing.
        let anchors = continuityAnchors(relativeToTop: true)
        var heightChanged = false
        var grown: CGFloat = 0
        if width > 0 {
            for id in target {
                let h = measure(id, width: width)
                if let old = heights[id], abs(old - h) <= 2 { continue }
                grown += h - (heights[id] ?? h)
                heights[id] = h
                heightChanged = true
            }
        }
        // ⛔ A READER AT THE NEWEST MESSAGE KEEPS THE BOTTOM STILL IN THE SAME PASS — owner,
        // 2026-09-27: "when I react to a message the chat jumps down, then goes back to its real
        // position; the jumping happens too fast". The top anchor below let the reaction row's extra
        // height push every later bubble down for a frame, and `restoreReaderPosition` in the
        // completion then pulled the list back up: two moves where the reference app makes none.
        // At rest with the reader at the newest, every changed row is above the bottom edge, so the
        // offset simply takes the whole growth inside the same layout pass and nothing on screen
        // below the reacted bubble moves. A moving list keeps the top anchor, for the reason above.
        let pinBottom = !listIsMoving && (lastKnownDistanceFromBottom ?? 0) <= Self.atNewestTolerance
        var snapshot = dataSource.snapshot()
        // Filter against the SNAPSHOT, not against `currentIds`. Both reconfigureItems and reloadItems
        // abort the app on an identifier the snapshot does not hold, and `currentIds` is our own array â€”
        // it is assigned before the data source's async apply completes, so the two disagree for a
        // window. The snapshot in hand is the only thing that can answer this without a race. Same guard
        // reflowInserted already uses; the crash on delete proved the apply path needed it too.
        let present = Set(snapshot.itemIdentifiers)
        let split = splitByRouteFlip(target.filter(present.contains))
        if !split.reconfigure.isEmpty { snapshot.reconfigureItems(split.reconfigure) }
        queueReload(split.reload, into: &snapshot)
        var delta: CGFloat = 0
        var landedAnchor: Anchor?
        if heightChanged {
            layout.generation += 1
            let afterY = frameMinY(for: currentIds)
            if pinBottom {
                // ⛔ A SHORT CHAT HANGS FROM THE COMPOSER BY ITS TOP INSET — owner, 2026-09-27, a chat
                // of four messages: react and remove, and a gap the reaction's height opened under the
                // last bubble. The inset (`bottomAlignShortfall`) is written only by `updateInsets`,
                // which a row changing height never reaches, so the thread kept the old inset while it
                // shrank. It is recomputed here for the new height, in the same pass, so the bottom of
                // the thread stays against the composer — the same "bottom still" as a long chat.
                let newContent = safeContentHeight + grown
                let room = collectionView.bounds.height
                    - (collectionView.safeAreaInsets.top + topOverlayHeight) - bottomClearance
                let newTop = topOverlayHeight + (room > 0 ? max(0, room - newContent) : 0)
                if abs(collectionView.contentInset.top - newTop) > 0.5 {
                    let before = collectionView.contentOffset.y
                    collectionView.contentInset.top = newTop
                    RxTrace.log("pinBottom insetTop -> \(newTop) y \(before) -> \(collectionView.contentOffset.y)")
                    // Not a nav-bar inset arriving: the one-time landing repin must not read it as one.
                    if landedTopInset != nil { landedTopInset = collectionView.adjustedContentInset.top }
                }
                // Never past the new bound nor above the top.
                let newBound = max(minContentOffsetY, newContent
                                   + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
                delta = newBound - collectionView.contentOffset.y
            } else if let landed = continuityDelta(anchors, before: beforeY, after: afterY) {
                delta = landed.delta
                landedAnchor = landed.anchor
            }
            if delta != 0 { layout.pendingContentOffsetAdjustment = delta }
        }
        // Which way a row that grows from a reaction is drawn growing: up from its bottom when the
        // offset just took the whole growth (reader at the newest), else down from its top.
        // A toggled playlist always grows from its top inside its row: the list's measured slide of
        // the row decides where that top is drawn (see above).
        reactionGrowsFromBottom = toggleId != nil ? false : (pinBottom && abs(delta - grown) < 1)
        if toggleId != nil, heightChanged, reduceMotion, !listIsMoving {
            let fade = CATransition()
            fade.type = .fade
            fade.duration = 0.25
            collectionView.layer.add(fade, forKey: "playlist.crossfade")
        }
        if heightChanged {
            RxTrace.begin("refreshVisible grown=\(grown) pinBottom=\(pinBottom) delta=\(delta) y=\(collectionView.contentOffset.y) insetTop=\(collectionView.contentInset.top) moving=\(listIsMoving)")
        }
        let expectedY = collectionView.contentOffset.y + delta
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            if heightChanged { RxTrace.log("refreshVisible applied y=\(self.collectionView.contentOffset.y)") }
            self.layout.pendingContentOffsetAdjustment = 0
            if delta != 0 { self.verifyAnchor(landedAnchor) }
            // ⛔ A ROW THAT GREW UNDER A READER AT THE NEWEST MESSAGE GROWS UPWARD — owner,
            // 2026-09-26, two screenshots: reacting to the last message put its reaction row under
            // the composer. The anchor above is top-biased, so the grown row's extra height went
            // DOWN, past the bound, and `restoreReaderPosition` — whose invariant 2 is exactly "a
            // reader at the newest message stays at it" — only runs from the controller's own
            // layout pass, which a collection view re-laying out its cells does not trigger. The
            // reference app keeps the bottom edge still when the last message changes size.
            if heightChanged { self.restoreReaderPosition() }
        }
        // ⛔ THE LIST TAKES ITS NEW PLACE IN THIS TURN, NOT A FRAME LATER — owner, 2026-09-27, a
        // screenshot taken mid-reaction: the last message pushed down behind the composer, "the chat
        // jumps down and comes back a second later". The shift was handed to UIKit as the layout's
        // `targetContentOffset` adjustment, and a reconfigure-only snapshot does not always consult
        // it. So the rows grew downward on screen, and the completion's `restoreReaderPosition` put
        // them back afterwards: two moves. Here the offset is checked right after the apply and, if
        // UIKit did not take the shift, written before the screen draws; the pending adjustment is
        // cleared so a late batch cannot add it a second time.
        if heightChanged && delta != 0 {
            collectionView.layoutIfNeeded()
            let target = clampOffset(expectedY)
            layout.pendingContentOffsetAdjustment = 0
            if abs(collectionView.contentOffset.y - target) > 0.5 {
                RxTrace.log("refreshVisible CORRECT \(collectionView.contentOffset.y) -> \(target)")
                UIView.performWithoutAnimation {
                    collectionView.setContentOffset(CGPoint(x: 0, y: target), animated: false)
                }
                lastStableOffset = target
            }
        }
        // ⛔ THE NEIGHBOURS' SLIDE STARTS IN THIS TURN TOO — owner, 2026-09-27, after the fix above:
        // "the chat jumps and goes back to the correct position, like 0.020 seconds". This used to
        // run in the apply's completion, and that completion runs after the screen has drawn: the
        // same lateness that made `restoreReaderPosition` a visible second move. So one frame showed
        // the rows around the reacted bubble already at their new place, and the next frame put
        // them back at `fromValue` to start the slide. Here it is added with the new layout, so the
        // first frame drawn is the first frame of the slide. The cells were reconfigured inside
        // `apply` (visible cells are reconfigured at once), so the growth is already recorded.
        if !listIsMoving {
            collectionView.layoutIfNeeded()
            if let toggleId, !reduceMotion {
                // Any correction the apply's completion would make (the reader at the newest kept
                // there, a short chat's top inset) is made now, before the frames are measured, so
                // it is part of the slide and not a jump after the first frame.
                if heightChanged {
                    restoreReaderPosition()
                    collectionView.layoutIfNeeded()
                }
                slideRoundToggledPlaylist(toggleId, rows: target, drawnBefore: drawnBefore,
                                          toggledBottomBefore: toggledBottomBefore, headerBefore: headerBefore)
            } else {
                moveNeighboursWithReactionGrowth(target)
            }
            if heightChanged { revealOpenedPlaylist(in: target, bottomKept: pinBottom) }
        }
    }

    /// The slide for a playlist opened or folded (`refreshVisible`). Every row on screen, the toggled
    /// one included, and the history card above the rows are drawn back where they were and glide to
    /// their new places on the list's 0.4 s curve, the curve the bubble grows on. A row that was not
    /// on screen before takes the move of the rows on its side of the playlist: above it, the
    /// playlist's own top; below it, the playlist's bottom.
    private func slideRoundToggledPlaylist(_ source: String, rows: [String], drawnBefore: [String: CGFloat],
                                           toggledBottomBefore: CGFloat?, headerBefore: CGFloat?) {
        // The row views also recorded their growth for `moveNeighboursWithReactionGrowth`; this pass
        // measures instead, so the record is spent here and no later pass can use it.
        for id in rows {
            guard let ip = dataSource.indexPath(for: id),
                  let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { continue }
            _ = cell.takeReactionGrowth()
        }
        guard !drawnBefore.isEmpty else { return }
        let y = collectionView.contentOffset.y
        let sourceIP = dataSource.indexPath(for: source)
        let sourceCell = sourceIP.flatMap { collectionView.cellForItem(at: $0) }
        let topShift: CGFloat? = sourceCell.flatMap { c in drawnBefore[source].map { $0 - (c.frame.minY - y) } }
        let bottomShift: CGFloat? = sourceCell.flatMap { c in toggledBottomBefore.map { $0 - (c.frame.maxY - y) } }
        func slide(_ layer: CALayer, by shift: CGFloat?) {
            guard let shift, abs(shift) > 0.5 else { return }
            let a = CABasicAnimation(keyPath: "transform.translation.y")
            a.fromValue = shift
            a.toValue = 0
            a.isAdditive = true
            a.duration = MessageRowView.reactionDuration
            a.timingFunction = MessageRowView.reactionCurve
            layer.add(a, forKey: "reaction.neighbour.\(UUID().uuidString)")
        }
        for cell in collectionView.visibleCells {
            guard let ip = collectionView.indexPath(for: cell) else { continue }
            if let id = dataSource.itemIdentifier(for: ip), let was = drawnBefore[id] {
                slide(cell.layer, by: was - (cell.frame.minY - y))
            } else if let sourceIP {
                slide(cell.layer, by: ip < sourceIP ? topShift : bottomShift)
            }
        }
        if let hb = headerBefore, let hv = historyHeaderHost?.view {
            slide(hv.layer, by: hb - (hv.frame.minY - y))
        }
    }

    /// ⛔ AN OPENED PLAYLIST STAYS IN SIGHT (owner 2026-11-21). A reader at the newest message keeps
    /// the bottom still already (`pinBottom`), so the bubble grows up into view. Anywhere else the
    /// row grows down from its top, and its tracks can land under the composer: the list then glides
    /// up by the overflow, never so far that the bubble's own top (title and chevron) leaves the
    /// screen. Runs after the neighbours' slide is added, so both move together.
    private func revealOpenedPlaylist(in ids: [String], bottomKept: Bool) {
        guard let r = revealRow else { return }
        guard CACurrentMediaTime() - r.at < 1.5 else { revealRow = nil; return }
        guard ids.contains(r.id) else { return }
        revealRow = nil
        guard !bottomKept, let ip = dataSource.indexPath(for: r.id),
              let frame = layout.layoutAttributesForItem(at: ip)?.frame else { return }
        let y = collectionView.contentOffset.y
        let visibleTop = y + collectionView.adjustedContentInset.top
        let visibleBottom = y + collectionView.bounds.height - collectionView.adjustedContentInset.bottom
        let overflow = frame.maxY - visibleBottom
        guard overflow > 0.5 else { return }
        let shift = min(overflow, max(0, frame.minY - visibleTop))
        guard shift > 0.5 else { return }
        scrollToOffset(y + shift, animated: true)
    }

    /// ⛔ THE CONVERSATION MOVES WITH A BUBBLE THAT A REACTION RESIZED — owner, 2026-09-27, "copy
    /// the reference app's animation when I react". The list has already landed its final layout in
    /// one pass; the bubble animates from its old size (`MessageRowView.animateReactionChange`), and
    /// the rows that the resize pushed are animated back from where they were, on the same 0.4s
    /// curve: the rows ABOVE when the bubble grew up from its bottom, the rows BELOW when it grew down.
    /// Only for a single resized row: two at once would each claim the rows between them.
    private func moveNeighboursWithReactionGrowth(_ ids: [String]) {
        var grown: [(cell: UICollectionViewCell, g: CGFloat)] = []
        for id in ids {
            guard let ip = dataSource.indexPath(for: id),
                  let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { continue }
            let g = cell.takeReactionGrowth()
            if abs(g) > 0.5 { grown.append((cell, g)) }
        }
        guard grown.count == 1, let only = grown.first else { return }
        let source = only.cell, g = only.g
        let up = reactionGrowsFromBottom
        for cell in collectionView.visibleCells where cell !== source {
            let isAbove = cell.frame.minY < source.frame.minY
            guard up ? isAbove : !isAbove else { continue }
            // ⛔ ADDITIVE, ONE KEY PER SLIDE. Owner, 2026-10-25: a second change landing while a
            // slide ran replaced it under the one shared key, so the neighbours jumped to the new
            // slide's start. Additive slides add up instead: the one already running finishes its
            // own distance and the new one adds its own, from wherever the row is drawn now.
            let a = CABasicAnimation(keyPath: "transform.translation.y")
            a.fromValue = up ? g : -g
            a.toValue = 0
            a.isAdditive = true
            a.duration = MessageRowView.reactionDuration
            a.timingFunction = MessageRowView.reactionCurve
            cell.layer.add(a, forKey: "reaction.neighbour.\(UUID().uuidString)")
        }
    }

    // MARK: - Apply

    // The box a load waits in when it cannot land yet. It holds ONE set of ids â€” the latest â€” so a burst
    // of Firestore emissions collapses into a single land instead of a queue of stale ones.
    private var pendingIdsApply: [String]?
    /// A jump (reply, search result, jump arrow) that arrived while the gate was shut. It waits with
    /// the parked ids and rides whichever land goes through next, so a jump is held back exactly like
    /// a load instead of reloading and scrolling under a closing menu or a send glide.
    private var pendingScrollTarget: String?

    /// Park a jump that cannot land yet. The retry loop is what brings it back: if ids are already
    /// waiting they carry it, otherwise the current ids are parked as the vehicle (a land of the same
    /// ids is the "target already loaded" path, which then performs the jump).
    private func parkScrollTarget(_ target: String) {
        pendingScrollTarget = target
        guard pendingIdsApply == nil else { return }
        pendingIdsApply = currentIds
        scheduleLandRetry()
    }

    /// the reference app's retry loop: `asyncAfter` takes longer than `async` under load, which is what you want here
    /// â€” it backs off exactly when the CPU is busy. The load lands the instant the block clears.
    ///
    /// owner audit 2026-10-06 chat #62: one frame, not 1ms. At 1ms a gate held shut for seconds (an
    /// 8s long-press hold) re-ran apply about a thousand times a second on the main thread, against
    /// the very gesture and menu it was waiting for. One frame is the settle retry's interval too,
    /// and a land can never be drawn sooner than the next frame anyway.
    private func scheduleLandRetry() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) { [weak self] in
            guard let self, let pending = self.pendingIdsApply else { return }
            self.pendingIdsApply = nil
            self.apply(rowIds: pending, scrollTarget: nil)   // re-parks itself if it still cannot land
        }
    }

    // ⛔ NO OFF-MAIN FIRST LAND — 2026-09-28, reversing 19139911's third part. It laid the first
    // window out on a background queue and RETURNED, so the push began with the list still hidden
    // and the messages arrived into it mid-slide: the exact "REVEAL IN THIS TURN" bug the note in
    // `performFirstLandIfReady` records from 2026-08-27, and the reason the header had nothing to
    // blur for the first part of the slide (he reported both the same day). The 43ms it saved is
    // spent before the first frame again, which is what the reference apps do too: they start the
    // load before the push and slide in a screen that is already drawn. The other two parts of that
    // commit (the snapshot work off main, no republish of an unchanged window) stay.

    func apply(rowIds rawIds: [String], scrollTarget: String? = nil) {
        // LAST LINE OF DEFENCE, AND IT IS NOT OPTIONAL. `appendItemsWithIdentifiers:` throws on a repeated
        // identifier and the throw is an abort â€” the app is gone, mid-scroll, with no recovery. The repo
        // guarantees uniqueness upstream, but this is a boundary into UIKit and a crash is far worse than
        // a dropped row, so the invariant is enforced here too rather than trusted.
        var seen = Set<String>()
        seen.reserveCapacity(rawIds.count)
        let unique = rawIds.filter { seen.insert($0).inserted }
        #if DEBUG
        if unique.count != rawIds.count {
            let dupes = Set(rawIds).filter { id in rawIds.filter { $0 == id }.count > 1 }
            assertionFailure("Duplicate rowIds reached the list: \(dupes.sorted())")
        }
        #endif
        // Chronological, as handed to us. Index 0 is the oldest loaded row, the newest is last.
        let ids = unique
        let width = collectionView.bounds.width
        // A jump parked earlier comes back with whichever land goes through (the retry loop and the
        // settle flush pass nil). A newer jump wins over a parked one.
        let scrollTarget = scrollTarget ?? pendingScrollTarget
        pendingScrollTarget = nil

        // Jumps are parked like every other load: a jump that pages in history reloads the list and
        // scrolls, which is the same work the gate holds back for everything else.
        if didFirstLand, ids != currentIds, !canLandLoad {
            let wasWaiting = pendingIdsApply != nil
            pendingIdsApply = ids
            if let scrollTarget { pendingScrollTarget = scrollTarget }
            if !wasWaiting { scheduleLandRetry() }
            return
        }
        pendingIdsApply = nil       // an immediate land supersedes anything deferred (ids are the latest)

        guard ids != currentIds else {
            // THE GATE COMES FIRST, INCLUDING FOR THE SELECTION LAND. It used to sit below the selection
            // branch, so entering selection mode was the one update that bypassed every block â€” and it is
            // the single most destructive one to let through, because selection routes every row to the
            // SwiftUI cell and therefore RELOADS every visible cell. Landing that while a context menu is
            // dismissing destroys the cell the menu is animating back into. (Motion is not a reason to
            // defer anything any more, so the exception it was written for no longer exists.)
            guard canLandLoad else {
                // A jump with no data change waits for the gate too, and comes back through the retry.
                if let target = scrollTarget { parkScrollTarget(target) }
                needsRefreshOnSettle = true
                // THE CHECKBOXES DO NOT HAVE TO WAIT FOR THE WHOLE MENU (user: "checkbox is coming
                // late", three times). Selection was blocked wholesale until the context menu had
                // finished dismissing, because reloading the cell the menu is animating BACK INTO
                // strands the system's blur. That is true of exactly ONE cell — the source. Every
                // other visible row can take its checkbox right now, while the menu is still fading,
                // which is what the reference app looks like: their selection UI appears with the dismissal, not
                // after it. The source row fills in a beat later when the animator completes.
                if selectionAnimationState == .willAnimate { refreshSelectionExceptMenuSource() }
                return
            }
            // owner 2026-10-21: a content-only update lands here and spends its reason. The paths
            // below already hold the reader (top row, or the bottom for a reader at the newest).
            _ = takeUpdateReason()
            fadeInNextLand = false   // no rows came back, so nothing to fade (and no later land may)
            // A jump with no data change (target already in the loaded window), behind the gate.
            // owner audit 2026-10-06 chat #91: before the first land `perform` refuses every move
            // and the binding is one-shot, so a jump here was lost. It waits for the land instead.
            if let target = scrollTarget {
                if didFirstLand { performScrollTarget(target) } else { holdScrollTargetForFirstLand(target) }
            }
            // Selection flip: refresh EVERY live cell, not the signature-diffed subset. Entering or
            // leaving selection changes the render route of every row at once, so a per-row diff is just a
            // slower way of reaching the same answer â€” and any row the diff misses keeps its checkbox
            // after you have left selection mode.
            if selectionAnimationState == .willAnimate {
                landSelectionFlip()   // owner audit 2026-10-06 chat #34: off-screen changes too
                return
            }
            // Same rows, SwiftUI state changed (reaction added/removed, edit, media loaded, read tick).
            // A read tick arriving while you scroll reconfigures its row there and then; any height change
            // it causes goes through the layout, so it cannot move the reader.
            // Reconfigure ONLY the visible rows whose CONTENT signature changed since the last apply â€”
            // NOT every visible cell on every SwiftUI re-render. ThreadView's body re-runs constantly on
            // presence/typing/read churn with the SAME row content; reconfiguring all visible cells each
            // time re-rendered every bubble = the flashing.
            let visible = Set(collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
            let allChanged = ids.filter { rowSignatures[$0] != lastRowSigs[$0] }
            lastRowSigs = rowSignatures
            guard !allChanged.isEmpty else { return }
            // The unread divider arrives on exactly this path: the chat opens at the newest message
            // and `anchorUnread` then marks a row well above the reader.
            remeasureOffscreenChanged(allChanged, visible: visible)
            reconfigureOffscreenChanged(allChanged, visible: visible)
            let changed = allChanged.filter { visible.contains($0) }
            guard !changed.isEmpty else { return }
            refreshVisible(changed)
            return
        }

        // WHAT KIND OF CHANGE IS THIS. `newlyNewest` counts rows added at the END, which is a sent or
        // received message. Rows added at the FRONT are paged-in history; they sit above the reader and
        // the continuity delta below holds the reader still across them. A mixed batch (history AND a
        // new message in one emission) is handled by the same delta, not classified.
        // owner 2026-10-21 (the open jump): `.live` is a real arrival; anything else (the cache's
        // rows, the server's window replacing them, a re-decrypt, a page of history) must not move
        // the reader. See the glide and `holdReaderAfterLand` below.
        let updateReason = takeUpdateReason()
        let oldSet = Set(currentIds)
        let newlyNewest = ids.reversed().prefix(while: { !oldSet.contains($0) }).count
        let oldNewestId = currentIds.last   // read now: `currentIds` is replaced before the glide test

        // Content changes that BATCH with an ids change (a reaction or read-tick arriving in the same repo
        // emission as a new message â€” constant with Firestore listener batches) must still reconfigure:
        // diffable apply does NOT touch rows present in both snapshots, and they would be left stale.
        // CRASH FIX (.ips 2026-07-28-181456, SIGABRT on deleting a message). UIKit named it with no
        // symbolication needed: `-[__UIDiffableDataSourceSnapshot reconfigureItemsWithIdentifiers:]` â†’
        // `_validateReloadUpdateThrowingIfNeeded:` â†’ `objc_exception_throw` â†’ abort.
        //
        // reconfigureItems THROWS if an identifier is not in the snapshot, and the snapshot being built
        // below holds the NEW ids. This filtered against `oldSet` â€” the ids as they were BEFORE the
        // update â€” so a deleted message passed the filter, was handed to reconfigureItems, and was not
        // there. My regression, introduced when the list was inverted: the original filtered on `ids`,
        // and I swapped it to `oldSet` while rewriting around it.
        //
        // It must be BOTH: present in the new snapshot (or the reconfigure aborts the app) and changed
        // since the last apply (or every visible bubble re-renders on every emission â€” the flashing).
        let newSet = Set(ids)
        let liveSet = Set(collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
        // EVERY changed row is re-measured; only the visible ones are reconfigured. See
        // `remeasureOffscreenChanged` for why those are two different questions.
        // owner audit 2026-10-06 chat #7 (and #46): only a row that HAD a signature can have changed.
        // On the first apply `lastRowSigs` is empty, so every row counted as changed: the saved
        // rendered heights were thrown away (and forgotten in the store), and the whole window was
        // measured, undoing the "measure one screen" open. A row new to the list is measured by
        // `measureMissing`; counting it here as well measured each paged-in row twice.
        let sigChanged = ids.filter { lastRowSigs[$0] != nil && rowSignatures[$0] != lastRowSigs[$0] }
        // ⛔ A SELECTION FLIP LANDING TOGETHER WITH A ROW CHANGE STILL REACHES EVERY LIVE CELL.
        //
        // The force-refresh used to exist only on the "no rows added or removed" path above, so a
        // flip that arrived in the same turn as a delete fell down here and was left to the
        // signature diff. That is exactly what a bulk delete does: it removes the rows and calls
        // `exitSelection()` in the same turn. Any row the diff missed kept its circle.
        // Off-screen rows that existed before are included too: see `reconfigureOffscreenChanged`.
        // A row with no cell makes reconfigureItems a no-op, so this costs nothing for them.
        let contentChanged = selectionAnimationState == .willAnimate
            ? ids.filter { liveSet.contains($0) }
            : sigChanged.filter { liveSet.contains($0) || oldSet.contains($0) }
        lastRowSigs = rowSignatures

        // Radar 28167779: settle any dirty layout against the OLD data BEFORE mutating heights/ids â€” a
        // dirty layout preparing after the mutation would mix old counts with new heights.
        collectionView.layoutIfNeeded()
        // owner audit 2026-10-06 chat #90: asked AFTER the settle above, never before it. `isAtNewest`
        // reads the layout's content height, and a height change still waiting to be prepared made a
        // reader who really was at the newest read as "not at it", so the incoming bubble did not glide.
        let wasAtNewest = isAtNewest
        let beforeY = frameMinY(for: currentIds)
        // ⛔ THE ONE SITE WHERE THE BIAS IS A RUNTIME QUESTION, because this method lands every kind
        // of change. The reference app picks the bias from the load type: top-biased ONLY for
        // `.loadOlder`, bottom-biased for a load in place, a newer page and the newest page. Our
        // equivalent signal is whether the OLDEST loaded row changed, which is exactly what a page of
        // history does (and what the date-separator join below already tests for).
        // ⚠️ "THE OLDEST ROW CHANGED" IS NOT THE SAME QUESTION, and asking it that way was wrong in
        // three ways: a front-trim, a deletion of the oldest row, and a jump into history all change
        // it, and the reference treats every one of those as bottom-biased. A page of older history
        // is specifically a PREPEND — the row that used to be oldest is still here and is no longer
        // first. If it left, this was a trim or a delete, not a page.
        let pagedOlder: Bool = {
            guard let wasOldest = currentIds.first else { return false }   // first apply: no anchors anyway
            guard let idx = ids.firstIndex(of: wasOldest) else { return false }
            return idx > 0
        }()
        let anchors = continuityAnchors(relativeToTop: pagedOlder)
        // ⛔ RE-RECORD THE READER'S DISTANCE BEFORE THE LOAD LANDS. Theirs does exactly this and says
        // why: *"CVC will often use this state to ensure scroll continuity when landing loads, so
        // ensure the value is updated before landing loads."* Ours recorded only on scroll ticks and
        // at settles, so by the time a load landed the value could be several changes old — which is
        // what made it unsafe to use as a continuity fallback, and why it had ended up with a single
        // reader. Fresh at land time, it becomes the honest answer to "where was this reader" for the
        // one case the anchor cascade cannot answer at all.
        recordDistanceFromBottom()

        // Exact heights BEFORE the layout prepares (no self-size correction). Before the first land,
        // only the landing screen; the rest are estimated and settled after the slide.
        measureMissing(ids, width: width, landingOnly: !didFirstLand)
        // Every row whose content changed, on screen or not — this whole block is already bracketed
        // by `beforeY` / `afterY`, so a row above the reader growing is compensated like any other.
        for id in sigChanged {
            invalidateRenderedHeight(id)   // its CONTENT changed; what it rendered at before is stale
            heights[id] = measure(id, width: width)
        }
        // THE DATE-SEPARATOR JOIN. Date pills and cluster spacing are baked into the message row and
        // computed from the chronological index, so the oldest loaded row always carries a date pill and
        // paging history takes it away from the row that used to be oldest. That row's height changes,
        // and it is ABOVE the reader, so it is re-measured BEFORE the frames are mapped: the continuity
        // delta then includes it, and the reader does not move. (Modelling the separator as its own
        // item, as the reference app does, would remove even this.)
        let keep = newSet
        if currentIds.first != ids.first {   // the oldest loaded row changed, so the join moved
            for id in currentIds.prefix(3) where keep.contains(id) {
                heights[id] = measure(id, width: width)
            }
        }
        if !oldSet.isSubset(of: keep) {   // rows left (trim/delete): drop their caches
            heights = heights.filter { keep.contains($0.key) }
            configuredRoutes = configuredRoutes.filter { keep.contains($0.key) }
            sizerRefused = sizerRefused.filter { keep.contains($0) }
            renderedHeights = renderedHeights.filter { keep.contains($0.key) }
        }
        let afterY = frameMinY(for: ids)

        if selectionAnimationState == .willAnimate { beginSelectionAnimationWindow() }

        // THE CONTINUITY DELTA. One formula for every kind of change: how far did the reader's anchor
        // row move? For a page of older history (`pagedOlder` above) the anchor is the topmost visible
        // row, so the delta sums exactly the rows that landed above the reader. For everything else it
        // is the BOTTOM-most visible row, so anything that grew, shrank or left anywhere above it is
        // compensated and the bottom of the viewport holds still — the reference app's split, and the
        // reason a row re-measuring below the fold no longer walks the newest message out of reach.
        // Either way it is compensated inside the same update transaction (see
        // MessageLayout.targetContentOffset).
        var adjustment: CGFloat = 0
        var landedAnchor: Anchor?
        // Computed for EVERY reader, including one at the newest message: a page of history landing
        // above them moves their rows too, and the delta is what holds them still. (In the inverted
        // list this was skipped at the newest message because an append could not move anyone; an
        // append still cannot, the anchor row does not move, so the delta comes out zero on its own.)
        // Whether the cascade could answer AT ALL, which is a different question from whether the
        // answer was zero — see the fallback in the completion below.
        var anchorsResolved = false
        if let landed = continuityDelta(anchors, before: beforeY, after: afterY) {
            adjustment = landed.delta
            landedAnchor = landed.anchor
            anchorsResolved = true
        }
        // owner audit 2026-10-06 chat #39: a reaction that lands together with another change is
        // reconfigured by THIS apply, and the cell reads the growth direction at configure time. It
        // used to read whatever the last `refreshVisible` left. Decided here for this pass: the row
        // grew up from its bottom only when the bottom-biased delta took its growth, which is when
        // every changed row sits above the anchor row; otherwise it grew down from its top.
        if !contentChanged.isEmpty {
            reactionGrowsFromBottom = {
                guard !pagedOlder, let anchorId = landedAnchor?.id,
                      let anchorIdx = ids.firstIndex(of: anchorId) else { return false }
                return contentChanged.allSatisfy { id in (ids.firstIndex(of: id) ?? anchorIdx) < anchorIdx }
            }()
        }

        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(ids, toSection: 0)
        if !contentChanged.isEmpty {
            let split = splitByRouteFlip(contentChanged)
            if !split.reconfigure.isEmpty { snapshot.reconfigureItems(split.reconfigure) }
            queueReload(split.reload, into: &snapshot)
        }
        currentIds = ids
        layout.generation += 1   // ids/heights changed â†’ next prepare() rebuilds frames
        fadeInIfArmed()   // Clear Messages' Undo: the rows coming back fade in, in this same transaction

        if !didFirstLand {
            // owner audit 2026-10-06 chat #91: this branch never used the jump, and it had already
            // been taken out of `pendingScrollTarget` above, so it was lost. It waits for the land.
            if let target = scrollTarget { holdScrollTargetForFirstLand(target) }
            dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
                self?.performFirstLandIfReady()
            }
            return
        }

        // THE SEND / RECEIVE GLIDE. At the newest message a new row appends below the viewport; nothing
        // the reader can see moves, and the list then animates down to reveal it. The bubble itself
        // never animates, only the scroll does.
        // ⛔ MY OWN SEND ALWAYS GOES DOWN — owner, 2026-10-04: "sometimes when I send an image,
        // message, GIF, file or voice, the auto scroll doesn't work". The glide asked for exactly ONE
        // new row with the reader exactly at the newest. A send that lands two rows in one emission
        // (an album and its caption, a send batched with an incoming message) or a reader a few
        // points up skipped it, and the new bubble stayed parked under the composer. Now any new
        // row of mine at the end glides to the newest from wherever the reader is, as the reference
        // app does for outgoing messages. (Not keyed to the Send tap: photo, GIF, file and voice
        // sends never bump `sendTick`, which is the text path's.)
        // `ids.count > oldSet.count`: the list GREW. A pending bubble swapped for its confirmed copy
        // (same count, new id) is not a new send and must not pull a reader who has scrolled away.
        // owner audit 2026-10-06 chat #52: a send from THIS phone, not merely a message by me. `isMe`
        // is also true for what my other phone sent, which pulled a reader out of history. Every
        // optimistic row this phone inserts carries a send state (ticks `.sending` / `.failed`); a
        // message that arrives from the server, from any device, has none.
        let ownSendLanded = newlyNewest > 0 && ids.count > oldSet.count
            && ids.suffix(newlyNewest).contains { id in
                switch rowModels[id]?.content {
                // A channel post of mine is drawn on the reader's side (`wide`), not as mine, but a
                // sending tick on one can only be my own post (owner 2026-11-06: "add my send
                // animation when I post in a channel").
                case .bubble(let b)?: return (b.isMe || b.wide) && (b.meta.tick == .sending || b.meta.tick == .failed)
                case .call(let c)?: return c.mine
                default: return false
                }
            }
        // owner audit 2026-10-06 chat #53: two or more messages arriving in one emission at the newest
        // glide like one does. Only a true append (the old newest row still sits right above the new
        // rows), so a window swap is not mistaken for arrivals.
        let pureAppend = newlyNewest > 0 && oldNewestId != nil
            && ids.dropLast(newlyNewest).last == oldNewestId
        // owner 2026-10-21: only a LIVE arrival glides. The server's window landing after the cache
        // can append rows too (messages sent while the chat was closed); gliding to them on open was
        // the visible jump. A reader at the newest is put at the new newest in this same turn instead
        // (`holdReaderAfterLand`). My own send still glides whatever the reason it rode in with.
        // owner 2026-11-07: the server's window landing late, once the chat is shown and no longer
        // held, glides too. It carries the messages a notification tap opened the chat for, and a
        // reader at the newest has to be taken to them. Inside the hold it is still put there
        // without animation, in this same turn (`holdReaderAfterLand`).
        let settleArrival = updateReason == .serverSettle && pureAppend && didReveal && !isLandingHeld
        let glide = ((wasAtNewest && (newlyNewest == 1 || pureAppend) && (updateReason == .live || settleArrival))
                     || ownSendLanded)
            && scrollTarget == nil && !isUserScrolling
        if glide { sendAnimating = true }
        // owner audit 2026-10-06 chat #25: my own send that lands under a finger is not dropped. The
        // glide is refused while the finger is down, so the move is parked for the lift, the way
        // every automatic jump waits (`perform` parks it in `pendingNewestJump`).
        let parkOwnSendForLift = ownSendLanded && scrollTarget == nil && !glide
        // The row this send was waiting for has landed: the hold is over, and `sendAnimating` (or,
        // for a row that does not glide, the ordinary path) owns the offset from here. Cleared for
        // a new row of MINE from anywhere in the list, not only a glide — a send that arrived while
        // the reader is up in history must not keep the hold either.
        // owner audit 2026-10-06 chat #92: only my own row ends the hold. Someone else's message
        // landing first ended it early and let the composer's shrink walk the content down before
        // my row arrived. A hold whose row never lands still expires on its own deadline.
        if ownSendLanded { sendHoldUntil = .distantPast }
        if adjustment != 0 { layout.pendingContentOffsetAdjustment = adjustment }

        // THE GLIDE STARTS ON THE FRAME THE ROW LANDS. It used to start in the apply's completion,
        // which fires on a LATER runloop tick — so for a beat the screen sat on the old messages with
        // the new bubble parked behind the composer, and only then did the slide begin. Slow motion
        // shows exactly that staging (user's video: composer clears → nothing moves → the bubble pops
        // in parked → THEN the slide), and it is what he reads as "it shows the other messages first,
        // then my real message". One idempotent starter, called from both sides: the synchronous call
        // right after apply wins on the normal path (apply on the main queue lands the snapshot
        // synchronously when it is not animating), and the completion call is the net for an apply
        // that deferred. The 0.6s backstop clears the gate if the animated scroll produces no
        // end-callback (already exactly at the origin).
        var glideStarted = false
        let startGlide = { [weak self] in
            guard let self, glide, !glideStarted else { return }
            glideStarted = true
            // owner audit 2026-10-06 chat #50: the reader is being moved on purpose, so the one-shot
            // landing re-pin must not pull them back to where the chat opened.
            self.awaitingInitialRepin = false
            self.endLandingHold()
            self.revealNow()
            self.collectionView.layoutIfNeeded()
            // ⛔ MY TEXT LEAVES THE FIELD AND FLIES INTO PLACE (owner 2026-10-25, the reference app's
            // 13.1 send transition). Only for a text bubble of mine that this phone just sent from the
            // field; everything else glides exactly as before.
            // ⛔ NOT IN A RESTRICTED CHAT (owner 2026-11-11: "restricted chat, when sending, my
            // bubbles are flashing"). With No Screenshots on, the list lives in the secure canvas
            // (`setCaptureProtected`) and the flight is a snapshot of the new bubble put OUTSIDE it,
            // over the list. A snapshot of protected content comes out blank, so the row was hidden
            // (`contentView.alpha = 0`) under an empty flying shape and popped back on landing; and
            // where it did render, it was an unprotected copy a screenshot could catch. The source is
            // still taken, so a later land cannot fly this send.
            let flySource = ownSendLanded ? self.textSendSource(for: ids.last) : nil
            if ownSendLanded {
                DiagLog.add("FLASH# send land cid=\(self.cid.suffix(5)) restricted=\(self.captureOn) fly=\(flySource != nil && !self.captureOn) rows=\(ids.count)")
            }
            // A bubble effect (Slam, Loud: owner 2026-11-29) brings the bubble in itself, so the
            // flight from the field stays out of its way. `layoutIfNeeded` above may already have
            // shown the row and taken the effect, so one taken a moment ago counts too.
            let bubbleFx = BubbleEffects.pendingOrRecent(ids.last ?? "", cid: self.cid)?.onBubble == true
            if let source = flySource, !self.captureOn, !bubbleFx {
                self.flyOwnSendIntoPlace(id: ids.last ?? "", source: source)
            } else {
            // ⚠️ TEMPORARY: one of three places can animate a reader to the newest message, and
            // his 717 log shows one of them doing it 2.3s after every re-entry. Naming them is
            // the whole remaining question.
            self.perform(.newest(animated: true))
            }
            // ⛔ THIS BACKSTOP NEEDS THE SEQUENCE NUMBER ITS SIBLING HAS. `scrollToOffset`'s 0.5s
            // arrival check refuses when a newer move has superseded it; this one only asked whether
            // `sendAnimating` was set — and it is set again by the NEXT send. Two sends 0.3s apart and
            // the first backstop fires in the middle of the second glide, clears the flag, opens
            // `canLandLoad`, and lets a parked land through mid-flight: literally the failure the
            // sibling's own comment describes, arriving by the door that was left open.
            let backstopSeq = self.glideSeq
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.sendAnimating, backstopSeq == self.glideSeq else { return }
                self.sendAnimating = false
                self.settleFlush()
            }
        }

        // The last row(s) deleted while the reader sat at the newest (see `settleAfterNewestRemoved`).
        // ⛔ ANY ROW, NOT ONLY THE NEWEST (owner 2026-11-05: deleting the "You pinned" notice above his
        // last post jumped the chat up and left a gap over the composer). Every row under a deleted one
        // moves up the same way, so any removal while the reader sits at the newest settles the list.
        let newestWentAway = wasAtNewest && ids.count < oldSet.count
        // A live delete (one bubble or a bulk delete) fades the leaving rows and slides the rest
        // closed instead of snapping (see `captureRemovalMotion`). Only a pure removal on screen.
        let removalMotion: RemovalMotion? = (didReveal && updateReason == .live && scrollTarget == nil
            && !pagedOlder && !glide && ids.count < oldSet.count && newSet.isSubset(of: oldSet)
            && !isUserScrolling && !collectionView.isDecelerating)
            ? captureRemovalMotion(leaving: oldSet.subtracting(newSet)) : nil
        dataSource.apply(snapshot, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.layout.pendingContentOffsetAdjustment = 0   // never let the fallback channel go stale
            self.reassertLandingIfHeld()   // the first live snapshot landing on a just-restored reader
            self.scheduleStrayCellSweep("apply")
            self.reopenLog("apply done rows=\(self.currentIds.count) adjustment=\(adjustment) anchorsResolved=\(anchorsResolved) held=\(Date() < self.landingHoldUntil) y=\(String(format: "%.1f", self.collectionView.contentOffset.y))")
            self.lastStableOffset = self.collectionView.contentOffset.y
            if let target = scrollTarget {
                // The land itself passed the gate, but the completion can run later than it: if the
                // gate shut in between, the jump waits for it rather than scrolling under it.
                if self.canLandLoad { self.performScrollTarget(target) } else { self.parkScrollTarget(target) }
            } else if glide {
                startGlide()
            } else if newestWentAway {
                self.settleAfterNewestRemoved()
            } else if adjustment != 0 {
                // A new message landed while the reader is in history. The layout has already held them
                // still; this is the one net that checks it actually happened.
                self.collectionView.layoutIfNeeded()
                self.verifyAnchor(landedAnchor)
            } else if !anchorsResolved {
                // ⛔ THEIR LAST TIER, AND OURS HAD NO EQUIVALENT. When the anchor cascade cannot answer
                // at all — not one row of the before window survived the update — theirs falls through
                // `targetContentOffset(forProposedContentOffset:)` to
                // `contentOffset(forLastKnownDistanceFromBottom:)` and puts the reader back at the
                // distance they were last known to hold. Ours simply left the offset where it was and
                // the reader jumped by whatever the update moved.
                //
                // ⚠️ ONLY WHEN THE CASCADE FOUND NOTHING, never merely because the delta was zero. A
                // zero delta from a resolved anchor is a POSITIVE result — it means nothing above the
                // reader moved — and re-pinning them from a recorded distance there would fight every
                // ordinary message arrival with whatever rounding the record carries.
                self.collectionView.layoutIfNeeded()
                // owner audit 2026-10-06 chat #28: the distance only. The return-trip anchor belongs
                // to `viewDidAppear`; taking it here used it up before the return had finished.
                self.restoreRecordedDistance(useReturnAnchor: false)
            }
            if parkOwnSendForLift { self.perform(.newest(animated: true)) }
            // ⛔ THE BOTTOM ANCHOR CANNOT SEE ITS OWN ROW GROW — owner, 2026-09-26 (a reaction on the
            // last message went under the composer). When the bottom-most visible row IS the one that
            // changed size, its top does not move, the delta is zero, and the growth goes downward past
            // the bound. Invariant 2 of `restoreReaderPosition` puts a reader who was at the newest
            // message back at it; a reader further up is not touched by it.
            if scrollTarget == nil, !glide { self.restoreReaderPosition() }
            // Post-land auto-load re-check, async so it is never re-entrant inside the land: a short page
            // can leave the reader still within the load threshold. Past the throttle (owner 2026-11-08):
            // a page landing inside 0.3 s of the ask that brought it lost this re-check, and the next
            // page was never asked for. The repository still runs one fetch at a time.
            DispatchQueue.main.async { [weak self] in self?.autoLoadMoreIfNeeded(afterLand: true) }
        }
        startGlide()   // same frame as the landed row — the completion above is only the net
        if scrollTarget == nil, !glide, !parkOwnSendForLift {
            holdReaderAfterLand(ids: ids, wasAtNewest: wasAtNewest, anchor: landedAnchor,
                                adjustment: adjustment, reason: updateReason)
        }
        // When the reader sat at the newest, `settleAfterNewestRemoved` glides the offset itself;
        // sliding the neighbours as well would move them up and then back, so only the ghosts fade.
        if let removalMotion { runRemovalMotion(removalMotion, ids: ids, shiftNeighbours: !newestWentAway) }

        // Re-flow the just-inserted bubble at its FINAL cell width. UIHostingConfiguration lays a freshly
        // inserted cell's SwiftUI out at the pre-final width and does NOT re-flow it until a later update
        // â€” that's the "newest bubble wraps narrow until the next message" bug.
        if newlyNewest > 0 {
            let inserted = Array(ids.suffix(newlyNewest))
            DispatchQueue.main.async { [weak self] in self?.reflowInserted(inserted) }
        }
    }

    /// ⛔ THE READER IS PUT BACK IN THE TURN THE ROWS LAND, NOT A FRAME LATER — owner 2026-10-21.
    /// Two reports, one cause. (1) The open: the cache's rows reveal, the server's window lands a
    /// moment later and reshapes them, and nothing held the reader across it. (2) A new message
    /// reshapes the row above it (tail, gap, date pill) or the unread divider's row: rows above the
    /// anchor change height. The continuity delta already rides the layout, but UIKit does not always
    /// consult it, and the nets that check it (`verifyAnchor`, `restoreReaderPosition`) ran only in the
    /// apply's completion, after a frame could be drawn. Same rule as `refreshVisible`'s in-turn check:
    ///   · a reader at the newest stays at the newest (bottom-pinned), for every reason;
    ///   · a reader further up keeps the anchor row where it was: always for a non-live reason (the
    ///     reference app's reload keeps every visible row stationary), and for a live one whenever
    ///     something above the anchor moved.
    /// Only once UIKit holds THIS snapshot: before that its index paths and frames are the old ones,
    /// and the completion's nets do the work exactly as before. Never under a finger or a coast.
    private func holdReaderAfterLand(ids: [String], wasAtNewest: Bool, anchor: Anchor?,
                                     adjustment: CGFloat, reason: MessageListUpdateReason) {
        guard didFirstLand, !isDisappearing, !isUpdatingInsets,
              !isUserScrolling, !collectionView.isDecelerating,
              dataSource.snapshot().itemIdentifiers == ids else { return }
        if wasAtNewest {
            collectionView.layoutIfNeeded()
            layout.pendingContentOffsetAdjustment = 0   // taken now; a late batch must not add it again
            restoreReaderPosition()   // invariant 2: a reader at the newest message is AT it
            return
        }
        guard reason != .live || adjustment != 0 else { return }
        collectionView.layoutIfNeeded()
        layout.pendingContentOffsetAdjustment = 0
        verifyAnchor(anchor)
    }

    /// Land the selection flip on every visible row EXCEPT the one the context menu lifted from, so the
    /// checkboxes appear immediately instead of after the menu's dismissal. The source row is left
    /// alone — destroying it mid-flight is what stranded the blur — and is refreshed by the normal
    /// settle once the animator completes. `selectionAnimationState` deliberately stays `.willAnimate`
    /// so that later pass still runs and picks the source row up.
    private func refreshSelectionExceptMenuSource() {
        let live = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        let target = live.filter { $0 != contextMenuSourceId }
        guard !target.isEmpty else { return }
        refreshVisible(target)
    }

    private func beginSelectionAnimationWindow() {
        selectionAnimationState = .animating
        // ⛔ ONLY THE LATEST WINDOW MAY CLOSE ITSELF (2026-09-27, circles left after X). Leaving
        // selection is two flips 0.2s apart; the first flip's 0.35s timer used to fire after the second
        // flip had set `.willAnimate` and was waiting behind another gate, and put it back to `.idle`,
        // so the second flip was flushed as a plain signature diff that can miss cells.
        selectionWindowSeq &+= 1
        let seq = selectionWindowSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, seq == self.selectionWindowSeq, self.selectionAnimationState == .animating else {
                self?.settleFlush()
                return
            }
            self.selectionAnimationState = .idle
            self.settleFlush()
        }
    }
    private var selectionWindowSeq = 0

    /// owner audit 2026-10-06 chat #91: a jump that arrives before the first land waits for it in
    /// `pendingScrollTarget`, and `performFirstLandIfReady` sends it through the ordinary gate once the
    /// chat is drawn. "BOTTOM" is not held: before the land it is already answered by the land itself.
    private func holdScrollTargetForFirstLand(_ target: String) {
        guard target != "BOTTOM" else { return }
        pendingScrollTarget = target
    }

    private func performScrollTarget(_ target: String) {
        if jumpIsTheLanding(target) {
            flashLandedRow(target)
            return
        }
        // owner audit 2026-10-06 chat #50: a jump is the reader being moved on purpose, so the
        // one-shot landing re-pin must not pull them back to where the chat opened.
        awaitingInitialRepin = false
        endLandingHold()
        revealNow()   // a jump outranks the landing; nothing is left for a deferred reveal to wait for
        // Sentinel: the scroll-to-latest button and an own send while scrolled up route here.
        if target == "BOTTOM" {
            perform(.newest(animated: true))
        } else { perform(.message(target)) }
    }

    /// ⛔ A JUMP TO THE ROW THE CHAT OPENED ON IS NOT A MOVE (owner 2026-11-10, video: a quote card
    /// opened its channel on the quoted post, then a moment later the whole list slid up ~120pt).
    /// Opening at a message lands on it at once (`initialScrollId`), and ThreadView then asks for the
    /// same message again as a jump, 400 ms later, so it flashes. That jump ended the landing hold
    /// and the focus pin even when there was nothing to scroll. With the hold gone, the push's
    /// `viewDidAppear` put the reader back at the distance from the bottom recorded at the land,
    /// and the rows below had taken their real heights since (LISTGEO# land y=687 max=2099, then
    /// y=812 max=2224, dist=1412 both times): the post moved up by exactly that growth.
    /// The reference app leaves a jumped-to message where it first landed and highlights it. So
    /// does this: the landing keeps holding the row, and the jump only flashes it.
    private func jumpIsTheLanding(_ target: String) -> Bool {
        guard target != "BOTTOM", isLandingHeld,
              let landed = landedTarget?.id, landed == target,
              dataSource.indexPath(for: target) != nil else { return false }
        return true
    }

    /// The flash a jump gives its row, with no scroll and the landing left in charge.
    private func flashLandedRow(_ target: String) {
        pendingNewestJump = nil   // the reader asked for this message; a parked trip to the newest is stale
        pendingJumpHighlight = target
        if !programmaticScrollAnimating { performJumpHighlightIfNeeded() }
    }

    private func reflowInserted(_ ids: [String]) {
        // Dispatched one runloop after apply â€” squarely inside the send glide: a reconfigure plus a height
        // mutation mid-animation renders new-height content in old frames. Defer; pendingSettleHeights
        // re-measures exactly these rows when the glide ends.
        guard canLandLoad else {
            ids.forEach { pendingSettleHeights.insert($0) }
            needsRefreshOnSettle = true
            return
        }
        var snap = dataSource.snapshot()
        let present = ids.filter { snap.itemIdentifiers.contains($0) }
        guard !present.isEmpty, collectionView.bounds.width > 0 else { return }
        // ONE-SHEET RULE: reconfigure ONLY the rows whose height actually changed. Plain text lands at its
        // final wrap already (the hostWidth pin makes the first wrap the final wrap), so reconfiguring it
        // here just re-rendered the new bubble alone one beat after it appeared.
        let beforeY = frameMinY(for: currentIds)
        // Rows just inserted at the newest end — their `.loadNewer` / `.loadNewest`: bottom-biased.
        let anchors = continuityAnchors(relativeToTop: false)
        var changed: [String] = []
        for id in present {
            let h = measure(id, width: collectionView.bounds.width)
            if let old = heights[id], abs(old - h) <= 2 { continue }
            heights[id] = h
            changed.append(id)
        }
        guard !changed.isEmpty else { return }
        layout.generation += 1
        // These rows are at the bottom of the list, below anyone reading history, so the delta is
        // normally zero. Same one mechanism regardless: the delta rides the update, the net checks it.
        let afterY = frameMinY(for: currentIds)
        let landed = continuityDelta(anchors, before: beforeY, after: afterY)
        let delta = landed?.delta ?? 0
        if delta != 0 { layout.pendingContentOffsetAdjustment = delta }
        // Route-flip split, same as every other refresh path (build-542 .ips): this runs one runloop
        // after the insert, and the just-sent message is EXACTLY the row whose route flips when the
        // server ack lands inside that gap — reconfiguring it across the flip aborts the app.
        let split = splitByRouteFlip(changed)
        if !split.reconfigure.isEmpty { snap.reconfigureItems(split.reconfigure) }
        queueReload(split.reload, into: &snap)
        dataSource.apply(snap, animatingDifferences: false) { [weak self] in
            guard let self else { return }
            self.layout.pendingContentOffsetAdjustment = 0
            if delta != 0 { self.verifyAnchor(landed?.anchor) }
        }
    }

    // MARK: - First landing

    // The first open. Rows are still measured before the first frame is drawn â€” that is what stops the
    // open from shaking, and it was never the problem. What is gone is the position dance around it: the
    // old file landed at the bottom, re-landed a runloop later as a "belt-and-suspenders guard", held a
    // pendingBottomOnOpen window that suppressed half the file's other logic, and re-pinned on every layout
    // pass until it closed â€” all because the bottom was a number derived from the total height of
    // everything, so it moved whenever a measurement landed. (The list is top-down: the newest message
    // sits at `maxContentOffsetY`, not at the origin — an inverted-list leftover corrected here.) There
    // is one landing and it is exact.
    private func performFirstLandIfReady() {
        // `!holdFirstLand`: the saved row is still being paged in; `setHoldFirstLand(false)` asks again.
        guard !didFirstLand, !holdFirstLand || firstLandForcedNewest,
              collectionView.bounds.width > 0, collectionView.bounds.height > 0,
              !currentIds.isEmpty else { return }
        if firstLandForcedNewest {
            // The newest row, as a plain newest landing: no target, so nothing re-pins to one later.
            initialScrollId = nil
            initialScrollOffset = nil
            initialScrollTopInset = nil
        }
        // The landing offset depends on contentSize and both insets, so the insets must be current and
        // the layout settled BEFORE we land; the composer height and safe area can arrive after the
        // first apply.
        //
        // ⛔ AND THE CALL BELOW HAS TO ACTUALLY RUN. `updateInsets` now refuses a nested call so that
        // the outermost caller owns the pass — but this method is not an inset update, it is a
        // CONSUMER of one, and it is reached from `viewDidLayoutSubviews`, which is exactly the pass
        // `updateInsets` forces from its own first line. Landing there means landing against the
        // insets as they were BEFORE the update wrote them: short by the whole composer clearance.
        // The no-unread path happens to heal (the outer update re-pins a reader it still sees at the
        // newest); a first-unread landing does not, and neither does a landing that arrives before
        // `isViewCompletelyAppeared`. So the land waits one turn for the pass to finish rather than
        // reading half of it. Idempotent by the guard above, and the main queue guarantees the retry.
        if isUpdatingInsets {
            DispatchQueue.main.async { [weak self] in self?.performFirstLandIfReady() }
            return
        }
        // owner audit 2026-10-06 chat #54: the rows are measured BEFORE the insets, not after. The top
        // inset of a short chat is how far the rows fall short of the screen (`bottomAlignShortfall`),
        // read from the layout's content height. When the first apply came before the list had a
        // width, nothing was measured yet, so that inset was built from placeholder heights and the
        // first frame showed a wrong gap until the next layout pass. Measuring only needs the width.
        measureMissing(currentIds, width: collectionView.bounds.width, landingOnly: true)
        layout.generation += 1
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        updateInsets()
        var initId = "nil"
        if let s = initialScrollId { initId = String(s.suffix(6)) }
        var initTop = "nil"
        if let o = initialScrollOffset { initTop = String(format: "%.1f", o) }
        let rowCount = currentIds.count
        let seeded = renderedHeights.count
        layout.generation += 1
        layout.invalidateLayout()
        collectionView.layoutIfNeeded()
        didFirstLand = true
        perform(.initialPosition)
        reportViewportRows()   // the chat is open: the notes on screen start downloading now
        // The row and placement this land used, kept for every re-assert of it (`reapplyLanding`):
        // the live `initialScrollId` moves on for an unread landing, and the saved offset can be
        // re-saved mid-settle. What landed is what must be put back.
        landedTarget = (initialScrollId, initialScrollOffset)
        // ⛔ A LANDING THE BOTTOM CLAMPED IS A LANDING AT THE NEWEST (owner 2026-11-07). The row asked
        // for sat too near the end to reach its place under the bar, so the reader is at the newest
        // message, and the newest is what must be held: pinned to that row instead, every message
        // that arrived after the land (the server's window on a notification tap) stayed below the
        // screen while the pin put the reader back above it.
        if initialScrollId != nil, collectionView.contentOffset.y >= maxContentOffsetY - 0.5 {
            reopenLog("LAND clamped at the newest: held as a newest landing")
            landedTarget = (nil, nil)
        }
        landedAt = Date()
        armLandingHold()
        // ⛔ REVEAL IN THIS TURN, NOT THE NEXT ONE — his report, 2026-08-27: "it draws in front of
        // me, everything shows up after I open", worse from a notification. The measuring was never
        // the problem and still is not; the wait after it was. This used to hand `reveal` to
        // `DispatchQueue.main.async`, so the chat had finished its work and then sat invisible for
        // one more runloop turn — long enough for the push to start with an empty message area and
        // the bubbles to appear into it.
        //
        // ⚠️ THE SECOND `layoutIfNeeded` IS THE PART THAT MAKES IT SAFE, and removing it would put
        // back a worse bug than the one being fixed. `perform(.initialPosition)` writes a content
        // offset, and the cells for that offset are not dequeued until the next layout pass — the
        // async hop was what used to supply that pass. Forcing it here means the frame we uncover
        // is the LANDED one, which is the whole reason this view starts at alpha 0.
        collectionView.layoutIfNeeded()
        recordDistanceFromBottom()
        // ⛔ REMEMBER WHICH TOP INSET THIS LANDING WAS COMPUTED AGAINST. See `repinIfTopInsetArrived`.
        landedTopInset = collectionView.adjustedContentInset.top
        // owner audit 2026-10-06 chat #50: the first-unread landing re-pins too. It sits 12pt under
        // the bar measured against the inset of THIS moment, so a bar that arrives later hid the
        // unread row under it, exactly as it put a restored row a bar-height low. Its row is the one
        // landed now: `initialScrollId` for an unread landing is recomputed from the message count on
        // every pass and moves on with each arrival, so the re-pin must not follow it.
        awaitingInitialRepin = landedTarget?.id != nil
        landedUnreadId = landedTarget?.id != nil && initialScrollOffset == nil ? initialScrollId : nil
        // The unread (or focus) row stays the anchor until the reader moves — see `pinUnreadLanding`.
        // A restored position keeps the timed hold only, and the newest needs neither.
        pinUnreadLanding = landedUnreadId != nil
        unreadPinLogs = 0
        strayCellLogs = 0
        rowHeightLogs = 0
        // The rows after the open has settled, and again once the late heights are in (ROWH#).
        for delay in [1.5, 4.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.scheduleStrayCellSweep("settle")
            }
        }
        let openNumber = (Self.opensThisRun[cid] ?? 0) + 1
        Self.opensThisRun[cid] = openNumber
        reopenLog("LAND open#\(openNumber) of this chat this run, rows=\(rowCount) seededHeights=\(seeded) estimated=\(estimatedIds.count) pagedHold=\(firstLandWasHeld) liveSettled=\(liveWindowSettled) id=\(initId) offset=\(initTop) savedTop=\(initialScrollTopInset.map { String(format: "%.1f", $0) } ?? "nil") top=\(String(format: "%.1f", collectionView.adjustedContentInset.top)) bottom=\(String(format: "%.1f", collectionView.adjustedContentInset.bottom)) y=\(String(format: "%.1f", collectionView.contentOffset.y)) appeared=\(isViewCompletelyAppeared)")
        revealWhenLandingIsFinal()
        geoLogs = 0
        jumpLogs = 0
        lastJumpLogY = collectionView.contentOffset.y
        DiagLog.add("LAND# cid=\(cid.suffix(5)) rows=\(rowCount) id=\(initId) offset=\(initTop) held=\(firstLandWasHeld) clampedNewest=\((landedTarget?.id ?? nil) == nil && initialScrollId != nil) unreadPin=\(pinUnreadLanding) y=\(Int(collectionView.contentOffset.y)) max=\(Int(maxContentOffsetY))")
        logGeometry("land")
        for delay in [0.6, 2.0, 5.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.logGeometry("settle\(delay)") }
        }
        // owner audit 2026-10-06 chat #91: a jump that arrived before the land goes now, through the
        // same gate and retry every parked jump uses. It outranks the landing, so no re-pin after it.
        if let target = pendingScrollTarget {
            pendingScrollTarget = nil
            // A jump to the very row this land just put on screen only flashes it, and the landing
            // keeps holding it (see `jumpIsTheLanding`).
            if jumpIsTheLanding(target) {
                flashLandedRow(target)
            } else {
                awaitingInitialRepin = false
                endLandingHold()
                revealNow()   // no re-pin is coming; a deferred reveal must not wait for one
                parkScrollTarget(target)
            }
        }
        // The guessed rows, once the push has finished sliding (about 0.35s), so the slide is not
        // sharing its frames with them. See `settleEstimatedHeights`.
        if !estimatedIds.isEmpty, !settlingEstimates {
            settlingEstimates = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.settleEstimatedHeights() }
        }
    }

    /// ⛔ THE NAV BAR'S INSET ARRIVES AFTER THE LANDING, AND THE LANDING IS WRONG BY EXACTLY IT.
    ///
    /// From his log, build 717, on every restored re-entry:
    ///
    ///     FIRSTLAND begin ... top=0.0      ← the land is computed with a top inset of ZERO
    ///     LAND restore  ... -> y=6456.7
    ///     REVEAL        ... top=101.0      ← 11ms later the bar's 101pt lands
    ///     MOVE 6456.7 -> 6355.7            ← the content shifts by exactly -101
    ///     MOVE 6355.7 -> 6456.7            ← and half a second later it is shoved back
    ///
    /// The reading position was SAVED against a 101pt inset (`reportReadingPosition` measures
    /// `attr.frame.minY - (contentOffset.y + adjustedContentInset.top)`) and RESTORED against a
    /// zero one, so the row lands a nav bar too low and the two corrections either side of it are
    /// what he sees as the jump.
    ///
    /// `performFirstLandIfReady` already waits for `updateInsets`, and that was not enough: the
    /// top inset is not ours to write. It comes from the navigation controller's safe area, which
    /// propagates on its own schedule — after the first layout pass, inside the push.
    ///
    /// So the landing is re-applied ONCE, when that inset actually arrives. Not a correction on a
    /// timer and not a clamp: the same `perform(.initialPosition)` with the same stored row and
    /// offset, now measured against the geometry it was saved in.
    ///
    /// ⚠️ ONCE, AND NEVER AFTER A FINGER. `awaitingInitialRepin` is cleared by the first drag, so
    /// a reader who has started scrolling can never be pulled back to where they opened.
    private func repinIfTopInsetArrived() {
        guard didFirstLand, awaitingInitialRepin, !isDisappearing,
              !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating,
              let landed = landedTopInset else { return }
        let top = collectionView.adjustedContentInset.top
        guard abs(top - landed) > 0.5 else { return }
        awaitingInitialRepin = false
        reopenLog("REPIN top inset \(String(format: "%.1f", landed)) -> \(String(format: "%.1f", top))")
        landedTopInset = top
        // owner audit 2026-10-06 chat #50: an unread landing re-pins the row it LANDED on, not the
        // live id, which may have moved on with a message that arrived since (`landedTarget`).
        reapplyLanding()
        armLandingHold()   // the bar arriving is the first settle, not the last; see the hold
        revealNow()   // the restored row is in its final place: this is the first frame worth showing
    }

    /// ⛔ THE LANDING HOLD — owner, 2026-10-07, fourth report of the reopen jump, after the bar's
    /// re-pin and the deferred reveal had not cured it. After the first land the chat is still
    /// settling for about a second: the composer's clearance arrives and the reader is moved by its
    /// change (the keyboard rule in `updateInsets`), guessed rows take their real heights
    /// (`settleEstimatedHeights`), the first live snapshot applies. Each of those is right for a
    /// reader who has been in the chat a while, and each is wrong for a reader who has just been put
    /// on a saved row: it pushes that row off its place by a few points, which is the small jump he
    /// sees on every reopen and the reason the position was "not restored correctly". For 1.2s after
    /// a land, and only until the first finger or jump, each of them puts the landed row back instead.
    private var landingHoldUntil = Date.distantPast
    /// What the first land placed: the row id and its offset below the top (nil offset = the
    /// first-unread or newest placement). `reapplyLanding` lands on this, never on the live tiers.
    private var landedTarget: (id: String?, offset: CGFloat?)?
    /// ⛔ 1.2s ONCE THE SERVER HAS ANSWERED, UP TO 3s WHILE IT HAS NOT — owner, 2026-10-07: the jump
    /// happens "only the first time I open the chat after opening the app; after that it is fine".
    /// A fixed 1.2s covers a warm reopen, where the live window comes from a warm database within a
    /// few hundred ms. The first open of a run (or the first after the app was in the background) seeds
    /// from the disk file or a cache cut to 60 rows and waits on a cold database and a reconnecting
    /// listener, so the window and the settles it triggers can land AFTER a fixed hold has lapsed and
    /// move the reader with nothing putting them back. The `[REOPEN]` log lines confirm or refute this
    /// on the next device run. `setLiveWindowSettled` cuts this back to 1.2s
    /// the moment the server window arrives, so a warm open is held exactly as long as before.
    private func armLandingHold() {
        landingHoldUntil = Date().addingTimeInterval(liveWindowSettled ? 1.2 : 3.0)
        reopenLog("hold armed for \(liveWindowSettled ? 1200 : 3000)ms (liveSettled=\(liveWindowSettled))")
    }
    private func endLandingHold() {
        landingHoldUntil = .distantPast
        pinUnreadLanding = false
    }

    /// ⛔ AN UNREAD LANDING IS HELD UNTIL THE READER MOVES, NOT FOR 1.2s — owner 2026-10-23, build
    /// 1012, group "Juni": the chat opens on the "Unread Messages" divider, and a second or two later
    /// the whole list jumps up and the last message ends under the composer. Only chats with unread.
    ///
    /// The timed hold above ends 1.2s after the land (0.4s after the server window). Every mover
    /// after that is bottom-biased: `adoptHeight` (a row's real rendered height arriving — new
    /// unread rows have never been rendered, so voice notes, names and avatars report theirs late),
    /// `remeasureOffscreenChanged`, `settleEstimatedHeights`, and the composer-clearance lockstep in
    /// `updateInsets`. A bottom-biased anchor holds the row at the BOTTOM edge of the viewport —
    /// the one behind the composer — still, so every row above it that grows pushes the whole list
    /// up past the divider. For a reader at the newest that is right; for a reader the open put on
    /// the first unread row it is the jump. And the unread landing was not even preferred inside
    /// the timed hold: `continuityAnchors` put the landed row first only for a restored position.
    ///
    /// The reference app lands the unread indicator with top alignment, and its row heights do not
    /// change after the first layout, so nothing can move that row until the reader does. Ours do
    /// change, so the rule is written out: from an unread (or focus) landing until the reader's first
    /// drag, a jump, a glide or the keyboard coming up, the landed row is the continuity anchor for
    /// every in-place change and every pass that would move the reader re-lands it instead
    /// (`reassertLandingIfHeld`). A landed row that has left the window ends the pin rather than
    /// sending the reader to the bottom.
    private var pinUnreadLanding = false
    /// How many times a pin re-land moved the reader after the timed hold, this open (DiagLog cap).
    private var unreadPinLogs = 0
    /// The timed hold or the unread pin.
    private var isLandingHeld: Bool {
        didFirstLand && (Date() < landingHoldUntil || pinUnreadLanding)
    }

    /// Inside the hold and with nobody moving the list: land again, on the same row. False otherwise,
    /// so the caller does its ordinary work.
    @discardableResult
    private func reassertLandingIfHeld(caller: String = #function) -> Bool {
        guard isLandingHeld, !isDisappearing,
              !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating,
              !sendAnimating, !programmaticScrollAnimating else { return false }
        let timed = Date() < landingHoldUntil
        // Past the timed hold, only the pin is holding. Its row trimmed out of the window would make
        // `perform(.initialPosition)` fall through to the newest: end the pin and do the ordinary work.
        if !timed, let id = landedTarget?.id, dataSource.indexPath(for: id) == nil {
            pinUnreadLanding = false
            return false
        }
        let before = collectionView.contentOffset.y
        // ⛔ NEVER INSIDE SOMEONE ELSE'S ANIMATION (owner 2026-10-23, build 1017: under "Unread
        // Messages" the second bubble rode over the first and the first's Role tag hung up on the
        // divider). This re-land runs from `updateInsets` and other passes that can sit inside the
        // keyboard's or an inset change's animation block. Moving the list there lays out and dequeues
        // rows INSIDE that block, so their new sub-frames animate from stale ones: a tag slides in from
        // where another plan put it, a row starts where its neighbour's old height ended. The landing is
        // a correction, not a motion: done with animations off and laid out on the spot.
        UIView.performWithoutAnimation {
            reapplyLanding()
            collectionView.layoutIfNeeded()
        }
        let after = collectionView.contentOffset.y
        if abs(after - before) > 0.5 {
            reopenLog("hold re-landed from \(caller): y \(String(format: "%.1f", before)) -> \(String(format: "%.1f", after))")
            // Evidence for the next device run: which mover the pin caught after the timed hold.
            if !timed, unreadPinLogs < 5 {
                unreadPinLogs += 1
                DiagLog.add("UNREADPIN# relanded from \(caller) dy=\(Int(after - before)) t=\(Int(Date().timeIntervalSince(landedAt) * 1000))ms")
            }
            scheduleStrayCellSweep(caller)
        }
        return true
    }

    /// ⛔ A CELL THE LIST NO LONGER OWNS MUST NOT STAY ON SCREEN — owner 2026-10-23, build 1014, 1:1
    /// chat opened on unread: right under the "Unread Messages" divider the first unread bubble was
    /// drawn over a second, narrower bubble 12pt higher, a cell left behind at an old frame. Every
    /// cell UIKit is displaying is in `visibleCells`; a cell still in the list's view tree, not
    /// hidden, inside the viewport and NOT among them (or one showing a row whose live cell is
    /// another) is a stray, and nothing will ever lay it out or recycle it. It is hidden here (UIKit
    /// un-hides a cell when it hands it out again) and named in the DiagLog, so the next device run
    /// says which row it carried, where it sat against the live cell, and which pass ran before it.
    private var strayCellSweepQueued = false
    private var strayCellLogs = 0

    /// ⚠️ DIAGNOSTIC (owner 2026-11-09, VE3: channel opens blank, posts show only while the keyboard
    /// is up). One line of the list's whole geometry, so the next device run says WHERE the rows sit
    /// when the screen is empty: offset against both bounds, insets, content height, header card,
    /// visible and hidden cells, the topmost cell in view coordinates. Capped per open.
    private var geoLogs = 0
    private var jumpLogs = 0
    private var lastJumpLogY: CGFloat = 0

    // ⚠️ DIAGNOSTIC, test builds only (owner 2026-11-11, build 1149: "channel scroll up and down is
    // lag"). A scroll tick that comes more than 25 ms after the last one while the list is moving is
    // a dropped frame; the line says what the main thread configured in between, so the next device
    // run tells a slow row from a GPU-bound frame (gap with no configure work). Capped per open.
    private static let scrollDiag = DiagUpload.allowed
    private var scrollLogs = 0
    private var lastScrollTickAt: CFTimeInterval = 0
    private var scrollCfgCount = 0
    private var scrollCfgSecs: CFTimeInterval = 0
    private var scrollCfgSlowest: (kind: String, secs: CFTimeInterval) = ("-", 0)

    private func noteScrollConfigure(_ m: MessageRowModel, since start: CFTimeInterval) {
        let dt = CACurrentMediaTime() - start
        scrollCfgCount += 1
        scrollCfgSecs += dt
        guard dt > scrollCfgSlowest.secs else { return }
        var kind = "other"
        if case .bubble(let row) = m.content {
            switch row.body {
            case .album: kind = "album"
            case .media: kind = "media"
            case .text: kind = "text"
            default: kind = "bubble"
            }
        }
        scrollCfgSlowest = (kind, dt)
    }

    private func noteScrollTick(_ scrollView: UIScrollView) {
        let now = CACurrentMediaTime()
        defer {
            lastScrollTickAt = now
            scrollCfgCount = 0; scrollCfgSecs = 0; scrollCfgSlowest = ("-", 0)
        }
        let moving = scrollView.isDragging || scrollView.isDecelerating
        let gap = now - lastScrollTickAt
        guard moving, scrollLogs < 40, gap > 0.025, gap < 0.5 else { return }
        scrollLogs += 1
        func ms(_ t: CFTimeInterval) -> Int { Int((t * 1000).rounded()) }
        DiagLog.add("SCROLL# cid=\(cid.suffix(5)) gap=\(ms(gap))ms cfg=\(scrollCfgCount)/\(ms(scrollCfgSecs))ms slowest=\(scrollCfgSlowest.kind):\(ms(scrollCfgSlowest.secs))ms vis=\(collectionView.visibleCells.count) decel=\(scrollView.isDecelerating) v=\(Int(scrollView.panGestureRecognizer.velocity(in: scrollView).y))")
    }
    private func logGeometry(_ why: String) {
        guard isViewLoaded, geoLogs < 24 else { return }
        geoLogs += 1
        let cv = collectionView!
        let cells = cv.visibleCells
        let shown = cells.filter { !$0.isHidden && $0.alpha > 0.01 && $0.contentView.alpha > 0.01 }
        let inView = shown.filter { $0.frame.intersects(cv.bounds) }
        let firstY = inView.map { view.convert($0.frame, from: cv).minY }.min().map { "\(Int($0))" } ?? "none"
        let lastY = inView.map { view.convert($0.frame, from: cv).maxY }.max().map { "\(Int($0))" } ?? "none"
        let hdr = historyHeaderHost.map { "\(Int(layout.headerHeight))a\(String(format: "%.1f", $0.view.alpha))y\(Int(view.convert($0.view.frame, from: cv).minY))" } ?? "no"
        DiagLog.add("LISTGEO# \(why) cid=\(cid.suffix(5)) rows=\(currentIds.count) y=\(Int(cv.contentOffset.y)) min=\(Int(minContentOffsetY)) max=\(Int(maxContentOffsetY)) inTop=\(Int(cv.adjustedContentInset.top)) inBot=\(Int(cv.adjustedContentInset.bottom)) layH=\(Int(safeContentHeight)) cvH=\(Int(cv.contentSize.height)) bH=\(Int(cv.bounds.height)) safeB=\(Int(cv.safeAreaInsets.bottom)) kb=\(Int(keyboardOverlap)) alpha=\(String(format: "%.1f", cv.alpha)) rev=\(didReveal) land=\(didFirstLand) hold=\(holdFirstLand) cells=\(cells.count)/\(shown.count)/\(inView.count) first=\(firstY) last=\(lastY) hdr=\(hdr) dist=\(lastKnownDistanceFromBottom.map { "\(Int($0))" } ?? "nil")")
    }
    private func scheduleStrayCellSweep(_ caller: String) {
        guard !strayCellSweepQueued else { return }
        strayCellSweepQueued = true
        // After the pass that moved the list has finished laying out, never inside it.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.strayCellSweepQueued = false
            self.sweepStrayCells(caller)
        }
    }
    /// ⛔ A ROW'S FRAME IS ITS PLAN'S HEIGHT — owner 2026-10-23, build 1017, group "Juni" opened on
    /// unread: the next bubble rode half over the first unread one, and that row's Role tag floated
    /// on the divider line. A live cell whose frame (the layout's `heights`) is not the height of the
    /// plan its row view was drawn from overflows into the next row, or leaves a gap. ROWH# names
    /// the row, both numbers, the cached one and whether it is the pinned unread row; the cached
    /// height is then corrected through `adoptHeight`, the one path that changes a row's height and
    /// holds the reader. ROWGEO# names any part of the row drawn off its own plan.
    private var rowHeightLogs = 0
    private func checkRowHeight(_ cell: MessageRowCell, caller: String) {
        guard let id = cell.rowId, let planH = cell.planHeight else { return }
        let frameH = cell.frame.height
        let cached = heights[id]
        let landed = landedTarget?.id == id
        if abs(frameH - planH) > 0.5 || abs((cached ?? planH) - planH) > 0.5 {
            if rowHeightLogs < 8 {
                rowHeightLogs += 1
                DiagLog.add("ROWH# row=\(id.suffix(5)) plan=\(Int(planH)) frame=\(Int(frameH)) cached=\(cached.map { "\(Int($0))" } ?? "nil") landed=\(landed) pinned=\(pinUnreadLanding) after=\(caller) t=\(Int(Date().timeIntervalSince(landedAt) * 1000))ms")
            }
            if let cached, abs(cached - planH) > 0.5 { adoptHeight(planH, for: id) }
        }
        if let drift = cell.planDrift(), rowHeightLogs < 8 {
            rowHeightLogs += 1
            DiagLog.add("ROWGEO# row=\(id.suffix(5)) \(drift) landed=\(landed) pinned=\(pinUnreadLanding) after=\(caller)")
        }
    }

    private func sweepStrayCells(_ caller: String) {
        guard isViewLoaded, !isDisappearing, collectionView.window != nil else { return }
        collectionView.layoutIfNeeded()
        let visible = Set(collectionView.visibleCells.map(ObjectIdentifier.init))
        let viewport = collectionView.bounds
        for case let cell as MessageRowCell in collectionView.subviews
        where !cell.isHidden && cell.alpha > 0.01 && cell.frame.intersects(viewport) {
            let liveCell = cell.rowId
                .flatMap { dataSource.indexPath(for: $0) }
                .flatMap { collectionView.cellForItem(at: $0) }
            let owned = visible.contains(ObjectIdentifier(cell))
            if owned, liveCell === cell { checkRowHeight(cell, caller: caller); continue }
            guard !owned || (liveCell != nil && liveCell !== cell) else { continue }
            cell.isHidden = true
            if strayCellLogs < 5 {
                strayCellLogs += 1
                let dy = liveCell.map { "\(Int(cell.frame.minY - $0.frame.minY))" } ?? "none"
                DiagLog.add("ROWDUP# stray cell hidden after \(caller) row=\(cell.rowId.map { String($0.suffix(5)) } ?? "nil") owned=\(owned) dyToLive=\(dy) pinned=\(pinUnreadLanding) held=\(Date() < landingHoldUntil) t=\(Int(Date().timeIntervalSince(landedAt) * 1000))ms")
            }
        }
    }
    /// The same `perform(.initialPosition)` the first land used, on the row and offset it landed with.
    private func reapplyLanding() {
        let liveId = initialScrollId, liveOffset = initialScrollOffset
        if let target = landedTarget {
            initialScrollId = target.id
            initialScrollOffset = target.offset
        }
        perform(.initialPosition)
        initialScrollId = liveId
        initialScrollOffset = liveOffset
        recordDistanceFromBottom()
    }
    /// The row an unread (or focus) landing put the reader on, for its one re-pin. Nil for a restored
    /// landing, which re-pins against the live id and offset exactly as before.
    private var landedUnreadId: String?

    /// ⛔ A RESTORED LANDING IS NOT SHOWN UNTIL IT IS FINAL — owner, 2026-10-07: "the chat makes a
    /// small jumping movement" on every reopen. `repinIfTopInsetArrived` already puts the row right
    /// once the bar's inset lands, but it ran AFTER `reveal`, so the reader watched the row land a
    /// bar-height off and get pulled into place. The saved position remembers the inset it was
    /// measured against (`initialScrollTopInset`); when the inset at the land differs from it, the
    /// reveal waits for the re-pin (a few milliseconds, inside the push), with a short backstop so a
    /// chat can never stay blank. Every other landing reveals in this turn, exactly as before (his
    /// 2026-08-27 rule: nothing may wait a runloop turn for no reason).
    private var revealAwaitingInset = false
    private func revealWhenLandingIsFinal() {
        if let saved = initialScrollTopInset, initialScrollOffset != nil, awaitingInitialRepin,
           abs(collectionView.adjustedContentInset.top - saved) > 0.5 {
            revealAwaitingInset = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.revealNow() }
            return
        }
        reveal()
    }
    /// The deferred reveal's one exit: the re-pin, the backstop, or anything that cancels the re-pin.
    private func revealNow() {
        guard revealAwaitingInset else { return }
        revealAwaitingInset = false
        reveal()
    }

    private func reveal() {
        guard !didReveal, collectionView.bounds.height > 0 else { return }
        didReveal = true
        collectionView.alpha = 1
        if !currentIds.isEmpty { PerfTrace.mark("chat_open_first_rows") }   // owner 2026-10-21 timing log
        // The list may reveal an empty state before the first rows arrive.
        if let start = revealStart {
            let phase = currentIds.isEmpty ? "empty" : "rows"
            PerfTrace.span("chat_controller_to_reveal_" + phase, ms: Int((CACurrentMediaTime() - start) * 1000))
            revealStart = nil
        }
        let power = ProcessInfo.processInfo
        layout.overdrawScreens = power.isLowPowerModeEnabled || power.thermalState == .serious || power.thermalState == .critical ? 0.5 : 1
        DispatchQueue.main.async { [weak self] in self?.layout.invalidateLayout() }
    }

    // Empty on first layout (cold decrypt in flight): reveal WITH content if it lands within ~0.6s (via
    // the normal open path), else reveal the empty state so the composer still shows.
    //
    // ⛔ ROWS THAT ARRIVED BUT HAVE NOT LANDED ARE NOT SHOWN (owner video IMG_1636, 2026-11-09: a chat
    // opened on its OLDEST rows, perfectly still, for 1.1 s, then snapped to the newest). This timer
    // was armed while the list was empty; by the time it fired the rows were there but the land had
    // not run, so revealing showed the window's top at the unlanded offset. Now: rows present and not
    // landed means try the land and wait for it (checked every 0.1 s); the empty state is revealed only
    // for a list that really is empty, and a land that never comes is revealed at 2 s so the screen
    // never stays blank.
    private func scheduleEmptyReveal() {
        guard !scheduledEmptyReveal else { return }
        scheduledEmptyReveal = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.emptyRevealTick(waited: 0.6) }
    }

    private func emptyRevealTick(waited: Double) {
        guard !didReveal else { return }
        if !currentIds.isEmpty, !didFirstLand {
            performFirstLandIfReady()
            if !didFirstLand {
                if waited == 0.6 { DiagLog.add("REVEALWAIT# cid=\(cid.suffix(5)) rows=\(currentIds.count) hold=\(holdFirstLand) insets=\(isUpdatingInsets) w=\(Int(collectionView.bounds.width))") }
                if waited < 2.0 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.emptyRevealTick(waited: waited + 0.1) }
                    return
                }
                // 1:1 and groups: unchanged (reveal unlanded; the held unread / notification target
                // still lands when its page arrives).
                guard isChannel else {
                    DiagLog.add("REVEALWAIT# cid=\(cid.suffix(5)) gave up at 2 s, revealing unlanded")
                    reveal()
                    return
                }
                // ⛔ CHANNELS NEVER REVEAL UNLANDED (owner video 2026-11-30: a channel's posts showed at
                // the window's top, older rows, then jumped to the newest 0.3 s later). Giving up on
                // the held land means landing at the newest row now, once, and revealing that.
                DiagLog.add("REVEALWAIT# cid=\(cid.suffix(5)) gave up at 2 s, landing at the newest")
                firstLandForcedNewest = true
                performFirstLandIfReady()
                // An inset pass in flight defers the land one turn (it reveals on its own path);
                // look again shortly rather than reveal unlanded.
                if !didFirstLand, isUpdatingInsets {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.emptyRevealTick(waited: waited + 0.1) }
                    return
                }
            }
        }
        guard !didReveal else { return }   // the land above reveals on its own path
        reveal()
    }

    // MARK: - Geometry helpers

    // Index paths of cells actually INSIDE the viewport, in layout order: `.first` is the topmost row on
    // screen (nearest the origin) and `.last` the lowest. The layout keeps an
    // extra viewport of cells alive on each side for the pre-render, so indexPathsForVisibleItems includes
    // off-screen rows; anchors and the date pill must never pick one of those.
    private func viewportIndexPaths() -> [IndexPath] {
        collectionView.indexPathsForVisibleItems
            .filter { ip in
                guard let f = collectionView.layoutAttributesForItem(at: ip)?.frame else { return false }
                return f.maxY > collectionView.bounds.minY && f.minY < collectionView.bounds.maxY
            }
            .sorted()
    }

    /// How far a thread falls short of filling the room between the bars, or zero once it fills it.
    ///
    /// Carried as extra TOP inset by `updateInsets`, which is what makes a short conversation hang
    /// from the composer the way every messenger draws it, instead of sitting under the header with
    /// the screen empty below. The room is measured against the bottom CLEARANCE (keyboard band, bar,
    /// gap), so with the keyboard up it shrinks by exactly what the keys took and the shortfall
    /// shrinks with it — the same arithmetic in both keyboard states rather than a special case.
    /// The visible message viewport in window coordinates, for the media flights' clipping view,
    /// measured from what actually covers the list right now: the header above, the composer below.
    /// The old rect was `adjustedContentInset` saved on the last layout pass, which carried two
    /// errors: a stale keyboard clearance cut the landing photo in half, and the top inset's
    /// bottom-align padding (a short chat) moved the top edge down into open space.
    func liveMediaClip() -> CGRect? {
        guard view.window != nil else { return nil }
        let winFrame = view.convert(view.bounds, to: nil)
        let top = winFrame.minY + collectionView.safeAreaInsets.top + topOverlayHeight
        var bottom = winFrame.maxY - collectionView.adjustedContentInset.bottom
        if let bar = composerBar, !bar.isHidden, bottomBarContainer.frame.height > 1 {
            bottom = bottomBarContainer.convert(bottomBarContainer.bounds, to: nil).minY
        }
        let rect = CGRect(x: winFrame.minX, y: top, width: winFrame.width, height: max(0, bottom - top))
        DiagLog.add("IMGCLIP# top \(Int(top)) bottom \(Int(bottom)) win \(Int(winFrame.height)) kb \(Int(keyboardOverlap))")
        return rect
    }

    private func bottomAlignShortfall(bottomClearance: CGFloat) -> CGFloat {
        let safe = collectionView.safeAreaInsets
        let room = collectionView.bounds.height - (safe.top + topOverlayHeight) - bottomClearance
        guard room > 0 else { return 0 }
        // The layout's height, not the scroll view's — see `safeContentHeight`. This one is read on
        // the first land, before the scroll view has adopted anything, where the difference is a
        // whole conversation's worth of rows.
        return max(0, room - safeContentHeight)
    }

    /// ⛔ THE LAYOUT'S CONTENT HEIGHT, NEVER THE SCROLL VIEW'S. The reference app carries this as its
    /// own property and its comment says exactly why: *"Don't use collectionView.contentSize.height
    /// as the collection view's content size might not be set yet."* This list invalidates the layout
    /// constantly — a row adopting its rendered height, a route repair, a page of history, the
    /// composer resizing — and each of those bumps `layout.generation` and re-stacks the frames. For
    /// the window between the invalidation and the scroll view adopting the new size,
    /// `collectionView.contentSize` is the PREVIOUS answer while the layout already holds the current
    /// one, so every bound computed from it belongs to a moment that has passed. That is a bound the
    /// keyboard's own pass can land on: "was I at the bottom" takes the wrong branch, and the
    /// lockstep clamp measures against a limit that can be a screenful out.
    private var safeContentHeight: CGFloat {
        collectionView.collectionViewLayout.collectionViewContentSize.height
    }
    private var minContentOffsetY: CGFloat { -collectionView.adjustedContentInset.top }
    private var maxContentOffsetY: CGFloat {
        max(minContentOffsetY,
            safeContentHeight + collectionView.adjustedContentInset.bottom - collectionView.bounds.height)
    }
    private func clampOffset(_ y: CGFloat) -> CGFloat { min(max(minContentOffsetY, y), maxContentOffsetY) }

    /// AT THE NEWEST MESSAGE: within this of the bottom of the content. The reference app's number,
    /// and theirs is one constant used by one predicate — so this is the only place it is written.
    /// `updateInsets` asks the same question of the LIVE offset with the same tolerance.
    private static let atNewestTolerance: CGFloat = 5
    // This reads contentSize, so it is only asked with the layout settled; see the file comment.
    private var isAtNewest: Bool { collectionView.contentOffset.y >= maxContentOffsetY - Self.atNewestTolerance }

    /// ⛔ ONE BOTTOM MODEL, FOR THE WHOLE LIFE OF THE CHAT VIEW. This replaces the two nets that used
    /// to sit here — `clampToNewestIfBeyond` and `keepNewestUntilFirstScroll` — and the owner's
    /// 2026-08-27 report is exactly what having two of them cost.
    ///
    /// WHAT WAS WRONG. The pair divided the job by TIME rather than by MEANING:
    ///   · `keepNewestUntilFirstScroll` corrected BOTH directions (over and short) but switched
    ///     itself off permanently at the reader's first finger drag (`readerHasScrolled`, set once
    ///     and reset nowhere).
    ///   · `clampToNewestIfBeyond` never expired but was ONE-SIDED: it tested `offset > bound` only,
    ///     so it pulled back an overshoot and did nothing at all for a shortfall.
    /// So a freshly opened chat was held exactly at the newest message on every layout pass — which
    /// is why "open, keyboard up, keyboard down" was always correct — and a chat that had been
    /// scrolled had no defence left against being left SHORT of the bound. Scrolling is precisely
    /// what produces a shortfall: a row rendering for the first time adopts a height its prediction
    /// missed, and the correction for that is measured against an anchor row that did not move, so
    /// the delta is zero while the content grows taller underneath. From there `updateInsets` reads
    /// "was I at the bottom" as FALSE, takes the lockstep branch, and carries the gap faithfully
    /// through every keyboard open and close — the bubbles behind the composer he photographed.
    ///
    /// THE MODEL NOW, which is the reference app's. There is no "fresh chat" case and no first-drag
    /// cliff. Two invariants, both true for the entire lifetime of the view:
    ///   1. NO READER IS EVER BEYOND THE NEWEST MESSAGE. Past the bound is the bounce region; at
    ///      rest it is never legitimate for anybody, so it is corrected for everybody.
    ///   2. A READER WHO IS AT THE NEWEST MESSAGE IS AT IT, not near it. If their recorded place is
    ///      the newest, the bound is where they belong however the geometry moved to get here.
    /// A reader who has chosen a place further up is not touched by either: holding them still while
    /// content changes around them is the anchor system's job (`continuityAnchors`), and this method
    /// deliberately has no opinion about them.
    ///
    /// ⚠️ THE WRAPPER IS CONDITIONAL, and both of the old pair's positions were wrong. This runs from
    /// `viewDidLayoutSubviews`, which runs inside WHATEVER animation happens to be on the stack. Inside
    /// the keyboard's block the write should be bare, so it rides the keys instead of snapping while
    /// the bar glides — that is what the always-wrapped one got wrong. But the stack also holds the
    /// reply banner's dismissal, a composer growing a line, the selection toolbar and cell
    /// reconfigures, and a bare write inside any of those animates the offset on a curve that has
    /// nothing to do with the reader — which is what the always-bare one got wrong. `keyboardBlockUntil`
    /// is precisely the window in which the keys are moving, so it decides.
    /// ⛔ THE LIST COMES DOWN WHEN ITS LAST ROWS GO (owner 2026-11-01, two screenshots: an empty gap
    /// over the bar after deleting). A short chat sits at the bottom on a top inset that only
    /// `updateInsets` writes, and a delete moves nothing that calls it, so the gap stayed; a long chat
    /// snapped. One glide closes it either way.
    private func settleAfterNewestRemoved() {
        collectionView.layoutIfNeeded()
        UIView.animate(withDuration: 0.25, delay: 0,
                       options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
            self.updateInsets()
            let bound = self.maxContentOffsetY
            self.collectionView.contentOffset = CGPoint(x: 0, y: bound)
            self.lastStableOffset = bound
        }
    }

    /// What a live delete needs from the list as it stood BEFORE the rows left: where each visible
    /// row sat (content coordinates) and a still copy of every leaving row that was on screen.
    private struct RemovalMotion {
        let offsetY: CGFloat
        let minY: [String: CGFloat]
        let ghosts: [UIView]
    }

    /// ⛔ A DELETED BUBBLE LEAVES, IT DOES NOT VANISH (owner 2026-11-21, animation pass). The
    /// reference app fades a removed bubble out while shrinking it (0.15 s) and moves the rows
    /// around it into the gap on the list's own curve. Here the snapshot still lands in one pass
    /// without animation (every offset rule below depends on that); a still copy of each leaving row
    /// is laid where it was and faded out, and the rows that moved are slid from their old place.
    /// Nil when no leaving row is on screen (a window trim) or too many are (a window swap).
    private func captureRemovalMotion(leaving: Set<String>) -> RemovalMotion? {
        var minY: [String: CGFloat] = [:]
        var leavingCells: [UICollectionViewCell] = []
        for ip in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: ip),
                  let cell = collectionView.cellForItem(at: ip) else { continue }
            if leaving.contains(id) { leavingCells.append(cell) } else { minY[id] = cell.frame.minY }
        }
        guard !leavingCells.isEmpty, leavingCells.count <= 12, !minY.isEmpty else { return nil }
        // A copy of protected content comes out blank in a restricted chat, so there the rows
        // only slide closed.
        let ghosts: [UIView] = captureOn ? [] : leavingCells.compactMap { (cell: UICollectionViewCell) -> UIView? in
            guard let ghost = cell.snapshotView(afterScreenUpdates: false) else { return nil }
            ghost.frame = cell.frame
            ghost.isUserInteractionEnabled = false
            return ghost
        }
        return RemovalMotion(offsetY: collectionView.contentOffset.y, minY: minY, ghosts: ghosts)
    }

    private func runRemovalMotion(_ m: RemovalMotion, ids: [String], shiftNeighbours: Bool = true) {
        // Only once UIKit holds THIS snapshot: before that the cells are still the old ones.
        guard dataSource.snapshot().itemIdentifiers == ids else { return }
        collectionView.layoutIfNeeded()
        let offset = collectionView.contentOffset.y
        let reduce = UIAccessibility.isReduceMotionEnabled
        // The rows that moved, from where they were drawn to where they are now. A row that was off
        // screen before takes the shift of its nearest neighbour that was not.
        if !reduce, shiftNeighbours {
            let cells = collectionView.visibleCells.sorted { $0.frame.minY < $1.frame.minY }
            var shifts: [CGFloat?] = cells.map { (cell: UICollectionViewCell) -> CGFloat? in
                guard let ip = collectionView.indexPath(for: cell),
                      let id = dataSource.itemIdentifier(for: ip),
                      let wasY = m.minY[id] else { return nil }
                return (wasY - m.offsetY) - (cell.frame.minY - offset)
            }
            for i in shifts.indices where shifts[i] == nil {
                let before = shifts[..<i].lastIndex { $0 != nil }.flatMap { shifts[$0] }
                let after = shifts[(i + 1)...].first { $0 != nil } ?? nil
                shifts[i] = before ?? after
            }
            for (cell, shift) in zip(cells, shifts) {
                guard let shift, abs(shift) > 0.5 else { continue }
                let a = CABasicAnimation(keyPath: "transform.translation.y")
                a.fromValue = shift
                a.toValue = 0
                a.isAdditive = true
                a.duration = MessageRowView.reactionDuration
                a.timingFunction = MessageRowView.reactionCurve
                cell.layer.add(a, forKey: "removal.neighbour.\(UUID().uuidString)")
            }
        }
        guard !m.ghosts.isEmpty else { return }
        // Each copy stays where the row was ON SCREEN, whatever the offset did to hold the reader.
        let below = collectionView.visibleCells.min { $0.frame.minY < $1.frame.minY }
        for ghost in m.ghosts {
            ghost.frame.origin.y += offset - m.offsetY
            if let below { collectionView.insertSubview(ghost, belowSubview: below) }
            else { collectionView.addSubview(ghost) }
        }
        UIView.animate(withDuration: reduce ? 0.2 : 0.15, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
            for ghost in m.ghosts {
                ghost.alpha = 0
                if !reduce { ghost.transform = CGAffineTransform(scaleX: 0.6, y: 0.6) }
            }
        } completion: { _ in
            m.ghosts.forEach { $0.removeFromSuperview() }
        }
    }

    private func restoreReaderPosition() {
        // ⛔ NOT DURING THE SEND HOLD. The hold exists so the composer's own shrink (the reply banner
        // leaving, the text clearing) cannot walk the content down before the row lands and the glide
        // walks it back up. His report, twice: "tap Reply, press Send, the message briefly moves
        // underneath the composer and jumps back."
        //
        // ⛔ AND NOT INSIDE AN INSET UPDATE. This runs from `viewDidLayoutSubviews`, and that pass is
        // often the one `updateInsets` forces from its own first line — so it would get a shot at the
        // offset in the MIDDLE of the update, against half-written geometry. This is a net for a list
        // at rest; an update in flight is the opposite of rest.
        // ⛔ AND NOT WHILE A CONTEXT MENU IS UP. `updateInsets` carries this guard already and says
        // why: it is not the menu that scrolls the chat, it is the KEYBOARD WE DISMISS to make room
        // for it — the clearance drops and the list follows, while the menu's lifted snapshot stays
        // anchored to the frame the bubble had before any of it. That method therefore changes the
        // insets and moves nothing. This one ran straight afterwards on the same layout pass, saw a
        // reader now beyond a shrunken bound, and moved them anyway — putting back the exact report
        // the guard next door exists to prevent.
        // ⛔ AND NOT DURING A SYSTEM SCREENSHOT CAPTURE, which owns the offset for its window and puts
        // it back itself — `scrollViewDidScroll`, `updateInsets` and the date pill all stand down on
        // the same clock.
        guard didFirstLand, !isDisappearing, !isUpdatingInsets, !contextMenuVisible,
              !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating,
              !sendAnimating, !programmaticScrollAnimating, Date() >= sendHoldUntil,
              // Never on a spiked safe area: the bound is garbage for exactly that frame.
              collectionView.safeAreaInsets.bottom <= restFloor + 0.5 else { return }
        // ⛔ A SHORT CHAT'S TOP INSET IS WRITTEN AGAIN WHEN ITS CONTENT CHANGES (owner 2026-11-09,
        // VE3 blank: posts showed only while the keyboard was up). A chat too short to scroll sits
        // at the bottom only through its top inset (`bottomAlignShortfall`), read from the content
        // height. Only `updateInsets` writes it, and a page landing, a row or the card changing
        // height never called it, so the inset kept the old content's height. Since 11-08 a thin
        // channel pages up to 30 pages in by itself at open, one after another: each one left the
        // inset a page behind and the rows sat under the composer, and the bounds below were
        // computed from that stale top. The keyboard's own inset pass was the only thing that put
        // it right. The inset is now checked here, on every settled pass, before the bounds are read.
        let wantTop = topOverlayHeight + bottomAlignShortfall(bottomClearance: bottomClearance)
        if abs(collectionView.contentInset.top - wantTop) > 0.5 {
            updateInsets()
        }
        let bound = maxContentOffsetY
        let y = collectionView.contentOffset.y
        // The RECORDED place, deliberately, not the live offset: a first-unread landing records its
        // real distance and every programmatic jump records where it put the reader, so none of them
        // are dragged to the bottom by this. `nil` means nothing has been recorded yet, which only
        // happens before the first land — and the first land pins the reader itself.
        let readerIsAtNewest = (lastKnownDistanceFromBottom ?? 0) <= Self.atNewestTolerance
        let want: CGFloat
        // ⛔ ABOVE THE TOP IS NOT A PLACE EITHER (owner 2026-11-07, his VE3 channel: card, date and
        // its one post all gone, only wallpaper between header and composer). An offset under
        // `minContentOffsetY` pushes the content down past its own top. In a chat too short to
        // scroll the top IS the newest, so the card and posts sat under the composer and keys.
        // Invariant 2 only fixed that for a reader recorded at the newest, and a distance recorded
        // while the card or a page landed late could say otherwise, so nothing ever put it back.
        let top = minContentOffsetY
        if y < top - 0.5 {
            want = min(top, bound)                         // invariant 0, for every reader
        } else if y > bound + 0.5 {
            want = bound                                   // invariant 1, for every reader
        } else if readerIsAtNewest, y < bound - 0.5 {
            want = bound                                   // invariant 2, for a reader at the newest
        } else {
            return
        }
        // ⛔ WRAPPED, BECAUSE THIS CORRECTOR IS OURS AND NOT THEIRS. Their bare offset write is in
        // `updateContentInsets`, and it is bare so it can ride the keyboard's block; ours does the
        // same, one method over. But `restoreReaderPosition` has no counterpart in their app at all —
        // it exists because our cells self-size and theirs do not — and it runs from EVERY layout
        // pass, which means every animation block on the stack: the reply banner's 0.2s dismissal, the
        // composer's 0.25s spring, a nav push or pop, a rotation, a SwiftUI `withAnimation`. Bare, it
        // animates the reader on whichever of those curves happens to be running, which is a bug this
        // file has already recorded once. On the keyboard's own pass `updateInsets` has normally
        // corrected the reader already, so there is nothing here to strip.
        RxTrace.log("restoreReaderPosition WRITE \(y) -> \(want)")
        UIView.performWithoutAnimation {
            collectionView.setContentOffset(CGPoint(x: 0, y: want), animated: false)
        }
        lastStableOffset = want
        // The distance read while the content sat past its top was wrong; the real one replaces it.
        if y < top - 0.5 {
            DiagLog.add("LISTTOP# offset \(Int(y)) above top \(Int(top)) put back, bound \(Int(bound))")
            recordDistanceFromBottom()
        }
    }
    /// ⛔ THE REFERENCE APP'S `contentOffset(forLastKnownDistanceFromBottom:)`, and the only thing in
    /// this file that speaks for a reader who is NEITHER at the newest message nor beyond it.
    ///
    /// Theirs: `contentOffsetYBottom - max(0, distanceFromBottom)`, floored at the minimum. It is how
    /// they put a reader back after the ground moved under them, and it is the piece we had recorded
    /// and never used — `lastKnownDistanceFromBottom` was written on every scroll tick and read by
    /// nothing that could act on it.
    ///
    /// Called at the ONE moment we know we stood down while the geometry changed: coming back from a
    /// pushed screen, where the lockstep is gated shut by `isViewCompletelyAppeared` and
    /// `updateInsets` is edge-triggered, so the change is written once and never offered again.
    private func restoreRecordedDistance(useReturnAnchor: Bool = true) {
        // owner audit 2026-10-06 chat #28: the return anchor is consumed by the return trip, BEFORE
        // the guard. Cleared only past the guard, a restore refused on the return frame (keyboard
        // still settling, a finger down) kept it, and a later return with no anchor of its own (an
        // image cover closing) put the reader back at the earlier visit. The land path asks for the
        // distance only (`useReturnAnchor: false`) and neither reads nor clears it.
        defer { if useReturnAnchor { anchorOnDisappear = nil } }
        guard didFirstLand, !isDisappearing, !isUpdatingInsets, !contextMenuVisible,
              !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating,
              !sendAnimating, !programmaticScrollAnimating, Date() >= sendHoldUntil,
              collectionView.safeAreaInsets.bottom <= restFloor + 0.5 else { return }
        // ⛔ AN ANCHOR ROW FIRST, AND THE DISTANCE ONLY AS A FALLBACK — his report, 2026-08-28: react
        // to a message, open the person's profile, come back, and the conversation jumps.
        //
        // THE DISTANCE FROM THE BOTTOM IS NOT A PLACE IN THE CONVERSATION. It only means one while
        // nothing above the reader changes height, and a reaction is exactly a row changing height:
        // the chip lands, `maxContentOffsetY` moves by the chip's height, and restoring
        // `maxContentOffsetY - distance` puts the reader that far off from where they were looking.
        // Adding a reaction and removing one both do it, which is what he reported, and the profile
        // is only involved because leaving and returning is what makes the restore run at all.
        //
        // Theirs restores `lastVisibleInteraction` to its own on-screen position; their
        // `lastKnownDistanceFromBottom` decides whether a reader IS at the bottom and is never used
        // as the coordinate to put them back at. That is the split written here: a reader at the
        // newest is restored to the bound (where they belong however the content changed), and
        // everyone else is restored to the row they were reading.
        // ⛔ CONSUMED, AND THAT IS THE FIX FOR HIS SECOND REPORT — 2026-09-16. This anchor is written
        // in `viewWillDisappear` and was never cleared anywhere, so it outlived the return it was
        // captured for.
        //
        // ⚠️ A `fullScreenCover` DOES NOT FIRE `viewWillDisappear`, which is what made a stale one
        // reachable. Opening an image captures NO new anchor, so the one left over from the last time
        // he actually left the chat — a profile push, a pop — was still sitting here; closing the
        // cover fires `viewDidAppear`, the restore runs, finds it, and puts him back at a position
        // from an earlier visit. That is his "it goes back to the previous position", and it is not
        // the keyboard: it is an older place entirely.
        //
        // It answers exactly one return trip. Cleared the moment it is read, whether or not its row
        // is still in the list, so nothing downstream can find it a second time (the `defer` at the
        // top of this method, which also covers a refused call).
        if useReturnAnchor, let anchor = anchorOnDisappear,
           let ip = dataSource.indexPath(for: anchor.rowId),
           let attr = collectionView.layoutAttributesForItem(at: ip) {
            // ⚠️ NO INSET HERE — `viewportAnchor()` measures this pair against the content offset
            // alone, for the reason written on it. Subtracting the inset again would re-introduce the
            // keyboard-height error it exists to remove.
            let want = clampOffset(attr.frame.minY - anchor.offsetFromTop)
            applyRestoredOffset(want)
            return
        }
        guard let distance = lastKnownDistanceFromBottom else { return }
        let want = clampOffset(maxContentOffsetY - max(0, distance))
        applyRestoredOffset(want)
    }

    /// The write both branches above share. Never animated: he asked for the return from a pushed
    /// screen to be invisible, and an offset written during the pop transition otherwise rides
    /// whatever curve that transition is running.
    private func applyRestoredOffset(_ want: CGFloat) {
        guard abs(collectionView.contentOffset.y - want) > 0.5 else { return }
        UIView.performWithoutAnimation {
            collectionView.setContentOffset(CGPoint(x: 0, y: want), animated: false)
        }
        lastStableOffset = want
        recordDistanceFromBottom()   // the restore IS where this reader now is
    }

    // The looser test, for the jump-to-latest BUTTON only: an affordance, not a decision about moving
    // someone. Deliberately separate so the two can never be confused again.
    private var isNearNewest: Bool { collectionView.contentOffset.y >= maxContentOffsetY - 44 }

    // The BUTTON's own test, and it has TWO distances, not one. Owner, 2026-08-25: one bubble of scroll
    // is not the moment anyone reaches for that arrow. It now waits until the newest message is properly
    // off screen (about five short bubbles) and hides again only back at the bottom. One number for both
    // is what made it flash on and off while a thumb rested on the line.
    private static let jumpButtonShowDistance: CGFloat = 225   // roughly five short bubbles
    private static let jumpButtonHideDistance: CGFloat = 44
    private var jumpButtonVisible = false
    private var shouldShowJumpButton: Bool {
        // ⛔ NOTHING TO JUMP TO IN A CHAT THAT FITS — owner, 2026-09-25: the arrow sat on the send
        // button in a new chat with no messages. With the content shorter than the screen there is no
        // newer place to go; a passing offset while the keyboard rises must not summon it.
        guard maxContentOffsetY > minContentOffsetY + 1 else { return false }
        // Not before the land (owner video IMG_1636, 2026-11-09): the offset before it is no place
        // the reader is, and the arrow showed over a still-empty chat.
        guard didFirstLand else { return false }
        let distance = maxContentOffsetY - collectionView.contentOffset.y
        return jumpButtonVisible ? distance > Self.jumpButtonHideDistance
                                 : distance > Self.jumpButtonShowDistance
    }

    // MARK: - Insets

    // ⛔ THE REFERENCE APP'S `updateContentInsets`, AND ITS WHOLE KEYBOARD MECHANISM — owner,
    // 2026-08-25: "copy their approach for both directions… 100%, not an approximation", after the
    // open jumped on his iOS 27 phone and the close ran ahead of the keys on his iOS 26 one.
    //
    // WHAT THEIRS DOES, read from source (ConversationViewController+OWS.swift, +BottomBar.swift,
    // ConversationViewController.swift):
    //   · NO keyboard notification observers at all on iOS 16+. Their bottom bar is constrained to
    //     `view.keyboardLayoutGuide.topAnchor`. When the keyboard moves, UIKit changes that guide
    //     INSIDE its own keyboard animation block; the constraint dirties the view's layout, so
    //     `viewDidLayoutSubviews` runs inside that block and calls this, synchronously.
    //   · newInsets.bottom = bottomBarContainer.height − collectionView.safeAreaInsets.bottom. The
    //     container is pinned to the view's bottom and the bar to the guide, so its height carries
    //     the keyboard; the subtraction is because the safe area is folded in as well.
    //   · Snapshot "was I at the bottom" and the old offset BEFORE touching anything. Write the
    //     insets inside `performWithoutAnimation` and restore the offset, which cancels the implicit
    //     shift UIScrollView applies when contentInset changes. Stand down while the user drags:
    //     "UIKit updates collection view's scroll position when user drags with the keyboard." Then
    //     write the offset OUTSIDE the wrapper with `animated: false`: "This offset change will be
    //     animated by UIKit's UIView animation block which updateContentInsets() is called within."
    //   · Safe-area changes go through a 0.01s last-only debounce; the layout path never does.
    //
    // WHAT WAS WRONG HERE, and why every earlier attempt split between his two phones: the keyboard
    // reached this list only through the safe area SwiftUI hands the hosted controller, and WHEN that
    // arrives relative to the keyboard's animation block is SwiftUI's business and differs by OS.
    // Each attempt added a clock, a latch or a settle to paper over that ordering. Theirs has no
    // ordering to get wrong: the guide is UIKit's, it changes inside the keyboard's own block, and the
    // one offset write there inherits the keys' real duration and curve. Every notification observer,
    // the captured clock, the willHide latch, the did-show/did-hide settles and the pending-settle
    // hand-off are gone with it.
    //
    // OURS, in their terms:
    //   bottom clearance    = keyboard band + composer bar + 12. The band is the guide's height: the
    //                         keyboard when it is up, the home-indicator strip when it is down.
    //   contentInset.bottom = bottom clearance − safeAreaInsets.bottom, so the ADJUSTED bottom is the
    //                         clearance whatever SwiftUI puts in the safe area and whenever it does.
    //   top clearance       = pinned bar + a short thread's shortfall; `.always` folds the nav bar.
    //
    // "WAS AT THE BOTTOM" IS ASKED AGAINST THE LIVE BOUND, as theirs is. It used to be asked against
    // a stored clearance because SwiftUI's safe area could move the live bound before the guide did;
    // the list ignores the keyboard safe area now, so only this method moves the bound.
    /// ⛔ WHERE THE KEYBOARD IS. This block used to say the controller keeps no keyboard state at
    /// all, because for one build it did: the composer pinned straight to `view.keyboardLayoutGuide`
    /// and every notification observer deleted, which is their iOS 16+ arrangement exactly.
    ///
    /// ⚠️ THAT HELD ON iOS 26 AND FAILED ON iOS 27 — owner, after build 705: "the bugs are iOS 27
    /// only; on iOS 26 everything works". The system guide tracks the keys inside this hosted
    /// controller on 26 and does not move on 27, so the bar was pinned to a guide parked at the
    /// home-indicator strip and sat at the bottom of the screen BEHIND the keyboard. The container
    /// height and the arrow's lift are both derived from where the bar is, so the list stopped
    /// reserving the composer's space and the arrow landed on the pill — three symptoms, one fact.
    ///
    /// So the thing everything hangs off is OUR guide, which is what the reference does for exactly
    /// this case (`OWSViewController.keyboardLayoutGuide`: the system guide where it can be trusted,
    /// a hand-built one where it cannot). Two feeders write it — the system guide, RAISE-ONLY, and
    /// the keyboard's own notification — plus the finger during an interactive dismiss on a phone
    /// whose guide will not follow it. See `setKeyboardGuideHeight`, the one writer.
    ///
    /// ⚠️ THE ONE THING THIS RESTS ON: that `view.keyboardLayoutGuide` actually tracks the keys inside
    /// this SwiftUI-hosted controller. Build 682 said it did not — but that predates the priming in
    /// `viewDidLoad` (`_ = view.keyboardLayoutGuide`), which is the documented workaround for the iOS 26
    /// regression where a guide first read late reports the home-indicator height instead of the
    /// keyboard's, and it was never re-measured afterwards. If the guide is genuinely dead here, the
    /// composer will not follow the keys at all and it will be obvious in the first seconds of a build.
    /// The interactive dismiss follows the guide for free where the guide works, which is why there is
    /// no finger code either.
    /// ⛔ ONE GUIDE, TWO FEEDERS, BECAUSE THE SYSTEM GUIDE IS ONLY TRUE ON SOME OF HIS PHONES.
    ///
    /// Owner, after build 705: **the bugs are iOS 27 only; on iOS 26 everything works.** That split
    /// names the cause on its own. The composer's bottom was constrained straight to
    /// `view.keyboardLayoutGuide.topAnchor`, and on iOS 26 that guide tracks the keys inside this
    /// hosted controller — his screenshot showed the bar riding them. On iOS 27 it does not move, so
    /// the bar was pinned to a guide parked at the home-indicator strip: the composer sat at the
    /// BOTTOM OF THE SCREEN BEHIND THE KEYBOARD, which is exactly what he reported. The other two
    /// symptoms fall out of the same fact — the container's height stayed small, so the list stopped
    /// reserving the keyboard's space and messages ran underneath, and the arrow's lift collapsed so
    /// it landed on the pill.
    ///
    /// So the thing everything hangs off is OUR guide, not the system's. This is the reference app's
    /// own arrangement for exactly this case: `OWSViewController.keyboardLayoutGuide` returns
    /// `view.keyboardLayoutGuide` where the system guide can be trusted and a HAND-BUILT
    /// `UILayoutGuide` where it cannot, fed by
    ///
    ///     keyboardHeight = max(view.safeAreaInsets.bottom, view.bounds.maxY - frame.minY)
    ///
    /// Every consumer constrains to a guide either way and nobody does band arithmetic. Ours is that
    /// guide with the feeders swapped for the two this app can trust on both phones: the system guide
    /// when it demonstrably moves, and the keyboard's own notification when it does not.
    private let keyboardGuide = UILayoutGuide()
    private var keyboardGuideHeight: NSLayoutConstraint!
    /// Where the keys DOCKED, from the last ANIMATED notification. The cap for the finger feeder and
    /// zero once they have gone.
    private var dockedBand: CGFloat = 0
    /// While an announced keyboard animation owns the guide, the system-guide feeder stands down.
    private var keyboardBlockUntil = Date.distantPast

    /// THE ONE WRITER. Every feeder arrives here; the constant it writes is the only record of where
    /// the keyboard is. The floor is theirs — `max(safeArea, overlap)` — read from the WINDOW because
    /// SwiftUI collapses the hosted view's bottom inset at the focus instant (`SAFE v=0 w=34`).
    @discardableResult
    private func setKeyboardGuideHeight(_ h: CGFloat) -> Bool {
        guard let c = keyboardGuideHeight else { return false }
        let want = max(restFloor, h)
        guard abs(c.constant - want) > 0.01 else { return false }
        c.constant = want
        return true
    }

    /// Where the keyboard's top edge is. The guide IS the answer.
    private var keyboardOverlap: CGFloat { keyboardGuideHeight?.constant ?? restFloor }

    /// The resting height. The guide is built at zero because `viewDidLoad` has no window and so no
    /// honest safe area, and with the keys down nothing else would ever write it — the bar would rest
    /// in the home-indicator band. Stands down the moment the keys are up.
    private func refreshKeyboardGuideFloor() {
        // The right-hand pane only: a floor that drops (the tab bar went away over the pane) would
        // otherwise read as "keys up" and leave the bar floating at the old height. No text field
        // holds focus, so no keyboard is on screen and the guide goes down to the new floor.
        if liftsOverTabBar, keyboardIsUp, dockedBand <= 0.5, !windowHasTextFocus(),
           let c = keyboardGuideHeight {
            c.constant = restFloor
            return
        }
        guard !keyboardIsUp else { return }
        setKeyboardGuideHeight(restFloor)
    }

    /// FEEDER 1 — THE SYSTEM GUIDE, observed rather than trusted. `keyboardTracker` hangs from
    /// `view.keyboardLayoutGuide.topAnchor`, so its resolved frame is where UIKit thinks the keyboard
    /// is. Where the system guide works this is the reference's whole mechanism and it arrives inside
    /// UIKit's own keyboard animation, which is the best transport there is. Where it does not move —
    /// iOS 27 in this shell — the tracker reports nothing new and the notification feeder owns the
    /// guide, with no flag to go stale.
    ///
    /// ⛔ IT MAY ONLY RAISE, NEVER LOWER. A guide that is LATE reports the resting strip while the
    /// keys are up, and letting that through is the `f1e7e532` regression: the keyboard open and the
    /// composer still at rest. A late guide can only ever UNDERSTATE where the keys are, so refusing
    /// to lower makes it harmless where it lags and still lets it do the one thing it is uniquely
    /// good at. Coming down belongs to the notification, and to the finger during a drag.
    private func adoptSystemKeyboardGuide() {
        guard Date() >= keyboardBlockUntil, !sheetCoversChat else { return }
        guard let win = view.window else { return }
        let frame = view.keyboardLayoutGuide.layoutFrame
        guard frame.height > 0 || frame.minY > 0 else { return }
        guard abs(frame.width - view.bounds.width) <= 1 else { return }   // a stale frame from a rotation
        // ⛔ THE TRANSIENT IS REJECTED, NOT MEASURED AROUND. The pass that made 116 on a first open
        // printed `viewBottomInWindow=990` inside an 874pt window: for a beat during the push this
        // view's bounds hang below the bottom of the screen, and the guide's frame within them means
        // nothing. A view cannot really extend past the bottom of the screen, so a bottom edge that
        // claims to IS the signal that the layout is mid-flight — no arithmetic needed.
        //
        // ⚠️ AND THE HEIGHT ITSELF STAYS IN THE VIEW'S OWN COORDINATES. Measuring it against the
        // WINDOW's bottom was the first attempt at that transient, and it broke the keyboard: with
        // the keys up this view is 34pt shorter than the window (874 → 840, logged), the guide is
        // pinned to the VIEW's bottom, and a height measured from one edge and applied to the other
        // is wrong by exactly that difference. It showed as adopt reporting 345 where the keyboard's
        // own notification reported 311 — and since this feeder only ever raises, the wrong one won.
        let viewBottomInWindow = view.convert(view.bounds, to: nil).maxY
        guard viewBottomInWindow <= win.bounds.maxY + 1 else { return }
        let reported = max(0, view.bounds.maxY - frame.minY)
        // ⛔ WITH NO KEYBOARD ON SCREEN, THIS GUIDE *IS* THE BOTTOM SAFE-AREA STRIP. That is UIKit's
        // documented resting behaviour, and it is why this feeder cannot simply be believed.
        //
        // His report, and the log that finally explained it: open a chat for the first time and the
        // composer sits ~94pt too high with an empty band under it, and one keyboard open-and-close
        // fixes it for good. This view's strip is 83 at that moment — the tab bar has not finished
        // going away — so a keyboard height of 83 was adopted from a screen with no keyboard on it.
        // The feeder is RAISE-ONLY and `refreshKeyboardGuideFloor` stands down once the guide says
        // the keys are up, so the two of them latched it there. Only a real hide notification could
        // undo it, which is exactly why opening and closing the keyboard was the cure.
        //
        // ⚠️ COMPARED AGAINST THE VIEW'S OWN STRIP, NOT `restSafeBottom`. `restSafeBottom` is the
        // WINDOW's 34 and would have let 83 straight through; the number to beat is whatever this
        // view's safe area currently is, because that is what the guide reports when it is resting.
        guard reported > view.safeAreaInsets.bottom + 0.5 else { return }
        guard reported > keyboardOverlap + 0.5 else { return }
        if setKeyboardGuideHeight(reported) { view.setNeedsLayout() }
    }

    private var keyboardIsUp: Bool { keyboardOverlap > restFloor + 0.5 }

    /// ⛔ A SHEET'S KEYBOARD IS THE SHEET'S — owner 2026-11-01, his recording: GIF search, send, and
    /// the sheet closes over a chat with a big empty gap above the bar, then the new GIF jumps down.
    /// The search field's keys were read as this chat's, so the bar and the list's clearance rose
    /// behind the sheet and had to come back in two motions as it closed. The reference app's GIF
    /// search lives inside its panel, so its keys never touch the chat. Same rule here: while
    /// something is presented over this chat, a keyboard may lower it but never raise it.
    /// A chat that itself sits inside the presented screen keeps its own keys.
    private var sheetCoversChat: Bool {
        guard var top = view.window?.rootViewController else { return false }
        let root = top
        while let next = top.presentedViewController { top = next }
        return top !== root && !view.isDescendant(of: top.view)
    }

    /// This chat's own field holds the responder, so whatever keys or panel are up are ITS keys,
    /// whatever is still presented or dismissing over the chat (owner 2026-11-11, build 1149: a
    /// rise refused by `sheetCoversChat` while a menu was still leaving left the bar at rest under
    /// the keys, `KEYSHEET# refused` then `KB# corrected guide=34` in his log).
    private var composerHoldsKeys: Bool { (composerBar as? ChatComposerView)?.isEditingText == true }

    /// What the newest will-show / will-change / will-hide said: true = keys arriving or up. A did-hide
    /// that lands after a newer "up" belongs to keys that have already been replaced (the sticker
    /// panel swapped for the keyboard, or a quick close and reopen) and must not drop the bar.
    private var keysAnnouncedUp = false

    /// The keys are docked when their end frame reaches the bottom edge of the screen (the same test
    /// `FloatingCardShell` uses). A floating, undocked or split iPad keyboard ends above it, or reports
    /// an empty frame, and so is treated as down. A hardware keyboard's shortcut bar is docked.
    private func keyboardFrameIsDocked(_ end: CGRect) -> Bool {
        let bottom = view.window?.screen.bounds.maxY ?? end.maxY
        return end.height > 0 && end.maxY >= bottom - 1
    }

    @objc private func keyboardWillChangeFrame(_ note: Notification) { rideKeyboard(note, hiding: false) }
    @objc private func keyboardWillHideNote(_ note: Notification) { rideKeyboard(note, hiding: true) }

    /// FEEDER 2 — THE KEYBOARD'S OWN NOTIFICATION, and the only route that cannot depend on how a
    /// hosted view controller is plumbed. It writes the same guide the system feeder writes, so the
    /// two cannot disagree: there is nothing left to disagree with.
    private func rideKeyboard(_ note: Notification, hiding: Bool) {
        guard isViewLoaded, view.window != nil, !isDisappearing,
              let info = note.userInfo,
              let end = (info[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue else { return }
        // Their expression, character for character: the end frame is in screen coordinates and its
        // overlap with THIS view is the height. A hide's end frame is off the bottom, so its overlap
        // never exceeds the resting strip.
        let local = view.convert(end, from: nil)
        let overlap = max(0, view.bounds.maxY - local.minY)
        // An iPad floating, undocked or split keyboard is not docked to the bottom edge and covers
        // nothing the bar must clear: it reads as keys down. A phone keyboard is always docked.
        let up = !(hiding || !keyboardFrameIsDocked(end) || overlap <= restFloor + 0.5)
        keysAnnouncedUp = up
        // ⛔ A KEYBOARD THAT LEAVES BECAUSE THE APP IS LEAVING IS NOT A KEYBOARD BEING DISMISSED —
        // his report, 2026-08-27: switch to another app with the keys up, come back, and the bar is
        // at the bottom of the screen behind them for a second or two before it corrects itself.
        //
        // Backgrounding takes the keys off screen and iOS says so, with the same notification a real
        // dismissal sends. We believed it, wrote the resting strip into the guide and zeroed
        // `dockedBand`. Coming back, iOS puts the keyboard STRAIGHT BACK — the field never stopped
        // being first responder, so from the system's side nothing happened and there is no matching
        // show to undo our write. The bar therefore stayed at rest under a keyboard that was already
        // there, until some later pass raised it: exactly the delay he timed.
        //
        // The state at the moment of the event is what separates the two, and it is the same question
        // the reference app asks before it lets a keyboard event move anything. Refusing to LOWER
        // (rather than refusing the hide flag) also covers the change-frame variant, which carries an
        // off-screen end frame and no flag at all.
        if !up, UIApplication.shared.applicationState != .active { return }
        // GIF search hands the keys from the panel to its own field and back (owner 2026-10-18): the
        // hide between the two is not a close, so the bar stays where it is. While the search page is
        // open the bar is under it and the search keys are not its keys, so it does not follow them
        // either way: it is still at the panel's height when X brings the panel back, no jump.
        if let bar = composerBar as? ChatComposerView {
            if bar.gifSearchOpen { return }
            if !up, bar.holdsKeyboardForGifSearch { return }
        }
        // A sheet's own keys are not this chat's keys (see `sheetCoversChat`).
        if up, sheetCoversChat, !composerHoldsKeys {
            DiagLog.add("KEYSHEET# refused rise overlap=\(Int(overlap))")
            DiagUpload.flag(after: 6)
            return
        }
        // The reader opened the keys: they have taken over, so the unread pin lets the list ride them
        // (the lockstep in `updateInsets`) instead of holding the landed row under the keyboard.
        if up { pinUnreadLanding = false }
        let announced = up ? overlap : restFloor
        let d = (info[UIResponder.keyboardAnimationDurationUserInfoKey] as? NSNumber)?.doubleValue ?? 0
        if d > 0 {
            dockedBand = up ? overlap : 0
            keyboardBlockUntil = Date().addingTimeInterval(d)
        }
        let curve = (info[UIResponder.keyboardAnimationCurveUserInfoKey] as? NSNumber)?.uintValue ?? 7
        if d > 0 {
            // ⛔ THE GUIDE MOVES INSIDE THE KEYS' OWN BLOCK, so the bar, the container and the list's
            // clearance all travel on the keyboard's real duration and curve — one constant carrying
            // the keyboard to every one of them. The private curve 7 is handed to UIKit as
            // `rawValue << 16`, which is what the system itself does.
            UIView.animate(withDuration: d, delay: 0,
                           options: [UIView.AnimationOptions(rawValue: curve << 16),
                                     .beginFromCurrentState, .allowUserInteraction],
                           animations: {
                               self.setKeyboardGuideHeight(announced)
                               self.positionBottomBar()
                               self.updateInsets()
                               self.view.layoutIfNeeded()
                           })
        } else {
            // A finger-driven frame reports no duration: the finger owns the motion.
            setKeyboardGuideHeight(announced)
            positionBottomBar()
            view.layoutIfNeeded()
            updateInsets()
        }
    }

    /// COMING BACK FROM THE BACKGROUND, with the keys still up. The other half of the block above.
    ///
    /// That block stops the guide being lowered on the way out, which is enough on its own for the
    /// ordinary switch-away-and-back. This is the return leg, and it exists because the way out is
    /// not the only way the two can end up disagreeing: a call, a lock, a share sheet or another
    /// app's keyboard can all put the keys somewhere else while we are not on screen to hear about
    /// it, and the notification that would have told us was posted to an app that was not running.
    ///
    /// ⚠️ IT RUNS AT `willEnterForeground`, BEFORE THE FIRST LIVE FRAME. `didBecomeActive` is late:
    /// the snapshot has been replaced by then, so a correction made there is one the eye can catch —
    /// which is precisely the jump he asked to be rid of, moved earlier rather than removed. It is
    /// wired to both, because the second is free and a first-responder restore that lands between
    /// the two would otherwise wait for a layout pass.
    ///
    /// The system guide is asked first and the docked band is only the fallback, in that order for
    /// the usual reason: the guide is measured and the band is remembered. Both are raise-only here —
    /// nothing in this method can push the bar DOWN, so a keyboard that genuinely went away while we
    /// were gone is left to the real notification rather than guessed at from stale state.
    /// ⛔ A KEYBOARD THAT HAS FINISHED HIDING IS GONE — owner, 2026-09-27, again: keys up, take a
    /// screenshot, and the composer stays 60-80pt too high over an empty band. The capture moves the
    /// list programmatically, which reads as an interactive dismiss: a zero-duration frame change
    /// writes a half-way height into the guide, and the real hide either never comes or comes while
    /// the app is briefly inactive and is refused by `rideKeyboard`. After that nothing lowers it:
    /// the floor stands down while the keys "are up", the system feeder only raises, and the return
    /// sync keys off the field, which is still first responder.
    ///
    /// `didHide` is posted only once the keys are really off screen, so unlike the will-hide it is safe
    /// to believe in any app state. It puts the bar back at rest, the way an ordinary dismissal ends.
    @objc private func keyboardDidHideNote(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.logGeometry("kbDown") }
        guard isViewLoaded, view.window != nil, !isDisappearing, keyboardIsUp || dockedBand > 0 else { return }
        // ⚠️ ONLY WHILE THE APP IS ACTIVE. Switching apps also hides the keys, and iOS puts them straight
        // back on return with no show notification (see `rideKeyboard`); lowering here would re-open
        // that bug. An inactive hide is `syncKeyboardOnReturn`'s: at didBecomeActive it lowers when the
        // field no longer has focus, which is the case when the keys really went away.
        guard UIApplication.shared.applicationState == .active else { return }
        guard (composerBar as? ChatComposerView)?.holdsKeyboardForGifSearch != true else { return }   // GIF search, see above
        // ⛔ A STALE HIDE (owner 2026-11-11, build 1149: sticker panel up, send one, back to the keys,
        // and the bar sat at the bottom BEHIND the keyboard). Newer keys were already announced and
        // our field still holds them: this did-hide is the old keys' (the panel's) and lands late.
        if keysAnnouncedUp, composerHoldsKeys {
            DiagLog.add("KB# stale hide ignored guide=\(Int(keyboardOverlap)) docked=\(Int(dockedBand))")
            return
        }
        settleKeyboardAtRest()
        // The keys are gone and the list is at rest: one settled pass, so a short chat is put back on
        // the composer even when no later layout pass comes (owner 2026-11-09, VE3 blank after close).
        DispatchQueue.main.async { [weak self] in self?.restoreReaderPosition() }
    }

    /// ⛔ THE SHOW'S TWIN OF `keyboardDidHideNote` — owner 2026-10-21 (screenshot: the composer ~200pt
    /// above the keys, chat showing in the gap; intermittent, steps unknown). Once the keys have
    /// SETTLED, the keyboard's own end frame is measured again against this view at rest. If the
    /// guide is off by more than 16pt (a height written while the view was mid-flight, e.g. a sheet
    /// handing the keys back), it takes the true height. Never while GIF search holds the keys, never
    /// while the view is shifted, and logged as KB# so the source of the wrong value can be read.
    @objc private func keyboardDidShowNote(_ note: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.logGeometry("kbUp") }
        correctSettledKeyboard(note)
    }

    /// ⛔ THE SAME CORRECTION WHEN THE KEYS SETTLE WITHOUT A did-show — owner 2026-11-11, build 1149:
    /// the sticker panel and the keyboard swap in place in the field (`reloadInputViews`), which can
    /// post only frame changes, so the did-show net above never ran and a bar dropped by a late hide
    /// stayed at the bottom behind the keys. Only for our own field's keys, and never under a finger
    /// (an interactive dismiss moves the guide frame by frame on purpose).
    @objc private func keyboardDidChangeFrameNote(_ note: Notification) {
        guard keysAnnouncedUp, composerHoldsKeys, !collectionView.isTracking else { return }
        correctSettledKeyboard(note)
    }

    private func correctSettledKeyboard(_ note: Notification) {
        guard isViewLoaded, let win = view.window, !isDisappearing,
              UIApplication.shared.applicationState == .active,
              let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue
        else { return }
        if let bar = composerBar as? ChatComposerView, bar.gifSearchOpen || bar.holdsKeyboardForGifSearch { return }
        // ⛔ A SHEET'S KEYS ARE NOT THIS CHAT'S KEYS, here too (owner 2026-11-09: open a post's
        // Replies, tap the field, and the channel behind jumped up once the keyboard settled). The
        // will-change feeder and the system feeder already refused them (`sheetCoversChat`); this
        // did-show correction did not, so it "corrected" the guide up to the sheet's keyboard.
        // Our own field holding the responder makes them ours again (`composerHoldsKeys`).
        if sheetCoversChat, !composerHoldsKeys { return }
        // Only with this view at rest in the window (the same test `adoptSystemKeyboardGuide` uses).
        guard view.convert(view.bounds, to: nil).maxY <= win.bounds.maxY + 1 else { return }
        guard keyboardFrameIsDocked(end) else { return }   // floating iPad keys: nothing to correct to
        let local = view.convert(end, from: nil)
        let truth = max(0, view.bounds.maxY - local.minY)
        guard truth > restFloor + 0.5 else { return }
        let was = keyboardOverlap
        guard abs(was - truth) > 16 else { return }
        DiagLog.add("KB# corrected guide=\(Int(was)) truth=\(Int(truth)) docked=\(Int(dockedBand))")
        DiagUpload.flag()   // read the same day: what wrote the wrong height
        dockedBand = truth
        if setKeyboardGuideHeight(truth) {
            positionBottomBar()
            view.layoutIfNeeded()
            updateInsets()
        }
    }

    // ⚠️ NOT ALSO A SCREENSHOT CHECK AGAINST `view.keyboardLayoutGuide`. That guide does not track
    // the keys on iOS 27 inside this hosted controller (see the observers in `viewDidLoad`), so it
    // would report "no keyboard" with the keys up and drop the bar under them. The did-hide above
    // is the keyboard's own word and is the only lowering signal trusted here.

    private func settleKeyboardAtRest() {
        dockedBand = 0
        keyboardBlockUntil = .distantPast
        setKeyboardGuideHeight(restFloor)
        positionBottomBar()
        view.layoutIfNeeded()
        updateInsets()
    }

    @objc private func appWillEnterForeground() { syncKeyboardOnReturn(mayLower: false) }
    @objc private func appDidBecomeActive() { syncKeyboardOnReturn(mayLower: true) }

    /// ⛔ `mayLower` IS THE WHOLE REASON THESE ARE TWO ENTRY POINTS, and refusing to lower on the way
    /// out is what makes the second half necessary. The block above turns down a hide that arrives
    /// while the app is not active, on the grounds that the keyboard is not going anywhere — the app
    /// is. That is true of an app switch and NOT true of everything: a system alert makes the app
    /// inactive too, and a keyboard that goes down under one is genuinely gone. Left alone, the bar
    /// would float above a keyboard that is not there, which is the same bug wearing the other face.
    ///
    /// So the truth is re-read once the app is active again, and it is read from the FIELD: no first
    /// responder, no keyboard. Only `didBecomeActive` is allowed to act on it. At
    /// `willEnterForeground` the responder restore may not have happened yet, and lowering on a field
    /// that is about to be handed back its focus would put the jump back exactly where he found it.
    private func syncKeyboardOnReturn(mayLower: Bool) {
        guard isViewLoaded, view.window != nil, !isDisappearing else { return }
        // The block window was armed by an animation the transition interrupted; it would otherwise
        // stand the system feeder down for its whole duration on the way back in.
        keyboardBlockUntil = .distantPast
        let editing = (composerBar as? ChatComposerView)?.isEditingText == true
        if mayLower, !editing, keyboardIsUp {
            dockedBand = 0
            setKeyboardGuideHeight(restFloor)
        } else {
            adoptSystemKeyboardGuide()   // measured, and raise-only, so it is asked first
            guard !keyboardIsUp, editing, dockedBand > restFloor + 0.5 else { return }
            setKeyboardGuideHeight(dockedBand)   // remembered: the fallback where nothing measures
        }
        positionBottomBar()
        view.layoutIfNeeded()
        updateInsets()
    }

    /// FEEDER 3 — A DRAGGING FINGER, for an interactive dismiss on a phone whose system guide does
    /// not follow it. Returns the height the keys are being held at, or nil when no finger owns them.
    private var fingerDrivenHeight: CGFloat? {
        let rest = restFloor
        // Only while UIKit actually hands the keys to the finger. ⚠️ Nothing sets this mode to
        // anything else any more — it is written once in `viewDidLoad` and never touched again, as
        // theirs is. It used to be parked at `.none` for the screenshot-capture window, and that
        // window is gone. Kept as a statement of the precondition rather than a live switch: this
        // feeder is only meaningful while UIKit is handing the keys to a drag.
        guard collectionView.keyboardDismissMode == .interactive else { return nil }
        // `dockedBand` is the gate because only an ANIMATED notification writes it: it says "the keys
        // docked up and have not animated away", survives every finger-driven frame, and goes to zero
        // when a real hide completes. Gating on anything the finger itself writes is the latch this
        // file has recorded twice.
        guard dockedBand > rest + 0.5, collectionView.isDragging else { return nil }
        let pan = collectionView.panGestureRecognizer
        guard pan.state == .began || pan.state == .changed else { return nil }
        var lowest = dockedBand
        let fingerY = pan.location(in: view).y
        if fingerY.isFinite { lowest = min(lowest, view.bounds.maxY - fingerY) }
        return max(rest, lowest)
    }

    /// The per-frame driver for feeder 3, from `scrollViewDidScroll`. Not inside an inset update:
    /// `updateInsets` writes `contentInset`, UIScrollView fires `scrollViewDidScroll` synchronously
    /// from that write, and moving the guide halfway through a pass hands the rest of it a bar in a
    /// different place than the one it measured.
    private func followKeyboardUnderFinger() {
        guard !isUpdatingInsets, composerBar != nil, let held = fingerDrivenHeight else { return }
        guard setKeyboardGuideHeight(held) else { return }
        positionBottomBar()
        view.layoutIfNeeded()
        updateInsets()
    }
    /// ⛔ ONE WRITER PER LAYOUT PASS. `updateInsets` opens with `view.layoutIfNeeded()` (the reference
    /// app's own first line), and eight of its ten call sites are OUTSIDE a layout pass — so that
    /// line runs `viewDidLayoutSubviews`, which calls `updateInsets` again. The nested call did the
    /// whole job: it wrote the insets, it wrote the offset, and then the two clamps beneath it got a
    /// shot at the offset as well; the outer call then read `oldInsets` AFTER the inner had already
    /// changed them, found nothing to do, and returned. Three offset writers with three different
    /// guard sets, on one keyboard frame, in an order that differs by OS — which is the shape of
    /// every two-phone split in this file's history. The outermost caller owns the pass now.
    private var isUpdatingInsets = false

    /// ⛔ THE BOTTOM SAFE AREA WITHOUT THE KEYBOARD, EVER — his frames on builds 696 and 697
    /// (2026-08-27): the instant the field takes focus, the bar VANISHES and the content drops,
    /// before the keys have moved; the keys then rise bare and the bar reappears at the end. Both
    /// keyboard-transport rebuilds behaved identically, because neither was the problem: at that
    /// instant iOS can hand this hosted view a safe area that momentarily CONTAINS THE KEYBOARD,
    /// and every rest-position number derived from it goes wild for a beat — the side inset becomes
    /// hundreds of points (a bar squeezed to nothing), the rest bottom lands mid-screen, the
    /// clearance math collapses. The WINDOW's safe area never includes the keyboard — UIKit's own
    /// rule, already recorded in SystemChrome.swift — so every keyboard/bar computation clamps to
    /// it. When the view's safe area is sane the two agree and this changes nothing.
    private var restSafeBottom: CGFloat {
        if let w = view.window { return w.safeAreaInsets.bottom }
        // ⛔ AND A WINDOW EVEN BEFORE THIS VIEW IS IN ONE — his screenshot: open a chat for the first
        // time from the list and the composer sits at the very bottom edge, in the home-indicator
        // band; open the keyboard once and close it and it snaps to where it belongs, for the rest
        // of the session.
        //
        // The composer is handed over BEFORE this view is in a window (the file says so at
        // `viewSafeAreaInsetsDidChange`), so `view.window` is nil, and the fallback below is the
        // HOSTED view's own bottom inset — the value SwiftUI collapses to zero, which is the whole
        // reason this property reads the window in the first place. Zero in, zero out: the guide is
        // floored at nothing and the bar rests on the screen edge. Nothing corrects it afterwards
        // because `viewSafeAreaInsetsDidChange` fires on the VIEW's safe area, and the view's never
        // changed — only the window arriving did.
        //
        // The scene's own window has the honest number before we are attached to it, and it is the
        // same window we will be attached to. Only the first frames of a chat ever reach this line.
        if let w = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) {
            return w.safeAreaInsets.bottom
        }
        return view.safeAreaInsets.bottom
    }

    /// True only for the chat in the right-hand pane of a wide window (`inSplitDetail`), where the
    /// tab bar stays on screen over the pane. False everywhere else, which is every upright iPhone,
    /// so there `restFloor` is `restSafeBottom` to the point and nothing moves.
    var liftsOverTabBar = false {
        didSet { if liftsOverTabBar != oldValue, isViewLoaded { view.setNeedsLayout() } }
    }

    /// How much of this view's bottom the tab bar covers, from the bar's real frame. Zero unless
    /// `liftsOverTabBar`, and zero when the bar is hidden, off this window, or at the top of the
    /// window (an iPad can put it there).
    private var tabBarOverlap: CGFloat {
        guard liftsOverTabBar, let w = view.window, let tabs = tabBarController,
              !tabs.isTabBarHidden else { return 0 }
        let bar = tabs.tabBar
        guard !bar.isHidden, bar.alpha > 0.01, bar.window === w else { return 0 }
        let r = view.convert(bar.bounds, from: bar)
        guard r.height > 0, r.midY > view.bounds.midY else { return 0 }
        return max(0, view.bounds.maxY - r.minY)
    }

    /// THE RESTING FLOOR OF THE KEYBOARD GUIDE: the window's bottom strip, or the tab bar's top when
    /// the tab bar is visible over this pane (a sideways Pro Max, an iPad). The composer rests on it
    /// and the list's clearance is measured from it; the keys ride above it as before. Off the pane
    /// this is exactly `restSafeBottom`.
    private var restFloor: CGFloat { max(restSafeBottom, tabBarOverlap) }

    /// The tab bar is what the bar rests on right now, not the home-indicator strip.
    private var restsOnTabBar: Bool { tabBarOverlap > restSafeBottom + 0.5 }

    // (`followKeyboardGuide` is gone. It existed to copy the system guide's position into the bar's
    // constraints on a layout pass, behind a `guideIsLive` latch that let a LATE guide outrank a
    // notification — the `f1e7e532` regression, "the keyboard opens but the composer stays where it
    // was". The bar hangs off our own guide by a constraint now, and the system guide is one of that
    // guide moves the bar directly through the constraint now, so there is nothing to copy.)
    /// ⛔ THEIR ONE EXPRESSION, verbatim in intent:
    ///
    ///     newInsets.bottom = bottomBarContainer.frame.height - collectionView.safeAreaInsets.bottom
    ///
    /// The container reaches from the bar's top to the screen bottom, so its height already
    /// contains the keyboard AND the bar AND the gap. This used to be `keyboardBand +
    /// composerBarH + 12` — three numbers that arrive a beat apart, which is the failure this
    /// file's own notes describe: "a reader pinned before a late part is left that part short".
    ///
    /// ⚠️ It falls back to the assembled sum only until the bar exists (the announcements list has
    /// none, and the first pass runs before ThreadView has handed the composer over).
    private var bottomClearance: CGFloat {
        // A HIDDEN bar is not a bar: while SwiftUI owns the bottom (selection, search, blocked) the
        // container is collapsed and the clearance comes from the fallback, exactly as it does for
        // the announcements list. See `hideComposer`.
        guard let bar = composerBar, !bar.isHidden else {
            // ⛔ THE SELECTION BAR STANDS IN FOR THE COMPOSER WITHOUT MOVING THE LIST (owner
            // 2026-11-01). It is 9pt shorter, so on X every message jumped in one frame while the
            // rows slid. In the reference the swap leaves the messages where they are.
            if selectionUIState.selecting || selectionUIState.wasSelecting, let composer = composerBar as? ChatComposerView {
                let width = max(1, view.bounds.width - (barLeading?.constant ?? 0) * 2)
                return Self.barTopPad + composer.preferredHeight(forWidth: width)
                    + (-(barBottom?.constant ?? 0)) + keyboardOverlap
            }
            // ⛔ `barTopPad`, THE COMPOSER'S OWN GAP, not a separate 12 — owner, 2026-09-29: the
            // Official Chat's last post sat higher over its bar than a chat's over its composer
            // ("remove the large space… the exact same position as in Normal Chat"). With the
            // composer the container runs from `barTopPad` above the pill to the screen's bottom;
            // a bar standing in for it reports from its glass to the screen's bottom, so the same
            // pad above it lands the last row where the composer would have it.
            return keyboardOverlap + composerBarH + Self.barTopPad
        }
        guard bottomBarContainer.frame.height > 1 else {
            // ⛔ OUR BAR IS THERE BUT ITS CONTAINER HAS NOT BEEN LAID OUT YET (the first open, a
            // re-attach, the pass before the composer is handed over). The old fallback used
            // `composerBarH` here, and `composerBarH` CANNOT BE WRITTEN while our bar is visible —
            // `setComposerBarHeight` refuses every report in exactly that state, on purpose, because
            // the SwiftUI slot it comes from is a zero-height spacer. So this branch was reading a
            // variable frozen at its initial 0 and returning a clearance short by the whole composer:
            // the newest message lands under the bar and heals only when something scrolls. The
            // container's own height expression is the honest answer until its frame exists.
            let width = max(1, view.bounds.width - (barLeading?.constant ?? 0) * 2)
            let barH = (bar as? ChatComposerView)?.preferredHeight(forWidth: width) ?? composerBarH
            return Self.barTopPad + barH + (-(barBottom?.constant ?? 0)) + keyboardOverlap
        }
        return bottomBarContainer.frame.height
    }


    private func updateInsets() {
        guard isViewLoaded, !isDisappearing else { return }
        // Theirs: not during an interactive pop.
        if let pop = navigationController?.interactivePopGestureRecognizer {
            switch pop.state { case .possible, .failed: break; default: return }
        }
        // The outermost caller owns this pass — see `isUpdatingInsets`. The line below runs a full
        // layout, which calls `viewDidLayoutSubviews`, which calls this again; that nested call used
        // to do the work and leave the real caller with nothing to write.
        guard !isUpdatingInsets else { return }
        isUpdatingInsets = true
        defer { isUpdatingInsets = false }

        // ⛔ "WAS THE READER AT THE BOTTOM" IS ASKED BEFORE THE LAYOUT, NOT AFTER IT. His report:
        // with the keyboard open the last message is clipped behind the composer. Measured on device,
        // settled, not inferred:
        //
        //     guide=311 clearance=367 cvAdjBottom=367 offsetY=2886 maxOffsetY=2920
        //
        // The inset is RIGHT — 367, exactly the clearance. The list simply ends up 34pt short of its
        // own bottom, and 34 is the height this view loses when the keyboard opens (874 → 840).
        //
        // The test used to sit below `view.layoutIfNeeded()`, which is the line that applies the new
        // view height. So by the time it ran, the bound it compares against had ALREADY moved: the
        // reader was still at the old bottom, the bound was 34 further down, and a reader who really
        // was at the bottom failed the test by exactly that. Failing it drops the pass into the
        // lockstep branch, which shifts by the change in CLEARANCE (290) and knows nothing about the
        // 34 the viewport lost — 2596 + 290 = 2886 against a true bound of 2920. That is the whole
        // defect, and it reproduces the two logged numbers to the point.
        //
        // The comment below still calls this "pre-change geometry", which is exactly what it was
        // meant to be; it had simply stopped being asked before the change.
        let oldYOffset = collectionView.contentOffset.y
        let wasScrolledToBottom = oldYOffset >= maxContentOffsetY - Self.atNewestTolerance

        view.layoutIfNeeded()   // theirs: the guide's frame is current before it is read

        let bottom = bottomClearance
        let top = topOverlayHeight + bottomAlignShortfall(bottomClearance: bottom)
        let safe = collectionView.safeAreaInsets
        let oldInsets = collectionView.contentInset
        // ⛔ THE ADJUSTED BOTTOM, CAPTURED BEFORE ANYTHING MOVES. This — not `contentInset.bottom` —
        // is the number that decides where the list actually ends, and the only honest input to the
        // lockstep shift below. See the note at the shift for what reading the raw inset cost.
        let oldAdjustedBottom = collectionView.adjustedContentInset.bottom
        var newInsets = oldInsets
        // ⛔ THEIRS, VERBATIM, AND THE `min()` THAT USED TO BE HERE IS GONE. The subtraction exists
        // for exactly one reason: `contentInsetAdjustmentBehavior = .always` (see `viewDidLoad`) adds
        // `collectionView.safeAreaInsets.bottom` back, so subtracting the SAME number leaves the
        // adjusted inset equal to the clearance — whatever the safe area happens to say this frame,
        // and whichever way it is wrong. Clamping the subtrahend to the window's value broke that
        // cancellation in both directions: where the hosted safe area COLLAPSES (his diag log,
        // `SAFE v=0 w=34`) the clamp picks the same 0 and changes nothing, and where it SPIKES —
        // 34 → 0 → 34, once 83, recorded in this file from the same logs, and by a full bar height
        // whenever SwiftUI owns the bottom — the clamp leaves the excess in the list as phantom
        // clearance. It defended a direction that never needed defending and injected error in the
        // one that did. The bar's own numbers still clamp to the window (`restSafeBottom`), because
        // a bar is placed at an absolute position; an inset is a difference, and differences cancel.
        newInsets.bottom = bottom - safe.bottom
        newInsets.top = top

        // Step 1: pre-change geometry — captured above, before `view.layoutIfNeeded()`. Theirs,
        // verbatim: `isScrolledToBottom` against the LIVE bound, 5pt tolerance. This used to be asked
        // against a stored clearance because SwiftUI's safe area could move the live bound before the
        // guide did; the list ignores the keyboard safe area now (`.ignoresSafeArea(.keyboard)` in
        // ThreadView), so nothing but this method moves the bound and the stored copy was one more
        // thing to keep in step. What it does still have to be asked before is the LAYOUT — see the
        // note where it is now taken.

        // ⚠️ THE RAW TEST IS THE ADJUSTED TEST, and a previous attempt to "fix" that added a second
        // term that could never fire. `oldAdjustedBottom` is read from the LIVE safe area, so it is
        // `oldInsets.bottom + safe.bottom`; the new adjusted bottom is `bottom` by construction. Their
        // difference is therefore `(bottom - safe.bottom) - oldInsets.bottom`, which is exactly the
        // raw bottom delta below, character for character. There is no pass where the adjusted bottom
        // moves and the raw one does not. Do not add that term back.
        let didChangeInsets = abs(oldInsets.top - newInsets.top) > 0.5 || abs(oldInsets.bottom - newInsets.bottom) > 0.5
        // Step 2: the insets, with UIScrollView's implicit offset shift cancelled.
        UIView.performWithoutAnimation {
            if didChangeInsets {
                let keep = collectionView.contentOffset
                RxTrace.log("updateInsets top \(oldInsets.top)->\(newInsets.top) bottom \(oldInsets.bottom)->\(newInsets.bottom) y=\(keep.y)")
                reopenLog("insets top \(oldInsets.top)->\(newInsets.top) bottom \(oldInsets.bottom)->\(newInsets.bottom) y=\(keep.y) held=\(Date() < landingHoldUntil) appeared=\(isViewCompletelyAppeared)")
                collectionView.contentInset = newInsets
                if collectionView.contentOffset != keep { collectionView.setContentOffset(keep, animated: false) }
            }
            // The INDICATOR keeps the real top: the shortfall is padding, not content it should
            // pretend exists.
            collectionView.verticalScrollIndicatorInsets = UIEdgeInsets(top: topOverlayHeight, left: 0,
                                                                        bottom: newInsets.bottom, right: 0)
        }

        // Owner audit 2026-10-06 chat #36: the last pass's clearance, for voiding a debt below.
        let clearanceBeforePass = lastPassClearance
        lastPassClearance = bottom

        // Theirs: `guard didChangeInsets else { return }`.
        // ⛔ PLUS AN OWED SHIFT — owner audit 2026-10-06 chat #36. A send hold or a context menu
        // stands down AFTER the insets are written, and the debt is kept in `lastAppliedClearance`,
        // but with the insets already at their target no later pass ever got past this gate to pay
        // it: a bottom reader kept a blank band under the last row, a history reader jumped by the
        // whole debt at the next unrelated inset change. While `owedShiftAtOffset` is set the pass
        // goes on, and the first one after the stand-down ends pays it.
        guard didChangeInsets || owedShiftAtOffset != nil else { return }
        // A debt only stands while the reader is exactly where the stand-down left them. If anything
        // moved them since (the send glide, a jump, their own finger) that move settled it, and only
        // the change since the last pass is still owed.
        if let at = owedShiftAtOffset, abs(oldYOffset - at) > 0.5 {
            owedShiftAtOffset = nil
            lastAppliedClearance = clearanceBeforePass
            guard didChangeInsets else { return }
        }

        // Step 3. Theirs: the finger owns the offset while it drags the keyboard down. UIKit moves the
        // content itself there, so nothing is owed and the clearance is banked.
        if collectionView.isDragging {
            // ⛔ Owner audit 2026-10-06 chat #37: this used to bank for ANY drag, so a reader resting
            // a finger at the newest message while the composer grew (a reply banner, a mention list,
            // the pinned bar) was left with the newest row under the composer and nothing to re-pin
            // it. A history reader keeps "position held", as before. A reader who was at the bottom
            // of an ordinary drag (not the keys under a finger) is owed the growth, and is pinned
            // once the scroll comes to rest if they are still within it (`payOwedBottomPin`).
            if fingerDrivenHeight == nil, wasScrolledToBottom {
                let grew = bottom - (lastAppliedClearance ?? oldAdjustedBottom)
                if grew > 0.5 { owedBottomPin = (owedBottomPin ?? 0) + grew }
            }
            lastAppliedClearance = bottom
            owedShiftAtOffset = nil
            return
        }
        // ⛔ AND THE SYSTEM OWNS IT DURING A FULL-PAGE SCREENSHOT CAPTURE. Every other offset writer in
        // this file stands down on that clock and this one did not, so the capture's own scroll could
        // be walked by the lockstep below while it was in progress.
        // Ours additionally: a send glide or a jump is a programmatic animated scroll that already
        // knows where it is going, and `scrollViewDidEndScrollingAnimation` lands it. Theirs has no
        // glide (a sent row appears and the list is simply at the bottom), so it has nothing to
        // protect here; ours does, and a lockstep shift landing mid-glide would leave the glide
        // short of the newest message. Deceleration is NOT guarded any more — theirs writes through
        // it, and so does this.
        // ⛔ A CHAT THAT IS ONLY A CARD NEVER "LANDS" (owner 2026-11-02, an empty channel: the card
        // went under the keyboard, then sat high after it closed). The first land needs rows, so with
        // none this gate kept the card still while the keyboard moved. It stays on the composer.
        let cardOnly = currentIds.isEmpty && historyHeaderHost != nil
        guard didFirstLand || cardOnly, !sendAnimating, !programmaticScrollAnimating else { return }
        // ⛔ AND A SEND THAT HAS STARTED BUT NOT LANDED — owner, 2026-08-26: "when I tap Send the
        // previous messages move down underneath the composer first, and only afterward does the
        // message list scroll back up".
        //
        // `sendAnimating` covers the glide, but the glide is not the first thing that happens.
        // `ThreadView.send()` clears the input and dismisses the reply banner FIRST, synchronously,
        // over its own 0.2s animation — and only then does the optimistic row reach the repo. So for
        // those 0.2s the composer is shrinking by the banner's ~54pt with no new row in sight: the
        // clearance drops, the list is pinned to the bottom, and the content dutifully follows the
        // composer DOWN. Then the row lands and the glide carries it back UP. Two moves where the
        // reader should see one, and the first of them is backwards.
        //
        // So the list holds its offset from the moment a send begins until its row lands. The
        // clearance and the insets still update on every pass above — only the offset write waits,
        // and the glide then makes the single move to the new bottom.
        //
        // ⚠️ IT MUST TIME OUT. A send that fails validation, or is swallowed anywhere between the
        // tap and the repo, would otherwise leave the offset frozen for the rest of the sitting.
        // `sendHoldUntil` is a deadline, not a flag.
        guard Date() >= sendHoldUntil else {
            // Chat #36: owed, and a pass is booked for the deadline, because a send whose row never
            // lands (and so never glides) leaves nothing else to come back.
            noteOwedShift()
            scheduleOwedShiftPass(at: sendHoldUntil)
            return
        }

        // Step 4. Plain writes, outside the wrapper. Inside the keyboard's block they ride the keys;
        // anywhere else (composer growth, the pinned bar) they land at once, as theirs do.
        // ⛔ A CONTEXT MENU IS UP: CHANGE THE INSETS, MOVE NOTHING. Theirs, verbatim, in this
        // exact position in `updateContentInsets`:
        //
        //     } else if isPresentingContextMenu {
        //         // Do nothing
        //     }
        //
        // His report: keyboard open, long-press a message, and the chat scrolls. It is not the menu
        // that scrolls it — it is the KEYBOARD WE DISMISS to make room for the menu. That posts a
        // hide notification, the clearance drops by the keyboard's height, and the lockstep shift
        // walks the list. Meanwhile the menu's lifted snapshot is anchored to the frame the bubble
        // had BEFORE any of that, so the preview sits still while the conversation slides out from
        // under it.
        //
        // ⚠️ The flag has to be armed BEFORE the keyboard is asked to leave, or this guard is not
        // in place when the notification arrives — see `presentCustomMenu`.
        if contextMenuVisible {
            // Nothing — and the clearance is deliberately NOT banked, so the change is still owed when
            // the menu closes and the keyboard comes back. In practice the two net out.
            // Chat #36: and marked owed, so it is paid when the menu ends (see `customMenuDidEnd`).
            noteOwedShift()
        } else if wasScrolledToBottom || cardOnly {
            // Theirs, verbatim: "If we were scrolled to the bottom, don't do any fancy math. Just
            // stay at the bottom."
            let bound = maxContentOffsetY
            if abs(collectionView.contentOffset.y - bound) > 0.5 {
                collectionView.setContentOffset(CGPoint(x: 0, y: bound), animated: false)
            }
            lastAppliedClearance = bottom
            owedShiftAtOffset = nil   // chat #36: paid
        } else if reassertLandingIfHeld() {
            // Inside the landing hold: the row the chat opened on goes back to its place instead of
            // following the composer's clearance (owner, 2026-10-07: the reopen jump). The lockstep
            // rule below is for a reader who is in the chat, not one who is still arriving.
            lastAppliedClearance = bottom
            owedShiftAtOffset = nil
        } else if isViewCompletelyAppeared {
            // ⛔ THEIR `isViewCompletelyAppeared` GATE, on the lockstep branch only, exactly where
            // theirs sits. During a push, a pop, or the return from a pushed screen the geometry is
            // still settling and an offset written from it is written from nothing.
            //
            // Theirs: "shift the content in lockstep with the keyboard, up to the limits of the
            // content bounds." Their delta is the bottom inset's, and for them the two are the same
            // number.
            //
            // ⛔ OURS IS THE CHANGE IN CLEARANCE, AND THIS IS THE BUG THE SCROLLED-UP READER WAS
            // FEELING. An inset delta — raw or adjusted, they are the same number — measures the
            // wrong thing here: `oldInsets.bottom` was written against the safe area of an EARLIER
            // pass while `safe.bottom` is read now, so when SwiftUI flaps the hosted safe area at the
            // focus instant of every open (34 → 0 → 34) the difference comes out as
            // `Δclearance − Δsafe`. The clearance did not change, the list did not move, and a
            // scrolled reader was shifted by the flap anyway — once per open and once per close.
            //
            // The clearance is what the reader actually has under the last bubble, it is the same
            // number in every pass whatever the safe area is doing, and after the plain subtraction
            // it is exactly what the adjusted inset equals. `lastAppliedClearance` also carries a
            // debt forward when an earlier pass stood down, so a shift swallowed by the send hold or
            // a context menu is still owed rather than lost to the edge-triggered gate above.
            //
            // A reader at the newest message never saw any of this: they take the branch above, which
            // re-pins to a bound that did not move. It is only ever visible to a reader who has
            // scrolled away from the bottom — which is why the chat looks correct the moment it is
            // opened, and why it did not stay correct once he had scrolled.
            let previous = lastAppliedClearance ?? oldAdjustedBottom
            let clearanceChange = bottom - previous
            if abs(clearanceChange) > 0.5 {
                let want = clampOffset(oldYOffset + clearanceChange)
                reopenLog("MOVER composer clearance \(String(format: "%.1f", clearanceChange)) moves y \(String(format: "%.1f", collectionView.contentOffset.y)) -> \(String(format: "%.1f", want)) (hold over)")
                if abs(collectionView.contentOffset.y - want) > 0.5 {
                    collectionView.setContentOffset(CGPoint(x: 0, y: want), animated: false)
                }
            }
            lastAppliedClearance = bottom
            owedShiftAtOffset = nil   // chat #36: paid
        }
    }

    // MARK: Owed inset shifts (owner audit 2026-10-06, chat #36 and #37)

    /// Set while an inset pass stood down with a shift still owed: the offset the reader was left at.
    /// See the gate in `updateInsets`. Cleared when paid, voided when the reader is moved by anything.
    private var owedShiftAtOffset: CGFloat?
    /// `bottom` as the previous `updateInsets` pass computed it, for voiding a debt (chat #36).
    private var lastPassClearance: CGFloat?
    private var owedShiftPassBooked = false
    /// Chat #37: composer growth a reader at the newest message was owed while a finger was down.
    private var owedBottomPin: CGFloat?

    private func noteOwedShift() {
        if owedShiftAtOffset == nil { owedShiftAtOffset = collectionView.contentOffset.y }
    }

    /// One pass, booked for the moment a stand-down ends. Booked once; an earlier pass that pays the
    /// debt makes this one a no-op.
    private func scheduleOwedShiftPass(at deadline: Date) {
        guard !owedShiftPassBooked else { return }
        owedShiftPassBooked = true
        let wait = max(0, deadline.timeIntervalSinceNow) + 0.01
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.owedShiftPassBooked = false
            guard self.owedShiftAtOffset != nil else { return }
            UIView.performWithoutAnimation { self.updateInsets() }
        }
    }

    /// Chat #37, at scroll rest: a reader who was at the newest message when the composer grew under
    /// their finger, and is still within that growth of the bottom, is put back at the bottom. A
    /// reader who scrolled further up has chosen a place and is not touched.
    private func payOwedBottomPin() {
        guard let grew = owedBottomPin else { return }
        owedBottomPin = nil
        guard didFirstLand, !isDisappearing, !isUpdatingInsets, !contextMenuVisible,
              !collectionView.isTracking, !collectionView.isDragging, !collectionView.isDecelerating,
              !sendAnimating, !programmaticScrollAnimating, Date() >= sendHoldUntil else { return }
        let bound = maxContentOffsetY
        let y = collectionView.contentOffset.y
        guard y < bound - 0.5, y >= bound - Self.atNewestTolerance - grew else { return }
        UIView.performWithoutAnimation {
            collectionView.setContentOffset(CGPoint(x: 0, y: bound), animated: false)
        }
        lastStableOffset = bound
    }

    /// ThreadView bumps this the instant Send is tapped, BEFORE it clears the input and the reply
    /// banner. That ordering is the whole point: the hold has to be in place before the composer
    /// starts shrinking, which is the first thing a send does.
    func noteSendTick(_ t: Int) {
        guard t != lastSendTick else { return }
        let firstObservation = lastSendTick == 0 && t != 0
        lastSendTick = t
        // Adopting a mid-flight tick on (re)attach is not a send — the same rule `noteMenuActionTick`
        // follows, and for the same reason: a controller rebuilt while a chat is open would
        // otherwise freeze its offset for no reason.
        guard !firstObservation || t == 1 else { return }
        // 0.45s: the banner's dismissal is 0.2s and the optimistic row normally lands well inside
        // that. The rest is slack for a slow frame, and it is cleared early the moment the row
        // arrives, so the deadline is only ever reached by a send that never landed at all.
        sendHoldUntil = Date().addingTimeInterval(0.45)
    }

    /// SwiftUI's measurement of whatever IT draws at the bottom — the selection toolbar, the search
    /// bar, the blocked / message-request / muted notices, the announcements bar. Not the composer:
    /// that is this controller's own view and its container is the truth.
    ///
    /// ⛔ THE OLD `h > 30` GUARD IS GONE, AND IT HAD TURNED INTO A LATCH. It was written when the
    /// composer was SwiftUI's, to reject a transient near-zero from the reader mid-transition. Since
    /// the composer moved here, the slot the reader measures is a zero-height spacer, so every
    /// honest report (1pt at rest, 14 with the keyboard up) was rejected and the value froze — at 0
    /// for a whole session, or at the height of an @-mention popup that had once passed the test and
    /// then closed. Anything reading it got a number belonging to another moment.
    ///
    /// The report is ignored while our own bar is on screen, and taken at face value when it is not,
    /// which is exactly when it is the only source there is.
    func setComposerBarHeight(_ h: CGFloat) {
        if let bar = composerBar, !bar.isHidden { return }
        guard abs(h - composerBarH) > 0.5 else { return }
        composerBarH = h
        updateInsets()
    }

    // The floating date pill normally sits just under the nav bar. When a pinned-message bar is showing,
    // the list runs UNDER it, so the pill would hide behind the pin â€” drop it below the bar, and reserve
    // the same space at the visual top of the list.
    func setTopOverlayHeight(_ h: CGFloat) {
        // CHANGE DETECTION FIRST. This is called from every SwiftUI body pass â€” including the ones
        // scrolling itself causes, via the isAtBottom binding. Without this guard it ran on every pass of
        // every scroll, and the work it armed was paid back at finger-lift: a full re-measure and
        // reconfigure of every visible cell for a value that had never changed. That was the split-second
        // jump at the end of a scroll. The pinned bar's height changes when someone pins or unpins a
        // message, and that is the only time any of this should run.
        guard abs(h - topOverlayHeight) > 0.5 else { return }
        topOverlayHeight = h
        datePillTop?.constant = 6 + h
        updateInsets()
        layoutHeaderBlur(animated: true)   // pin / unpin changes how far the header blur reaches
    }

    // MARK: - Keyboard
    //
    // The whole keyboard story, and it is now this short. The newest message sits at
    // -adjustedContentInset.top; the keyboard grows that inset by its own height; so a reader who is at the
    // newest message moves by exactly the keyboard height, riding the keyboard's own duration and curve
    // (curve 7 is the private keyboard curve) so the bubbles track it frame for frame instead of snapping.
    // A reader in history is not moved at all, and does not need to be.
    //
    // MARK: - Lifecycle

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        endSendFlight()   // a send still flying lands at once; its row shows
        // ⛔ BEFORE `isDisappearing` GOES UP, because `reportReadingPosition` refuses to run once it
        // is. Leaving the chat is the last honest moment to record where this reader is, and it was
        // the other half of the stale-position bug: a reader who scrolled up and then walked straight
        // out never settled, so the store kept whatever mid-scroll row was written on the way.
        reportReadingPosition()
        // THE ROW THIS READER IS LOOKING AT, for the return trip. `reportReadingPosition` writes the
        // same measurement to the on-disk store, but only for a reader who is NOT at the newest —
        // that store answers "where should this chat open next time", which is a different question
        // from "put this screen back exactly as it was". This one is kept for any reader, in memory,
        // and is what `restoreRecordedDistance` reaches for first.
        anchorOnDisappear = isAtNewest ? nil : viewportAnchor()
        // ⛔ THE MENU DOES NOT OUTLIVE THE SCREEN. Its overlay is a subview of the WINDOW, retained by
        // the window rather than by this controller, and nothing here used to touch it. So if the
        // chat was replaced while a menu was up — tapping an incoming-message banner, answering a
        // call, any programmatic pop — the blur, the lifted bubble and the card were left sitting on
        // top of the NEW screen, with a full-screen catcher swallowing every touch until the user
        // tapped once to clear it. The bubble the menu lifted from also stays hidden, so it comes
        // back blank.
        //
        // Theirs does exactly this, in this method: `dismissMessageContextMenu(animated: false)`.
        dismissCustomMenu(animated: false)
        // Owner audit 2026-10-06 chat #36/#37: a debt owed to this visit's geometry is not carried
        // into the return; `restoreRecordedDistance` owns the reader on the way back in.
        owedShiftAtOffset = nil
        owedBottomPin = nil
        isDisappearing = true
        isViewCompletelyAppeared = false   // theirs, same method
    }

    /// The topmost row of the viewport and where it sits — but measured against the CONTENT OFFSET
    /// alone, not against the viewport edge.
    ///
    /// ⛔ THE INSET MUST NOT APPEAR IN THIS PAIR — his report, 2026-09-16: open the keyboard, open an
    /// image, scroll the image down to close it, and the chat comes back to where it sat while the
    /// keyboard was still up.
    ///
    /// ⚠️ THE IMAGE VIEWER IS NOT INVOLVED. When this was written the list was inverted, so
    /// `adjustedContentInset.top` was visually the BOTTOM edge and the keyboard grew it by its own
    /// height. The list has been top-down since 2026-08-25: the keyboard now grows the BOTTOM inset
    /// (see the Keyboard note above), and the rule stands for the same reason, an inset in the pair
    /// carries the keyboard into the restore. `reportReadingPosition` measures its pair against `contentOffset.y + inset.top`
    /// because it answers a different question — "where should this chat open next time", a place in
    /// the conversation. This pair answers "put this screen back exactly as it was", and it is
    /// captured in `viewWillDisappear`, which fires while the keyboard is STILL UP: opening an image
    /// dismisses the keyboard immediately afterwards. Replaying an inset-relative pair into a
    /// viewport whose inset has since collapsed re-derives the offset a keyboard-height away, which
    /// is exactly the distance he reported. Any screen that takes the keyboard with it on the way out
    /// does this — a profile push, a pushed media page — the image viewer is just where he met it.
    ///
    /// Measured this way the pair carries no geometry with it: the restore puts the row back at the
    /// same CONTENT position, `updateInsets()` owns the keyboard on the way back in as it does on
    /// every other path, and a reader in history is not moved at all — which is the rule the keyboard
    /// note states. When nothing moved while we were away the restore resolves to the offset already
    /// on screen and `applyRestoredOffset` declines it.
    private func viewportAnchor() -> ChatReadingPosition? {
        guard let ip = viewportIndexPaths().first,
              let id = dataSource.itemIdentifier(for: ip),
              let attr = collectionView.layoutAttributesForItem(at: ip) else { return nil }
        return ChatReadingPosition(rowId: id, offsetFromTop: attr.frame.minY - collectionView.contentOffset.y)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // A push that was cancelled never reached viewDidAppear; the bar is shared with the chat list.
        detachHeaderEdgeEffectForTransition()
        // Only once we are REALLY gone: an interactive pop that the user cancels runs
        // willDisappear then appears again, and viewDidAppear re-hooks on the way back in.
        unhookPopGesture()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        // Registered once, not on every appearance (the `ChatListTable` rule): re-registering makes
        // the bar re-decide standard vs scroll-edge while it is already animating a pop, a flicker
        // for no gain. `didMove(toParent:)` does the real registration; this catches a parent chain
        // that was not complete at that moment.
        if collectionView.window == nil { registerAsContentScrollView() }
        isDisappearing = false
    }

    // ⛔ THE BAR WATCHES THIS LIST — owner, 2026-09-24, screenshot of the chat header: a full-width
    // grey-to-purple wash with a hard bottom edge, where the reference app shows bare glass with a
    // soft scroll-edge fade. The wash was a material forced onto the bar (`ThreadView`'s
    // `.toolbarBackground(.visible)` plus per-item appearances in `ChatNavigationItem`), and it had
    // been forced because of the 2026-09-16 report that the header opened clear and snapped to
    // glass late. That lateness was THIS registration missing. A navigation bar decides its
    // scroll-edge look by watching a scroll view; SwiftUI registers its own `List` for that, but
    // this collection view lives in a representable, where UIKit's own discovery (first subview of
    // the page) cannot see it through the hosting view. With nothing to watch, the bar sat on its
    // clear state until something later made it re-decide.
    //
    // Same shape as `ChatListTableController.registerAsContentScrollView()`: the page the
    // navigation controller consults is the one directly beneath it, the hosting controller SwiftUI
    // made for `ThreadView`. Walk up to it and register there, and on this controller too in case
    // the page forwards to its child. `.top` only: the bottom edge is our own composer, and its edge
    // effect is hidden on his order (see `viewDidLoad`). Done at both moments the parent chain can
    // complete, and idempotent, so twice costs nothing.
    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        registerAsContentScrollView()
    }

    /// ⛔ AND ONCE MORE WHERE THE CHAIN IS SURE TO BE WHOLE — owner, 2026-09-27: "the header blur
    /// comes late; it arrives only after the chat has fully opened". `didMove(toParent:)` can run
    /// before SwiftUI has put its hosting page under the navigation controller, so the walk above
    /// stops short and registers on a page the bar never asks; `viewWillAppear` then skipped it
    /// because the view already had a window. `viewIsAppearing` is UIKit's own moment for this:
    /// the view is in the hierarchy with its final parents, and the push animation has not drawn a
    /// frame yet. Only on the way in, so a pop never makes the bar re-decide mid-animation.
    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        attachHeaderEdgeEffectForTransition()
        if isMovingToParent || !didRegisterOnAppearing {
            didRegisterOnAppearing = true
            registerAsContentScrollView()
        }
    }
    private var didRegisterOnAppearing = false

    /// ⛔ THE HEADER BLUR FROM THE FIRST FRAME OF THE PUSH — owner, 2026-09-27, twice: "the blur
    /// comes only when the page is 100% open". The navigation bar links itself to a page's list only
    /// when the push has finished: the reference app's list is its controller's own first subview,
    /// so the bar has it before the push starts, while ours is built inside a SwiftUI page during it.
    ///
    /// ⚠️ THE FIRST TRY AT THIS WAS INERT, AND APPLE'S DOCUMENTATION SAYS WHY. It put the
    /// interaction on an empty, clear view laid over the header. The edge effect's shape is made by
    /// the container's DESCENDANTS ("labels, images, glass views, and controls"), and that view had
    /// none, so it drew nothing. The container that does hold the header's elements, the back
    /// button, the title view and the call buttons, is the navigation bar itself. The interaction
    /// goes on the bar from `viewIsAppearing` (before the push draws its first frame) and comes off
    /// in `viewDidAppear`, when the bar's own link to this list has taken over.
    private var pushEdgeInteraction: UIScrollEdgeElementContainerInteraction?

    private func attachHeaderEdgeEffectForTransition() {
        guard pushEdgeInteraction == nil, let bar = navigationController?.navigationBar,
              let list = collectionView else { return }
        let interaction = UIScrollEdgeElementContainerInteraction()
        interaction.scrollView = list
        interaction.edge = .top
        bar.addInteraction(interaction)
        pushEdgeInteraction = interaction
    }

    private func detachHeaderEdgeEffectForTransition() {
        guard let interaction = pushEdgeInteraction else { return }
        interaction.view?.removeInteraction(interaction)
        pushEdgeInteraction = nil
    }

    private func registerAsContentScrollView() {
        guard isViewLoaded, let list = collectionView else { return }
        setContentScrollView(list, for: .top)
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        if page !== self { page.setContentScrollView(list, for: .top) }
    }

    /// ⛔ AND KEPT, EVERY LAYOUT, UNTIL THE CHAT HAS APPEARED — owner, 2026-09-27, the header blur
    /// still arriving after the open on a build that registers in `viewIsAppearing`. Registering once
    /// is not enough if the page's answer is replaced afterwards: SwiftUI's hosting page manages its
    /// own content scroll view and can write it again during its first update passes, which are inside
    /// the push. The bar then has nothing of ours to watch until something later makes it re-decide.
    /// So each layout pass of the arrival asks the page what it currently answers and puts ours back
    /// if it is not the list. A getter and a compare per pass, and nothing at all once appeared.
    private func keepContentScrollViewRegistered() {
        guard !isViewCompletelyAppeared, didRegisterOnAppearing, let list = collectionView else { return }
        var page: UIViewController = self
        while let up = page.parent, !(up is UINavigationController), !(up is UITabBarController) {
            page = up
        }
        if page.contentScrollView(for: .top) !== list || contentScrollView(for: .top) !== list {
            registerAsContentScrollView()
            navigationController?.navigationBar.setNeedsLayout()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        detachHeaderEdgeEffectForTransition()   // the bar's own link has the list now
        isDisappearing = false
        isViewCompletelyAppeared = true   // theirs, same method — the lockstep may run from here on
        // The right-hand pane: the tab bar's frame is only answerable once we are in the window, so
        // the floor is asked again now (`restFloor`). Never set on an upright iPhone.
        if liftsOverTabBar { view.setNeedsLayout() }
        collectionView.isPrefetchingEnabled = true     // re-enable after the jank-sensitive first presentation
        // Owner audit 2026-10-06 chat #5: a keyboard that went down WHILE the chat was leaving (a
        // swipe-back that was cancelled, a profile or photo pushed with the keys up) posted its hide
        // into `isDisappearing`, and both hide handlers refuse it there. Nothing else lowers the
        // guide (the floor stands down while it reads "up", the system feeder only raises), so the
        // composer floated a keyboard's height up until the next open and close. Reconciled here,
        // once, on the way back in: no text field holds focus, so no keyboard is on screen. A field
        // that does hold focus is left alone; its keyboard is up, or its show is on the way.
        if keyboardIsUp || dockedBand > 0, !windowHasTextFocus() {
            UIView.performWithoutAnimation { settleKeyboardAtRest() }
        }
        updateInsets()
        // ⛔ AND CATCH UP ON WHATEVER MOVED WHILE THE GATE WAS SHUT. `updateInsets` is EDGE-TRIGGERED
        // (`guard didChangeInsets`), so a bottom change that landed during the return transition —
        // the keyboard restoring, the composer container getting its real frame — wrote the insets and
        // then found the lockstep branch closed by `isViewCompletelyAppeared`. The call above cannot
        // recover it: by now the insets already equal what they should be, nothing "changed", and it
        // returns at once. A scrolled-up reader would be left behind the keyboard with nothing in the
        // app able to notice, because the two other correctors only speak for a reader at or beyond
        // the newest message. So the one moment we know we stood down while the ground moved is the
        // moment to put the reader back where they were.
        // ⛔ NOT ON THE OPEN ITSELF (owner, builds 842/843, the reopen jump). The distance is recorded
        // at the land and not again when a row below the reader takes its real height, so on the
        // first appearance `maxContentOffsetY - distance` moved a just-restored reader by that growth,
        // with no hold behind it. Inside the hold the landing is the position; the distance is only
        // for coming back from a pushed screen.
        if reassertLandingIfHeld() { anchorOnDisappear = nil } else { restoreRecordedDistance() }
        // Swiping back with the KEYBOARD UP: dismiss the keyboard the moment the pop gesture begins, so the
        // transition runs against a settled layout instead of fighting a live keyboard teardown.
        if !popGestureHooked, let pop = navigationController?.interactivePopGestureRecognizer {
            pop.addTarget(self, action: #selector(popGestureChanged(_:)))
            hookedPopGesture = pop
            popGestureHooked = true
        }
    }

    /// Whether any text input in this window is first responder — the composer, or a SwiftUI field
    /// such as the in-chat search, whose UITextField sits in the same window. Chat #5's test for "a
    /// keyboard may honestly be up". Walked once per appearance, never per frame.
    private func windowHasTextFocus() -> Bool {
        guard let win = view.window else { return false }
        func focused(_ v: UIView) -> Bool {
            if v.isFirstResponder, v is UITextInput { return true }
            return v.subviews.contains(where: focused)
        }
        return focused(win)
    }

    /// Release the nav controller's pop recognizer — see `hookedPopGesture`. Safe to call twice.
    private func unhookPopGesture() {
        hookedPopGesture?.removeTarget(self, action: nil)
        hookedPopGesture = nil
        popGestureHooked = false
    }

    deinit {
        // Belt for the case the controller dies without a disappear pass.
        hookedPopGesture?.removeTarget(self, action: nil)
        if let captureObserver { NotificationCenter.default.removeObserver(captureObserver) }
    }

    @objc private func popGestureChanged(_ g: UIGestureRecognizer) {
        switch g.state {
        case .began:
            // "Is the keyboard up" is the band, not the safe area: the list ignores the keyboard's
            // safe area (ThreadView's `.ignoresSafeArea(.keyboard)`), so the old `safeAreaInsets
            // .bottom > 100` test could never be true and the keyboard stayed up through the pop.
            //
            // ⛔ NO LONGER CLOSED HERE — owner 2026-11-17, build 1212 watchdog kill (0x8BADF00D,
            // 10 s): the main thread was inside this endEditing, from this very callback
            // (symbolicated: popGestureChanged -> ComposerTextView.resignFirstResponder -> keyboard
            // tracking -> hosting-view layout), with the chat open, the network off and the
            // keyboard up. Tearing the keyboard down from inside the pop's first gesture event, while
            // the interactive transition is starting, is what hung. The keyboard now stays with the
            // chat during the swipe and goes when the chat leaves the window, as UIKit does by
            // itself; a cancelled swipe simply keeps it.
            break
        case .ended, .cancelled, .failed:
            // ⛔ ONE RUNLOOP LATER, OR IT DOES NOTHING. `updateInsets` refuses to run while the pop
            // recogniser is in any state but `.possible` or `.failed` — the reference's own rule —
            // and at the moment this fires the state IS `.ended` or `.cancelled`. So the repair
            // this line exists for has never run for a completed or cancelled swipe-back. By the
            // next turn the recogniser is back to `.possible` and the call lands.
            DispatchQueue.main.async { [weak self] in
                UIView.performWithoutAnimation { self?.updateInsets() }
            }
        default:
            break
        }
    }

    // Rotation / size change. The reader is held by the same anchor mechanism as everything else: capture
    // where their nearest-to-origin visible row sits, re-measure at the new width, put it back.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        guard didFirstLand else { return }
        let wasAtNewest = isAtNewest
        // ⛔ BOTTOM-BIASED, and an earlier comment here claimed the opposite. The reference app does
        // route a size transition through its own path rather than the load-type bias — but that path
        // is not bias-neutral, it is explicitly bottom-aligned: `setScrollActionForSizeTransition`
        // re-pins the LAST visible interaction with `alignment: .bottom` (and short-circuits to the
        // bottom of the load window when the recorded distance is under 50). Anchoring the top-most
        // row here was the opposite end of the viewport from theirs.
        let anchors = wasAtNewest ? [] : continuityAnchors(relativeToTop: false)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            guard let self else { return }
            self.collectionView.layoutIfNeeded()   // the width-change re-measure ran in viewWillLayoutSubviews
            if wasAtNewest { self.perform(.newest(animated: false)) }
            else { self.verifyAnchor(anchors) }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // Theirs: debounced, last-only, 0.01s — "when performing an interactive dismiss, safe area
        // updates rapidly in quick succession, which causes this method to go haywire, recomputing
        // insets a few times and incorrectly determining that it needs to scroll as a result." The
        // keyboard itself never comes through here any more; it comes through the layout pass the
        // guide dirties, which is synchronous. This path is for rotation and the bars.
        //
        // ⛔ THE BAR'S REST POSITION IS WRITTEN HERE TOO, at once. The composer is usually handed
        // over BEFORE the view is in a window, when the safe area still reads 0, and the rest
        // position depends on it (the pill sinks `composerRestDip` below the safe-area line). Until
        // this ran, nothing re-placed the bar when the real inset arrived — his 2026-08-26 report:
        // the composer sat ON the screen edge, inside the home-indicator band, until the first
        // keyboard event happened to rewrite the constraint.
        //
        // ⛔ ON iOS 26, WITHOUT ANIMATION AND LAID OUT ON THE SPOT. Theirs, verbatim in intent:
        // "Workaround for iOS 26 animating bottom bar getting in its final position during view
        // presentation animation." The safe area lands inside the push, and a bare constraint
        // write there rides the push's transaction — the bar visibly slides into place.
        // ⚠️ THE STAND-DOWN THAT USED TO BE HERE IS GONE WITH THE MACHINERY IT PROTECTED. It skipped
        // this re-place while an announced keyboard animation was running, because our own block was
        // walking the bar at the same time and the two disagreed. There is no announced animation any
        // more — UIKit owns the guide and the bar is constrained to it — so there is nothing to stand
        // down for, and the flag that expressed it (`let presenting = false`) has been deleted rather
        // than left hard-wired with a dead branch behind it.
        if #available(iOS 26, *) {
            UIView.performWithoutAnimation {
                positionBottomBar()
                syncBottomBarGeometry()
                view.layoutIfNeeded()
            }
        } else {
            positionBottomBar()
            syncBottomBarGeometry()
        }
        safeAreaInsetsWork?.cancel()
        // Theirs: safe-area changes go through a last-only 0.01s debounce, because "when performing an
        // interactive dismiss, safe area updates rapidly in quick succession, which causes this method
        // to go haywire". The bar has already been re-placed synchronously above; this is only the
        // inset half, debounced exactly as theirs is.
        let work = DispatchWorkItem { [weak self] in
            self?.updateInsets()
            // The bars have landed: this is the moment the first landing's top inset becomes real.
            self?.repinIfTopInsetArrived()
        }
        safeAreaInsetsWork = work
        let delay = 0.01   // theirs: a 0.01s last-only debounce, nothing more
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        keepContentScrollViewRegistered()   // 2026-09-27: the header blur, see that method
        // Keep the registration's width pin fresh: cells configured during this pass read hostWidth.
        if collectionView.bounds.width > 0 { hostWidth = collectionView.bounds.width }
        // Width change (rotation / split view): every measured height is width-dependent â€” drop and
        // re-measure, and RECONFIGURE the on-screen cells so their hard width pin updates. Position is
        // restored by viewWillTransition's anchor, which brackets this.
        let w = collectionView.bounds.width
        if w > 0, measuredWidth > 0, w != measuredWidth {
            remeasureAll(width: w, reseedRenderedHeights: true)
        }
    }

    /// Drop every measured height and plan, re-measure at `w`, and reconfigure the on-screen cells.
    /// Run by a width change and by a text-size change: both make every number measured before them
    /// untrue.
    private func remeasureAll(width w: CGFloat, reseedRenderedHeights: Bool) {
        // Owner audit 2026-10-06 chat #55: the return anchor taken when a screen was pushed over
        // this chat. Its row is usually cut by the top edge (a negative `offsetFromTop`), and those
        // points belong to the row's OLD height: a rotation or text-size change while covered can
        // shrink the row below the cut, and the restore then put it wholly off screen with another
        // row in its place. Rescaled below so the same SHARE of the row stays above the edge.
        let pendingAnchor = anchorOnDisappear
        let anchorOldHeight: CGFloat? = pendingAnchor.flatMap { a in
            dataSource.indexPath(for: a.rowId).flatMap { collectionView.layoutAttributesForItem(at: $0)?.frame.height }
        }
        heights.removeAll(keepingCapacity: true)
        sizerRefused.removeAll()
        renderedHeights.removeAll()   // a rendered height is only true at the width it rendered at
        // ...so the store is re-read for the NEW width (not for a new text size: what it holds was
        // rendered at the old one).
        if reseedRenderedHeights { seededRenderedHeights = false }
        // A plan is only true at the width it was planned at, for the same reason.
        planStore.invalidateAll()
        for id in currentIds { heights[id] = measure(id, width: w) }
        estimatedIds.removeAll()   // every row was just measured for real
        if let a = pendingAnchor, a.offsetFromTop < 0, let oldH = anchorOldHeight, oldH > 0,
           let newH = heights[a.rowId], newH > 0 {
            anchorOnDisappear = ChatReadingPosition(rowId: a.rowId, offsetFromTop: a.offsetFromTop * newH / oldH)
        }
        measuredWidth = w
        layout.generation += 1
        layout.invalidateLayout()
        let visible = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
        if !visible.isEmpty {
            var snap = dataSource.snapshot()
            // Route-flip split here too (build-542 .ips): a width change can arrive with stale
            // routes, and reconfigure cannot cross cell classes.
            let split = splitByRouteFlip(visible)
            if !split.reconfigure.isEmpty { snap.reconfigureItems(split.reconfigure) }
            queueReload(split.reload, into: &snap)
            dataSource.apply(snap, animatingDifferences: false)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if historyHeaderHost != nil, collectionView.bounds.width != historyHeaderWidth { layoutHistoryHeader() }
        // The first pass with a real size, not the next retry 0.12 s away.
        if headerIsWholeChat, !didReveal, !isUpdatingInsets { placeHistoryHeader() }
        // ⛔ THE WIDTH CHANGE, ASKED AGAIN NOW THAT IT IS REAL — owner audit 2026-10-06 chat #30. In
        // `viewWillLayoutSubviews` the list's constraints have not been applied yet, so on the pass
        // that rotates it still reports the OLD width and the re-measure waited a whole extra pass,
        // with the new width already on screen and every row at its old height (overlaps, gaps).
        // Here the frame is the new one, before the list lays its cells out. The check above stays:
        // it is a no-op whenever this one has already run.
        let laidOutWidth = collectionView.bounds.width
        if laidOutWidth > 0 {
            hostWidth = laidOutWidth
            if measuredWidth > 0, laidOutWidth != measuredWidth {
                remeasureAll(width: laidOutWidth, reseedRenderedHeights: true)
            }
        }
        layoutHeaderBlur()
        // ⛔ THE KEYBOARD'S ONE WRITER, THE REFERENCE APP'S WAY. Their `viewDidLayoutSubviews` calls
        // `inputToolbar.ensureTextViewHeight()` and then `updateContentInsets()` synchronously, and
        // that is their entire keyboard handling: when the keyboard moves, UIKit changes
        // `view.keyboardLayoutGuide` inside its own animation block, the composer's constraint to that
        // guide dirties this view's layout, and this pass therefore runs INSIDE that block — so the
        // one unanimated offset write in `updateInsets` inherits the keys' real duration and curve.
        // Not forced, not clocked, never deferred: a deferred write lands outside the block and
        // hard-jumps, which is why theirs debounces the safe-area path and not this one.
        //
        // ⛔ THE BAR'S PRODUCT RULE HAS TO RUN HERE TOO, and leaving it out was a real bug for the
        // length of one commit. The guide moves the bar on its own now — that is the point of the
        // constraint — but WHICH constant the bar sits at is still a decision: 8pt above the keys
        // while typing, sunk `composerRestDip` BELOW the safe line at rest, sides 20 against the keys
        // and 29 at rest. With every keyboard notification deleted, nothing else was left to make that
        // decision, so the bar would have followed the keys up while still holding its resting
        // constant — sitting 5pt INTO the top of the keyboard, at the wrong width. It is the
        // counterpart of their `ensureTextViewHeight()` on this line: the one thing about the bar that
        // a layout pass has to settle before the insets are read. Guarded writes, so a pass where the
        // keyboard state has not flipped costs three comparisons and dirties nothing.
        refreshKeyboardGuideFloor()  // a resting guide is the safe-area strip, never zero
        adoptSystemKeyboardGuide()   // where the system guide moves, it is the better transport
        positionBottomBar()
        updateInsets()
        // The invariant net, independent of any keyboard bookkeeping: at rest, never beyond the newest
        // bound. Catches the tail of an interactive keyboard dismissal, where `updateInsets` correctly
        // stands down because a finger owns the list while the clearance shrinks.
        restoreReaderPosition()
        positionVoiceControl()
        // The visible message viewport in window coordinates, for the media transitions' clipping view
        // (the reference app passes `collectionView.adjustedContentInset` as `clippingAreaInsets`; this
        // is the same region expressed as a rect).
        // Registered, not written: the rect is worked out when a flight asks (see `liveMediaClip`).
        // Only a list that is on screen takes the slot, so one alive behind it cannot steal it.
        if view.window != nil {
            MediaOpenRects.clipRectSource = { [weak self] in self?.liveMediaClip() }
        }
        // Report the GEOMETRIC nav-bar overlap. Async so the SwiftUI state write never lands mid-layout.
        let top = view.safeAreaInsets.top
        if abs(top - lastReportedTop) > 0.5 {
            lastReportedTop = top
            DispatchQueue.main.async { [weak self] in self?.onTopInset?(top) }
        }
        // ⛔ THE FLOATING OVERLAYS ARE PLACED HERE, SYNCHRONOUSLY, AND THAT IS THE WHOLE POINT. These
        // two numbers used to be handed to SwiftUI on a `DispatchQueue.main.async` — forced, because a
        // state write inside a layout pass is the "modifying state during view update" warning — and
        // SwiftUI then animated the arrow to its new place on a spring of its own. So the bar moved on
        // the keyboard's curve and the arrow followed a runloop turn later on a different one.
        //
        // Written as constraint constants on this pass instead, the overlays are inside the keyboard's
        // animation block exactly as the bar is, because this pass IS that block. That is what the
        // reference gets for free by pinning its scroll buttons to `bottomBarContainer`.
        //
        // The arithmetic is deliberately unchanged from what SwiftUI was applying — `lift + 10` above
        // the screen bottom, `side` in from the edge, 12 in from the leading edge — so not a pixel
        // moves. Only the clock does.
        if composerBar != nil {
            let lift = max(0, bottomBarContainer.frame.height - keyboardOverlap)
            let side = barLeading?.constant ?? composerMargin
            if abs(lift - lastReportedLift) > 0.5 || abs(side - lastReportedSide) > 0.5 {
                lastReportedLift = lift
                lastReportedSide = side
                // ⚠️ ASYNC, AND IT HAS TO BE: a SwiftUI state write inside a layout pass is the
                // "modifying state during view update" warning. So the floating overlays arrive a
                // runloop after the bar and run their own curve — a real divergence from the
                // reference, whose scroll buttons are pinned to the dock in UIKit and ride the
                // keyboard for free. Hosting ours here was tried in `6d67831b` and taken out
                // again: three hosting controllers pinned into this hierarchy left the bar's
                // container mis-sized on his device — the list stopped reserving the composer's
                // height and the arrow's lift collapsed to zero, so the arrow sat on the pill.
                // Do not re-attempt without a way to watch that container's frame on a phone.
                DispatchQueue.main.async { [weak self] in self?.onComposerGeometry?(lift, side) }
            }
        }
        // SCROLL-LOCK BACKSTOP. handleSwipePan disables the scroll view's pan for the duration of a
        // swipe-to-reply and resetSwipe is the single choke point that restores it â€” so ANY path that ends
        // a swipe without reaching resetSwipe leaves the thread permanently unscrollable, with nothing to
        // recover it because a disabled pan cannot produce the scroll events that would notice. Cheap,
        // unconditional truth instead: no swipe in progress means the pan must be enabled.
        if swipingId == nil, !collectionView.panGestureRecognizer.isEnabled {
            collectionView.panGestureRecognizer.isEnabled = true
        }
        // NOTHING HERE TOUCHES THE OFFSET. The old file re-pinned the bottom or clamped the offset on
        // every layout pass, guarded by seven flags, because a layout pass could move where "the bottom"
        // was. It cannot any more, so there is nothing to re-assert and no flags to get wrong.
        if !didFirstLand {
            // Not the empty-state reveal while the first land is held either: rows arriving into an
            // already-visible list would sit at the top until the hold lifts, and then jump.
            if !currentIds.isEmpty { performFirstLandIfReady() } else if !holdFirstLand { scheduleEmptyReveal() }
        }
    }

    // MARK: - Swipe to reply

    // Begin ONLY for a horizontal-left drag over a reply-eligible row, so vertical scrolling is untouched
    // and a right-swipe (interactive pop) is untouched. This is what makes one pan safe where N SwiftUI
    // drags were not: the scroll gesture keeps every vertical drag.
    func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        if g === doubleTapGesture {
            let loc = g.location(in: collectionView)
            guard let ip = collectionView.indexPathForItem(at: loc),
                  let id = dataSource.itemIdentifier(for: ip) else { return false }
            // No reaction under an open menu, and none in selection mode: there a tap ticks the
            // row, so a double tap is tick-untick, never a heart (it reacted as well, before).
            if activeMenu != nil || CMOverlay.current != nil || isSelecting {
                DiagLog.add("REACT# skip menu-or-selecting")
                return false
            }
            // A SwiftUI row the screen opted in: ON its bubble only, the same rule as a UIKit one.
            if rowModels[id] == nil {
                guard hostedDoubleTap(id), let rect = CMBubbleRects.rect(id) else { return false }
                return rect.contains(g.location(in: nil))
            }
            // The BUBBLE only, not the full-width row: double-tapping the empty area beside a uikit bubble
            // hearted it, while SwiftUI rows react on the bubble content only.
            guard let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { return false }
            // ⛔ NOT ON A ROW THAT OPENS ON A SINGLE TAP — his order, 2026-07-29: "video and images
            // please remove double tap react, I need to open fast".
            //
            // A double-tap recogniser makes every SINGLE tap wait to find out whether a second one
            // is coming; that wait is unavoidable, it is how tap counting works. On a photo it sits
            // between the tap and the viewer. The old gate excluded media from this path entirely,
            // so the migration silently re-armed it on every picture, video, album and file: slow
            // opens, and a double tap that BOTH opened the viewer and toggled a reaction.
            // …except ON THE CAPTION of a photo or album (owner, 2026-09-29): the caption is text,
            // opens nothing, and reacts on a double tap like every other text message.
            if case .bubble(let row)? = rowModels[id]?.content, row.opensOnTap,
               !cell.hitsMediaCaption(loc, in: collectionView) {
                DiagLog.add("REACT# skip media-opens")
                return false
            }
            // ⛔ A SPOT THAT ANSWERS A SINGLE TAP TAKES NO DOUBLE TAP — the reference app's per-point
            // rule (its bubble returns "single tap" for a link, mention, reply header, name, button
            // or media, and "wait for a double tap" only for the plain body). Here the first tap
            // already fired its action: a quote jump scrolled the list so the second tap landed on
            // another row, a link put up its sheet, a poll voted twice, the reactions opened their
            // list — and the heart came or did not depending on which. The call card's Join button
            // and the link card's body are among these zones.
            if cell.hasTapAction(at: loc, in: collectionView) {
                DiagLog.add("REACT# skip tap-zone")
                return false
            }
            let p = collectionView.convert(loc, to: cell.previewBubble)
            return cell.previewBubble.bounds.contains(p)
        }
        if g === customPress {
            // Only on a row that actually has a menu, and only ON its bubble — pressing the empty
            // space beside a bubble must scroll, not lift. Never during selection, a reply swipe, or
            // a voice scrub, and never while a menu is already up.
            guard !isSelecting, activeMenu == nil, swipingCell == nil, !VoiceScrubState.active else { return false }
            let loc = g.location(in: collectionView)
            guard let ip = collectionView.indexPathForItem(at: loc),
                  let id = dataSource.itemIdentifier(for: ip),
                  id == pressDownId,   // the row the finger went DOWN on — see `pressDownId`
                  !customMenuActions(id).isEmpty else { return false }
            // ⛔ THE SECOND TAP OF A DOUBLE TAP IS NOT A LONG PRESS (owner, 2026-10-23: "double react
            // sometimes works, sometimes not"). This press ripens at 0.2s and, once it begins, UIKit
            // fails every tap recogniser still waiting on the touch, the double tap included. A
            // second tap pressed a little firmly (0.2s is an ordinary tap for many people) lost
            // the heart and squeezed the bubble instead. The reference app's double tap cancels its
            // menu gesture; this refuses the press when the finger came down on the row it just
            // lifted from, inside the double-tap window.
            if let up = lastBubbleTapUp, up.id == id, pressDownAt - up.at < Self.doubleTapWindow,
               pressDownAt >= up.at {
                return false
            }
            if let native = collectionView.cellForItem(at: ip) as? MessageRowCell {
                let p = collectionView.convert(loc, to: native.previewBubble)
                return native.previewBubble.bounds.contains(p)
            }
            if let rect = CMBubbleRects.rect(id) {
                return rect.contains(g.location(in: nil))
            }
            return true   // hosted row with no published rect yet: allow, fallback lifts the row
        }
        guard g === swipePan else { return true }
        if isSelecting { return false }                            // selection mode: rows toggle, never reply-swipe
        if VoiceScrubState.active { return false }                 // waveform scrub owns the touch
        let v = swipePan.velocity(in: collectionView)
        guard v.x < 0, abs(v.x) > abs(v.y) else { return false }   // horizontal-left dominant only
        let loc = swipePan.location(in: collectionView)
        guard let ip = collectionView.indexPathForItem(at: loc),
              let id = dataSource.itemIdentifier(for: ip), canSwipeReply(id) else { return false }
        // The UIKit pan ONLY drives NATIVE text cells (which transform cleanly). SwiftUI-hosted cells
        // (reply/image/video) handle their own swipe via a SwiftUI .offset INSIDE the bubble â€” the
        // build-285 approach that moves the content within the cell, so the cell frame never changes and
        // neighbours can't drift (transforming a hosted cell was the regression â†’ neighbour drift plus the
        // snapshot's duplication).
        guard rowModels[id] != nil else { return false }
        return true
    }

    // Coexist with the collection view's own scroll pan (the list scrolls vertically, we translate a cell
    // horizontally â€” different axes, no conflict). shouldBegin already gates us to horizontal-left.
    // holdPress is a PASSIVE observer â€” it must never block the SwiftUI context-menu press or anything else.
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // The bubble-tap stamp only listens; it must never block or be blocked by anything.
        if g === bubbleTapStamp || other === bubbleTapStamp { return true }
        // The custom press coexists ONLY with the passive hold observer. Letting it run with the
        // scroll pan let the still-down finger keep scrolling the list behind the menu's blur (user:
        // "you feel scroll jump") — exclusivity makes UIKit prevent the pan the moment the press
        // recognizes, which is exactly the reference app's behaviour.
        if g === customPress || other === customPress {
            // …and with the double tap. A FIRST tap held past 0.2s begins this press; exclusive,
            // that beginning failed the double tap, so the second tap that followed reacted to
            // nothing. The reference app's menu gesture stays pending through its squeeze and runs
            // alongside the tap recogniser. If the menu does open, the double tap is refused in
            // `gestureRecognizerShouldBegin` (`activeMenu`), so the two never both act.
            if g === doubleTapGesture || other === doubleTapGesture { return true }
            return g === holdPress || other === holdPress
        }
        return g === swipePan || g === holdPress
    }

    /// The row under the finger at TOUCH-DOWN, for the long-press menu. Owner audit 2026-10-06
    /// chat #27: the press resolved its row only at recognition, 0.2s later, and loads may land in
    /// that window by design (`canLandLoad` has no touch condition). A row that shifted under the
    /// resting finger got the menu, its actions and its Delete. The press now opens only if the row
    /// under the finger at recognition is the one it went down on; a page held still by the
    /// layout's offset adjustment keeps the same row there, so that case is unchanged.
    private var pressDownId: String?

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if g === customPress {
            pressDownId = collectionView.indexPathForItem(at: touch.location(in: collectionView))
                .flatMap { dataSource.itemIdentifier(for: $0) }
            pressDownAt = CACurrentMediaTime()
        }
        return true   // stamps only; never refuses a touch
    }

    @objc private func handleHoldWindow(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            // A CEILING, never .distantFuture. This flag closes canLandLoad, so a press that somehow never
            // delivers .ended or .cancelled used to freeze every content update in the conversation for the
            // rest of the session with no way back â€” the same wedged-flag shape the programmatic-scroll
            // watchdog already exists to prevent. Nobody holds a finger down for eight seconds on purpose,
            // and the real menu lifetime is tracked below by UIKit itself.
            interactionHoldUntil = Date().addingTimeInterval(8)
        case .ended, .cancelled, .failed:
            // Keep the gate up briefly past the lift-off: the menu presentation is still settling.
            // ⛔ ONLY WHEN A MENU IS COMING (owner 2026-11-12: "the reaction badge sometimes comes
            // fast, sometimes late"). Any finger resting 0.25 s fires this recognizer: the start of a
            // slow scroll, a press that never opened a menu. Each of those held every land for a
            // whole second, so a double-tap reaction made just after touching the list waited for it.
            // With no menu up or ripening, the gate stays only as long as a squeeze could still be
            // springing back (0.2 s in + 0.2 s out); a menu still has its full second.
            let hold: TimeInterval = (activeMenu != nil || contextMenuVisible) ? 1.0 : 0.45
            interactionHoldUntil = Date().addingTimeInterval(hold)
            DispatchQueue.main.asyncAfter(deadline: .now() + hold + 0.05) { [weak self] in
                self?.settleFlush()
            }
            // NOTE: the old file also captured the offset at press-start and restored it 1.05s later,
            // because the settle burst it released moved the reader ("all bubbles auto-scroll on the first
            // long-press"). That was a symptom of the settle funnel doing position work. settleFlush no
            // longer moves anyone, so the restore â€” itself a bare setContentOffset a second after a touch
            // â€” is gone.
        default:
            break
        }
    }

    @objc private func handleSwipePan(_ g: UIPanGestureRecognizer) {
        switch g.state {
        case .began:
            let loc = g.location(in: collectionView)
            guard let ip = collectionView.indexPathForItem(at: loc),
                  let id = dataSource.itemIdentifier(for: ip),
                  let cell = collectionView.cellForItem(at: ip), canSwipeReply(id) else {
                swipingCell = nil; swipingId = nil; return
            }
            swipingCell = cell; swipingId = id; swipeTriggered = false
            // LOCK vertical scrolling for the swipe WITHOUT the neighbor-jump. Setting
            // `isScrollEnabled = false` forces UIScrollView to RE-CLAMP contentOffset â€” off an exact row
            // boundary that clamp shifted the whole list about a row â€” and it also flips isTracking false
            // mid-touch. Cancel just the scroll view's PAN recogniser instead: it stops any in-flight
            // vertical scroll but does NOT re-evaluate contentOffset. Restored in resetSwipe.
            collectionView.panGestureRecognizer.isEnabled = false
            layout.frozen = true   // freeze frames for the swipe; a horizontal transform never reflows
            addSwipeArrow(for: cell)
            // Multi-action swipe: nil for everyone outside the gate, which keeps the plain path.
            swipeActionMenu = swipeMenu(id)
        case .changed:
            guard let cell = swipingCell else { return }
            if VoiceScrubState.active { resetSwipe(animated: false); return }   // waveform took over mid-drag
            // ⛔ THEIR NUMBERS, read from `CVComponentMessage`. 1:1 with the finger up to the
            // threshold, then the overflow moves at a QUARTER speed — resistance past the commit
            // point, with no cap on how far it can go:
            //
            //     } else if alpha > swipeActionOffsetThreshold {
            //         let overflow = alpha - swipeActionOffsetThreshold
            //         alpha = swipeActionOffsetThreshold + overflow / 4
            //
            // Ours started resisting at 70 and capped the overflow at 30, which is a different feel
            // in both directions. Mirrored here because our reply swipe goes left where theirs goes
            // right.
            let raw = -min(0, g.translation(in: collectionView).x)          // magnitude, always >= 0
            let eased = raw > Self.swipeThreshold
                ? Self.swipeThreshold + (raw - Self.swipeThreshold) / 4
                : raw
            let tx = -eased
            // Move the BUBBLE VIEW inside the cell, NOT the cell: the cell's frame never changes, so the
            // collection view has nothing to react to and the neighbours stay frozen.
            let shift = CGAffineTransform(translationX: tx, y: 0)
            (cell as? MessageRowCell)?.previewBubble.transform = shift
            // The sender's name, mark, role tag and forwarded line are drawn by the row beside the
            // bubble, not inside it, so they ride the same shift (owner 2026-10-23: "name and tag
            // are not following the bubble").
            (cell as? MessageRowCell)?.swipeRiders.forEach { $0.transform = shift }
            let progress = min(1, eased / Self.swipeThreshold)
            swipeArrow?.alpha = progress
            swipeArrow?.transform = CGAffineTransform(scaleX: 0.6 + 0.4 * progress, y: 0.6 + 0.4 * progress)
            // ⚠️ ARMED ON THE RAW TRANSLATION, not the eased one — theirs tests the unmodified
            // offset against the threshold, and the haptic fires the INSTANT it is crossed (and
            // again on any re-crossing), never on release.
            if raw >= Self.swipeThreshold, !swipeTriggered {
                swipeTriggered = true
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                // Multi-action swipe: the slots grow out of the arrow, and the finger's height
                // from HERE picks one.
                if swipeActionMenu != nil {
                    swipeAnchorY = g.translation(in: collectionView).y
                    openSwipeCapsule()
                }
            } else if raw < Self.swipeThreshold {
                // Back under the threshold: the slots fold away, and a release now cancels.
                if swipeTriggered, let cap = swipeCapsule {
                    cap.select(.reply, animated: false)
                    cap.setOpen(false, animated: true)
                }
                swipeTriggered = false
            }
            if swipeTriggered, let menu = swipeActionMenu, let cap = swipeCapsule {
                let dy = g.translation(in: collectionView).y - swipeAnchorY
                let next = MultiSwipe.slot(for: dy, current: cap.selected, menu: menu)
                if next != cap.selected {
                    cap.select(next, animated: true)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                swipeArrow?.alpha = 0   // the capsule's middle slot draws the reply arrow now
            }
        case .ended, .cancelled, .failed:
            layout.frozen = false
            let fire = swipeTriggered ? swipingId : nil
            // Reply unless the multi-action capsule says otherwise (it is nil outside the gate).
            let slot = swipeCapsule?.selected ?? .reply
            resetSwipe(animated: true, velocity: g.velocity(in: collectionView).x)
            if let id = fire {
                if slot == .reply { onSwipeReply(id) } else { onSwipeAction(id, slot) }
            }
            settleFlush()   // land anything that was deferred while the swipe owned the cell
        default:
            break
        }
    }

    // The reply arrow sits in the space the bubble vacates. It goes into the CELL's content view: the cell
    // itself never moves during a swipe (only the bubble inside it does).
    private func addSwipeArrow(for cell: UICollectionViewCell) {
        swipeArrow?.removeFromSuperview()
        let img = UIImageView(image: UIImage(systemName: "arrowshape.turn.up.left.fill"))
        img.tintColor = .secondaryLabel
        img.contentMode = .scaleAspectFit
        img.alpha = 0
        // Anchor to the BUBBLE's trailing edge, not the row's. Rows are full width, so for an INCOMING
        // (left-aligned) bubble anchoring to the row put the arrow at the screen edge while the bubble slid.
        let bubbleRect: CGRect = {
            guard let b = (cell as? MessageRowCell)?.previewBubble else { return cell.contentView.bounds }
            return b.convert(b.bounds, to: cell.contentView)
        }()
        img.frame = CGRect(x: min(cell.contentView.bounds.maxX - 36, bubbleRect.maxX + 8),
                           y: bubbleRect.midY - 9, width: 20, height: 18)
        cell.contentView.addSubview(img)
        swipeArrow = img
    }

    /// The multi-action capsule, centred on the reply arrow. It lives on the collection view, not in
    /// the cell, so the rows above and below cannot draw over it or clip it; the list cannot scroll
    /// during the swipe (its pan is off), so it stays put beside the arrow.
    private func openSwipeCapsule() {
        guard let menu = swipeActionMenu, let arrow = swipeArrow, let host = arrow.superview else { return }
        let cap: SwipeActionCapsule
        if let existing = swipeCapsule {
            cap = existing
        } else {
            cap = SwipeActionCapsule(menu: menu)
            cap.layer.zPosition = 1000
            cap.setOpen(false, animated: false)
            collectionView.addSubview(cap)
            swipeCapsule = cap
        }
        var c = host.convert(arrow.center, to: collectionView)
        // ⛔ NEVER UNDER THE COMPOSER OR THE HEADER (owner 2026-11-08: on the last messages the capsule
        // went under the record button). Kept inside the list's visible band, 8pt clear of both
        // bars; the pick follows the finger, not the capsule's place, so a shift changes nothing else.
        let half = cap.bounds.height / 2
        let top = collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 8 + half
        let bottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.adjustedContentInset.bottom - 8 - half
        if bottom > top { c.y = min(max(c.y, top), bottom) }
        cap.center = c
        cap.select(.reply, animated: false)
        cap.setOpen(true, animated: true)
    }

    private func resetSwipe(animated: Bool, velocity: CGFloat = 0) {
        layout.frozen = false   // choke point for EVERY teardown path (VoiceScrub abort, recycle, normal end)
        let cell = swipingCell
        let arrow = swipeArrow
        let capsule = swipeCapsule
        swipeCapsule = nil; swipeActionMenu = nil
        swipingCell = nil; swipingId = nil; swipeArrow = nil; swipeTriggered = false
        // Restore the scroll pan HERE, at the single choke point, so a swipe can never leave the thread
        // unscrollable.
        collectionView.panGestureRecognizer.isEnabled = true
        // Chat #64: a jump parked while the swipe owned the touch runs now. Next turn, because this
        // is also reached from `didEndDisplaying`, inside a layout pass.
        DispatchQueue.main.async { [weak self] in self?.releaseParkedNewestJump() }
        let bubble = (cell as? MessageRowCell)?.previewBubble
        let riders = (cell as? MessageRowCell)?.swipeRiders ?? []
        let reset = { bubble?.transform = .identity; riders.forEach { $0.transform = .identity }; arrow?.alpha = 0 }
        if animated {
            // ⛔ A PLAIN 0.2s EASE, NO SPRING AND NO VELOCITY HAND-OFF. Theirs is exactly:
            //
            //     UIView.animate(withDuration: 0.2, animations: animations)
            //
            // Ours seeded a spring from the release velocity, which is livelier than theirs and is
            // the reason the snap-back felt different. Their gesture reads velocity only for the
            // LEFT swipe's message-detail transition, never for the reply snap-back.
            UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction],
                           animations: reset) { _ in arrow?.removeFromSuperview() }
            if let capsule {
                UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState],
                               animations: { capsule.alpha = 0 }) { _ in capsule.removeFromSuperview() }
            }
        } else {
            reset(); arrow?.removeFromSuperview()
            capsule?.removeFromSuperview()
        }
    }

    // 2026-10-17 chat stickers: an animated sticker plays only while its row is on screen.
    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        (cell as? MessageRowCell)?.setOnScreen(true)
        requestRunAvatarPin(from: cell as? MessageRowCell)   // placed at the end of this layout pass
        // A fresh cell for the row a send is flying to stays hidden until the flight lands (the
        // flight no longer checks its row every frame).
        if let f = sendFlight, let row = cell as? MessageRowCell, row !== f.hidden,
           dataSource.itemIdentifier(for: indexPath) == f.id {
            f.hidden?.contentView.alpha = 1
            row.contentView.alpha = 0
            f.hidden = row
        }
        // A bubble effect waiting for this row plays as it first shows (owner 2026-11-29).
        if BubbleEffects.hasWaiting, let row = cell as? MessageRowCell,
           let id = dataSource.itemIdentifier(for: indexPath) {
            runWaitingBubbleEffect(on: row, id: id)
        }
        if let row = cell as? MessageRowCell, let id = dataSource.itemIdentifier(for: indexPath) {
            scheduleQuoteWarm(on: row, id: id)
        }
    }

    /// The quote card's id in a row (`fariin-quote://<qid>`), nil for a row without one.
    private static func quotedQid(_ m: MessageRowModel?) -> String? {
        guard let m, case .bubble(let row) = m.content else { return nil }
        let card: BubbleBody.LinkPreview?
        switch row.body {
        case .text(let t): card = t.linkPreview
        case .media(let x): card = x.quoteCard
        case .album(let a): card = a.quoteCard
        default: card = nil
        }
        let prefix = "fariin-quote://"
        guard let url = card?.url, url.hasPrefix(prefix) else { return nil }
        let qid = String(url.dropFirst(prefix.count))
        return qid.isEmpty ? nil : qid
    }

    /// ⛔ A QUOTE CARD WARMS ITS CHANNEL WHILE IT IS READ (2026-11-30): a tap on the card then
    /// opens the other channel at once (`ThreadView.openQuote`). Only after the row has stayed on
    /// screen 300 ms (a fling past it asks nothing; `didEndDisplaying` cancels), once per channel
    /// per list. A channel I have: its store read off the main thread (`prewarm`, capped at 3
    /// queued reads as the chat list does). A public channel I do not have: its page and peek
    /// (`GroupDirectory.warm`, deduped there), what the visitor page draws on its first frame.
    private func scheduleQuoteWarm(on cell: MessageRowCell, id: String) {
        quoteWarmWork.removeValue(forKey: id)?.cancel()
        guard let qid = Self.quotedQid(cell.model) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.quoteWarmWork[id] = nil
            // Still on screen, and still the same quote.
            guard let ip = self.dataSource.indexPath(for: id),
                  self.collectionView.indexPathsForVisibleItems.contains(ip),
                  Self.quotedQid(self.rowModels[id]) == qid else { return }
            self.warmQuotedChannel(qid)
        }
        quoteWarmWork[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func warmQuotedChannel(_ qid: String) {
        // The card as the row drew it; nil while its first answer is on the way (nothing to warm).
        guard let c = QuoteStore.shared.card(qid), c.state == .ok, c.locked != true,
              !c.cid.isEmpty, c.cid != cid, GroupDirectory.safeId(c.cid),
              !quoteWarmed.contains(c.cid), let uid = AuthService.shared.uid else { return }
        let known = ConversationsRepository.shared.conversations.contains { $0.id == c.cid }
            || ChannelFollows.shared.conversations.contains { $0.id == c.cid }
        if known {
            ChannelHistoryStore.shared.prewarm(uid: uid, cid: c.cid, maxInFlight: 3)
        } else if !c.username.isEmpty, Flags.groupsEnabled {
            GroupDirectory.warm(cid: c.cid)
        } else {
            return
        }
        quoteWarmed.insert(c.cid)
    }

    /// ⛔ BUBBLE EFFECTS (owner 2026-11-29, `BubbleEffects`): Slam and Loud move the message's own
    /// bubble. Each row on screen whose message waits for one plays it now; a row not on screen
    /// plays it when it first shows (`willDisplay`). Never under the send flight.
    private func runWaitingBubbleEffects() {
        guard BubbleEffects.hasWaiting else { return }
        for ip in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: ip),
                  let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { continue }
            runWaitingBubbleEffect(on: cell, id: id)
        }
    }

    private func runWaitingBubbleEffect(on cell: MessageRowCell, id: String) {
        guard let m = cell.model, case .bubble(let b) = m.content,
              let effect = BubbleEffects.waitingEffect(id, cid: cid) else { return }
        // Slam and Loud never run under the send flight (they skip it); Echo copies the bubble's
        // picture at once, flight or not.
        if effect.onBubble, sendFlight?.id == id { return }
        _ = BubbleEffects.take(id, cid: cid)
        BubbleEffects.run(effect, box: cell.previewBubble, isMe: b.isMe, list: collectionView, raise: cell)
    }

    /// ⛔ ONE PHOTO PER RUN, RIDING THE VISIBLE BOTTOM (owner 2026-10-26, from the reference app). A
    /// run of one person's messages in a group shows that person's photo once, beside the run, at the
    /// lowest visible line (above the composer) while the run goes on below it. It rides up with the
    /// run's last bubble once that is in view, and never rises above the run's first bubble, so the
    /// next run's photo pushes it away. Drawn by the run's lowest on-screen row, because the row that
    /// owns it (the last) may not exist yet. Before, the photo only moved inside its own bubble, so on
    /// a run of short messages it sat at the end and the rest of the run had none.
    ///
    /// ⚠️ ONE PASS PER LAYOUT, AND NONE IN A CHAT WITHOUT RUN PHOTOS (perf audit 2026-11-11, L10). It
    /// used to run for every configure, every willDisplay and didEndDisplaying, and every scroll
    /// frame: three or more passes per new cell, N squared for a repaint of N rows, and all of it in
    /// one-to-one chats where no row has a run photo. Like the reference app's floating avatar
    /// header, which its list places once per layout of the visible items, the asks are now marks
    /// (`requestRunAvatarPin`) and the list does the one pass at the end of its own layout
    /// (`HardenedCollectionView.onDidLayout`), in the same frame, before anything is drawn.
    func requestRunAvatarPin(from cell: MessageRowCell? = nil) {
        if let cell, cell.needsScrollPlacement { chatHasRunAvatars = true }
        guard chatHasRunAvatars else { return }
        runAvatarPinNeeded = true
        // Inside the list's layout: its end runs the pass. Outside (a repaint, a scroll tick):
        // ask for a layout, which every ask in this turn shares.
        if let hardened = collectionView as? HardenedCollectionView, hardened.isLayingOut { return }
        collectionView.setNeedsLayout()
    }

    private func flushRunAvatarPin() {
        guard runAvatarPinNeeded else { return }
        runAvatarPinNeeded = false
        pinRunAvatars()
    }

    func pinRunAvatars(extra: UICollectionViewCell? = nil, excluding gone: UICollectionViewCell? = nil) {
        let cv: UIView = collectionView
        var cells = collectionView.visibleCells.compactMap { $0 as? MessageRowCell }
        if let e = extra as? MessageRowCell, !cells.contains(where: { $0 === e }) { cells.append(e) }
        if let g = gone { cells.removeAll { $0 === g } }
        cells.sort { $0.frame.minY < $1.frame.minY }
        let visibleBottom = collectionView.contentOffset.y + collectionView.bounds.height
            - collectionView.adjustedContentInset.bottom
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top + 6
        typealias Slot = (uid: String, first: Bool, last: Bool, top: CGFloat, bottom: CGFloat)
        var run: [(cell: MessageRowCell, slot: Slot)] = []
        func close() {
            guard let head = run.first, let host = run.last else { return }
            if head.cell.runsFromTop {
                // Plain (2026-12-25): carried by the first row on screen, beside the name until that
                // scrolls off, then waiting under the header until the run's end pushes it away.
                let top = head.slot.first ? head.slot.top : -.greatestFiniteMagnitude
                let end = host.slot.last ? host.slot.bottom : .greatestFiniteMagnitude
                let y = min(max(top, visibleTop), max(top, end - BubbleMetrics.avatarSize))
                // The first row reaching under the header may already be past it: the row holding the
                // photo's own place carries it, so it is never cut with a row that leaves.
                let carrier = run.last(where: { $0.cell.frame.minY <= y })?.cell ?? head.cell
                for r in run { r.cell.placeRunAvatar(r.cell === carrier ? y : nil, in: cv) }
                run = []
                return
            }
            let top = head.slot.first ? head.slot.top : -.greatestFiniteMagnitude
            let limit = host.slot.last ? host.slot.bottom : .greatestFiniteMagnitude
            let y = max(top, min(visibleBottom, limit) - BubbleMetrics.avatarSize)
            for r in run { r.cell.placeRunAvatar(r.cell === host.cell ? y : nil, in: cv) }
            run = []
        }
        for c in cells {
            // Channel posts and outgoing rows also need this, even without an avatar.
            c.pinPlainCheck(visibleTop: visibleTop, in: cv)
            guard let s = c.runSlot(in: cv) else { close(); continue }
            if let prev = run.last?.slot, prev.uid == s.uid, !prev.last, !s.first {
                run.append((c, s))
            } else {
                close(); run = [(c, s)]
            }
        }
        close()
    }

    // The swiped cell scrolled off and is being RECYCLED for another row: kill the swipe immediately â€”
    // keeping the transform would slide the WRONG row left when the cell is reused.
    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                        forItemAt indexPath: IndexPath) {
        (cell as? MessageRowCell)?.setOnScreen(false)   // 2026-10-17: animated stickers stop off screen
        if let id = (cell as? MessageRowCell)?.model?.id { quoteWarmWork.removeValue(forKey: id)?.cancel() }
        requestRunAvatarPin()   // the run's photo moves to the run's next lowest row, this layout pass
        guard cell === swipingCell else { return }
        resetSwipe(animated: false)
        swipePan.isEnabled = false; swipePan.isEnabled = true   // cancel the in-flight pan
    }

    // MARK: - Taps, repaint and context menu

    func repaintUikitCells() {
        guard !rowModels.isEmpty, collectionView.bounds.width > 0 else { return }
        var drifted: [String] = []
        for ip in collectionView.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: ip),
                  let m = rowModels[id],
                  let cell = collectionView.cellForItem(at: ip) as? MessageRowCell else { continue }
            let plan = planStore.plan(for: m, width: collectionView.bounds.width)
            // ⛔ A REPAINT NEVER DRAWS A ROW TALLER OR SHORTER THAN ITS FRAME (VE3, the unread divider
            // drawn over the Reply bar above it and the first line below it). This pass runs right
            // after `apply`, also when `apply` parked the update behind a send glide or a menu, so
            // `heights` can still hold the old number. Since channel posts wear their bar and count
            // while sending, a post's model can change in a way `sameGeometry` lets through (the
            // sending clock's footer slot) while its plan height moves, and the cell then drew over
            // its neighbours. Such a row goes to the measured path instead, which moves the frame
            // and the reader together and then reconfigures the cell.
            if let cached = heights[id], abs(cached - plan.height) > 0.5,
               let shown = cell.model, shown != m {
                drifted.append(id)
                continue
            }
            cell.repaintMetaIfChanged(m, plan: plan, cid: cid)
        }
        // Before the first land nothing is shown yet, and the land measures every row it draws.
        guard !drifted.isEmpty, didFirstLand else { return }
        if canLandLoad {
            refreshVisible(drifted)
        } else {
            drifted.forEach { pendingSettleHeights.insert($0) }
            needsRefreshOnSettle = true
            scheduleSettleRetry()
        }
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        guard g.state == .ended else { return }
        let loc = g.location(in: collectionView)
        guard let ip = collectionView.indexPathForItem(at: loc),
              let id = dataSource.itemIdentifier(for: ip),
              rowModels[id] != nil || hostedDoubleTap(id) else {
            DiagLog.add("REACT# skip no-row")
            return
        }
        // A tap meant for Play, Pause, the scrubber or the speed pill is not a reaction. See
        // `VoiceBubbleView.controlTookTouchRecently` — the control stamps itself in `hitTest`, which
        // happens while the touch is being delivered and therefore strictly before this recogniser
        // can fire on it.
        guard !VoiceBubbleView.controlTookTouchRecently() else {
            DiagLog.add("REACT# skip voice-control")
            return
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        // ⛔ NO FLIGHT ON A DOUBLE TAP (owner 2026-11-07: "react badge appearing late" in chats and
        // groups; channels were already instant). A flight from the finger held the pill hidden until
        // it landed, ~0.5 s. With no flight noted the pill pops at once with its burst
        // (`playMyReactionFlair`, from == nil). A pick from the long-press bar still flies.
        onUikitDoubleTap(id)
    }

    // DELETED HERE: the UIKit contextMenuConfiguration path (Apple's menu for uikit-routed text
    // rows). On this branch EVERY long press goes through the custom system below — one presenter,
    // our geometry, no Apple menu anywhere (see CMContextMenu.swift and the study memory).

    // MARK: - Custom long-press menu (experiment)

    /// The real bubble to hide/squeeze, an already-taken snapshot of it, and its window frame.
    /// Snapshot BEFORE the squeeze runs, so the preview is the unsqueezed truth.
    /// ⛔ A WALL OF TEXT IS LIFTED FROM ITS TOP, NOT SHRUNK TO NOTHING — his screenshot,
    /// 2026-08-27: expand a very long message with "Read more", long-press it, and the menu came up
    /// with an EMPTY space where the message should be. The overlay scales a tall preview down to
    /// fit and stops at 0.35; a message several screens tall is illegible long before that and, past
    /// the fit maths, effectively invisible. His own words for the fix: on a long press it should
    /// "become read more again", because the whole thing cannot be shown.
    ///
    /// Cropping happens at the SOURCE rect, so the snapshot is simply a shorter view — the
    /// container, the overlay's fit maths and the return animation all keep working unchanged.
    private func liftCap(_ frame: CGRect, id: String) -> CGRect {
        // ⛔ A PICTURE IS NEVER CROPPED — his screenshot, 2026-08-27: long-press a tall photo and the
        // lifted copy is sliced across the middle, trees cut in half, with the menu card starting
        // just under the cut.
        //
        // This cap TRUNCATES: it keeps the top of the frame and throws the rest away. For a wall of
        // text that is the intent and reads correctly — a long message lifts as its first lines. A
        // photo has no "first lines"; cutting one is just damage, and the part it removes is usually
        // the part being talked about.
        //
        // ⚠️ AND THE OVERLAY ALREADY HANDLES TALL CONTENT PROPERLY. `computeFrames` shrinks the
        // preview when the stack will not fit, uniformly and down to a tenth of its size, which is
        // what the reference does for exactly this case. A photo therefore needs no cap at all: left
        // alone it arrives whole and is scaled to fit. Cropping first threw away pixels that the
        // scaler would have kept.
        // ⛔ NO CAP FOR TEXT EITHER — owner, 2026-09-26, with a long message lifted and ringed:
        // "the bubble is cut; zoom it out, do not cut it". This reverses his 2026-08-27 "become read
        // more again" above. The overlay already scales a tall preview to fit (`computeFrames`,
        // uniformly, down to a tenth) and draws the scaled snapshot whole (`placePreview`), so the
        // whole message shows, smaller, exactly as a tall photo does. `isPictureRow` stays for the
        // day a text cap is asked for again.
        return frame
    }

    /// Whether the lifted row is a picture — one photo/video/gif, or an album of them. Asked of the
    /// frozen routing snapshot rather than the cell, because the cell is mid-press and the model is
    /// what every other decision in this file is made against.
    private func isPictureRow(_ id: String) -> Bool {
        guard case .bubble(let b)? = rowModels[id]?.content else { return false }
        switch b.body {
        case .media, .album: return true
        default: return false
        }
    }

    /// The sender name (and its mark, role chip, forwarded line) is drawn by the row over the bubble,
    /// not inside the bubble box, so the bubble snapshot shows a blank where it was. Each one is
    /// copied onto the lifted snapshot at its place (owner 2026-10-23: "dont hide name").
    private func addLiftOverlays(of cell: MessageRowCell, to snap: UIView, frame: CGRect) {
        for v in cell.liftOverlays {
            let r = v.convert(v.bounds, to: nil)
            guard frame.intersects(r), let copy = v.snapshotView(afterScreenUpdates: false) else { continue }
            copy.frame = r.offsetBy(dx: -frame.minX, dy: -frame.minY)
            snap.addSubview(copy)
        }
    }

    /// ⛔ THE LIFTED BUBBLE KEEPS ITS COLOUR OVER A MOVING WALLPAPER (owner 2026-11-06: "with an
    /// animated wallpaper, long-press and the bubble colour disappears"). There an incoming bubble is
    /// a live system blur (`.material`), and a snapshot cannot carry a live blur: the copy came out
    /// see-through over the menu's dimmed backdrop. The bubble's solid received colour goes behind
    /// the copy, in the bubble's own place and corners, so the lifted bubble reads as a bubble.
    /// ⚠️ IN A CONTAINER, UNDER THE SNAPSHOT: a snapshot view draws its picture beneath its own
    /// subviews, so a colour added inside it would have covered the bubble.
    private func withMaterialBacking(of cell: MessageRowCell, id: String, snap: UIView, frame: CGRect) -> UIView {
        guard case .bubble(let b)? = rowModels[id]?.content, b.fill.isWallpaperBlur else { return snap }
        let box = cell.previewBubble
        let r = box.convert(box.bounds, to: nil).offsetBy(dx: -frame.minX, dy: -frame.minY)
        // The same live glass the bubble wears in the chat, not a solid colour (owner 2026-11-06:
        // "long press bubble becomes full color, use the color you used before").
        let back = UIVisualEffectView(effect: UIBlurEffect(style: Theme.receivedBlurStyle))
        back.contentView.backgroundColor = Theme.receivedMaterialWash   // as the bubble wears it
        back.frame = r
        back.layer.cornerRadius = min(18, r.height / 2)
        back.layer.cornerCurve = .continuous
        back.clipsToBounds = true
        back.isUserInteractionEnabled = false
        back.autoresizingMask = [.flexibleWidth, .flexibleHeight]   // follows the overlay's resize
        let holder = UIView(frame: CGRect(origin: .zero, size: snap.bounds.size))
        holder.isUserInteractionEnabled = false
        holder.addSubview(back)
        snap.frame = holder.bounds
        snap.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        holder.addSubview(snap)
        return holder
    }

    /// A plain message lifts on a card of its own (2026-12-25): bare words over the menu's blurred
    /// backdrop would have nothing under them. The copy is taken from the row, name line and all.
    private func plainSource(_ cell: MessageRowCell, rect: CGRect)
        -> (source: UIView, snapshot: UIView, frame: CGRect)? {
        let host = cell.liftHost
        let shown = rect.intersection(host.bounds)
        guard !shown.isNull, shown.width > 1, shown.height > 1 else { return nil }
        // A moving sticker keeps moving, as in `bubbleSource`.
        let sticker = cell.stickerView, live = sticker?.liveCopy()
        if live != nil { sticker?.isHidden = true }
        let copy = host.plainSnapshot(in: shown, updates: live != nil)
        if live != nil { sticker?.isHidden = false }
        guard let copy else { return nil }
        let card = UIView(frame: CGRect(origin: .zero, size: rect.size))
        card.isUserInteractionEnabled = false
        card.backgroundColor = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0x1C / 255, green: 0x1C / 255, blue: 0x1E / 255, alpha: 1) : .white }
        card.layer.cornerRadius = min(16, rect.height / 2)
        card.layer.cornerCurve = .continuous
        card.clipsToBounds = true
        copy.frame = shown.offsetBy(dx: -rect.minX, dy: -rect.minY)
        copy.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        card.addSubview(copy)
        if let sticker, let live {
            live.frame = sticker.convert(sticker.bounds, to: host).offsetBy(dx: -rect.minX, dy: -rect.minY)
            card.addSubview(live)
        }
        return (cell.previewBubble, card, host.convert(rect, to: nil))
    }

    private func bubbleSource(at indexPath: IndexPath, id: String)
        -> (source: UIView, snapshot: UIView, frame: CGRect)? {
        guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
        if let native = cell as? MessageRowCell {
            if let rect = native.plainLiftRect { return plainSource(native, rect: rect) }
            // The lift has to include the reaction badges: they hang 13pt off the bubble's bottom
            // corner, and a snapshot of the bubble's own bounds slices them in half. `liftFrameInWindow`
            // is the bubble unioned with its badges, which is what the SwiftUI path expressed as
            // `bottomOverhang: 13` on its published rect.
            let frame = liftCap(native.liftFrameInWindow, id: id)
            let inBubble = native.previewBubble.convert(frame, from: nil)
            // An animated sticker keeps moving in the menu (owner 2026-10-21): the snapshot is taken
            // without it and a live copy is laid in its place. A still sticker returns no copy and
            // takes the ordinary snapshot.
            if let sticker = native.stickerView, let live = sticker.liveCopy() {
                let stickerFrame = sticker.convert(sticker.bounds, to: nil)
                sticker.isHidden = true
                let snap = native.previewBubble.resizableSnapshotView(from: inBubble,
                                                                      afterScreenUpdates: true,
                                                                      withCapInsets: .zero)
                sticker.isHidden = false
                guard let snap else { return nil }
                live.frame = stickerFrame.offsetBy(dx: -frame.minX, dy: -frame.minY)
                snap.addSubview(live)
                addLiftOverlays(of: native, to: snap, frame: frame)
                return (native.previewBubble, withMaterialBacking(of: native, id: id, snap: snap, frame: frame), frame)
            }
            guard let snap = native.previewBubble.resizableSnapshotView(from: inBubble,
                                                                       afterScreenUpdates: false,
                                                                       withCapInsets: .zero) else { return nil }
            addLiftOverlays(of: native, to: snap, frame: frame)
            return (native.previewBubble, withMaterialBacking(of: native, id: id, snap: snap, frame: frame), frame)
        }
        // Hosted (SwiftUI) row: crop the row snapshot to the published bubble rect. The bubble draws
        // its own rounded corners over a clear row background, so the crop needs no masking. When no
        // rect was published yet, fall back to the whole row content.
        if let rect = CMBubbleRects.rect(id).map({ liftCap($0, id: id) }) {
            let inContent = cell.contentView.convert(rect, from: nil)
            guard let snap = cell.contentView.resizableSnapshotView(from: inContent,
                                                                    afterScreenUpdates: false,
                                                                    withCapInsets: .zero) else { return nil }
            return (cell.contentView, snap, rect)
        }
        guard let snap = cell.contentView.snapshotView(afterScreenUpdates: false) else { return nil }
        return (cell.contentView, snap, cell.contentView.convert(cell.contentView.bounds, to: nil))
    }

    /// ⛔ owner, 2026-09-29: "keyboard open, long-press a message, the keyboard closes; after Close it
    /// comes back and the messages jump". Root cause (5-agent audit): the conversation's
    /// tap-to-close-keyboard (ThreadView `listBody`) has no duration limit, so the finger lifting off
    /// a LONG PRESS ended it too, during the 0.2s squeeze or with the menu already up, and it resigned
    /// the keyboard. With the keyboard gone under an open menu, Close then settled the list against
    /// the missing keyboard while the keyboard animated back: the jump. The press is stamped here,
    /// at its own lift, the same shape as `composerTouch` and `VoiceBubbleView.controlTouch`, and
    /// the tap stands down for it. A press shorter than the recogniser's 0.2s never reaches this
    /// method, so a real tap on the conversation still closes the keyboard.
    @objc private func handleCustomPress(_ g: UILongPressGestureRecognizer) {
        switch g.state {
        case .began:
            beginCustomMenu(at: g.location(in: collectionView))
        case .changed:
            activeMenu?.overlay.fingerMoved(to: g.location(in: nil))
        case .ended, .cancelled, .failed:
            // The finger that long-pressed is lifting: ThreadView's tap-to-close-keyboard hears this
            // same lift and must not treat it as a tap (see `MessagePressStamp`).
            MessagePressStamp.last = Date()
            if let menu = activeMenu {
                // Owner audit 2026-10-06 chat #65: only a real lift may pick the highlighted row. A
                // cancel (banner, call, app resigning) used to take this same path and could run it.
                if g.state == .ended {
                    menu.overlay.fingerEnded(at: g.location(in: nil))
                } else {
                    menu.overlay.fingerCancelled()
                }
            } else {
                squeezeToken &+= 1   // the press died while the squeeze ripened → no menu
                // AND drop the land gate. beginCustomMenu holds it for 8s expecting the menu (or the
                // passive 0.25s hold recognizer) to release it; a press let go between 0.20s and
                // 0.25s hits neither, so new messages sat frozen for the full 8s (audit).
                // ⛔ AND LAND WHAT IT HELD (owner 2026-11-12, late reaction badge). Opening the gate
                // alone left a reaction parked during the press waiting for some later, unrelated
                // land. The gate stays only while the bubble can still be springing back (0.2 s
                // in + 0.2 s out: a cell must not be laid out under a live transform), then flushes.
                interactionHoldUntil = Date().addingTimeInterval(0.45)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.settleFlush() }
                // Chat #64: no menu came, so a jump parked by this press runs now.
                DispatchQueue.main.async { [weak self] in self?.releaseParkedNewestJump() }
            }
        default: break
        }
    }

    /// A right click opens the long-press menu straight away, as a press lifted over nothing leaves
    /// it: up, waiting for the next click on a row or an emoji.
    @objc private func handleSecondaryClick(_ g: UITapGestureRecognizer) {
        guard g.state == .ended, activeMenu == nil else { return }
        let loc = g.location(in: collectionView)
        guard let ip = collectionView.indexPathForItem(at: loc),
              let id = dataSource.itemIdentifier(for: ip),
              let src = bubbleSource(at: ip, id: id) else { return }
        let actions = customMenuActions(id)
        guard !actions.isEmpty else { return }
        MessagePressStamp.last = Date()   // the click is not a tap on the list (see `handleCustomPress`)
        // No land gate here: `presentCustomMenu` raises `contextMenuVisible`, which holds lands
        // for as long as the menu is up.
        presentCustomMenu(id: id, actions: actions, src: src)
        activeMenu?.overlay.fingerCancelled()
    }

    /// the reference app's two-beat open: the press has already ripened (0.2s), now the bubble squeezes to 0.95
    /// for 0.2s more. Finger still down at the end → present; lifted → bounce back, nothing opens.
    private func beginCustomMenu(at loc: CGPoint) {
        guard activeMenu == nil,
              let ip = collectionView.indexPathForItem(at: loc),
              let id = dataSource.itemIdentifier(for: ip),
              id == pressDownId,   // chat #27: never a row that moved under the finger
              let src = bubbleSource(at: ip, id: id) else { return }
        let actions = customMenuActions(id)
        guard !actions.isEmpty else { return }
        interactionHoldUntil = Date().addingTimeInterval(8)   // land gate up while the menu ripens
        squeezeToken &+= 1
        let token = squeezeToken
        UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState]) {
            self.setSqueeze(src.source, 0.95)
        } completion: { _ in
            let pressStillDown = self.customPress.state == .began || self.customPress.state == .changed
            guard token == self.squeezeToken, pressStillDown, self.activeMenu == nil else {
                UIView.animate(withDuration: 0.2) { self.setSqueeze(src.source, 1) }
                return
            }
            self.presentCustomMenu(id: id, actions: actions, src: src)
        }
    }

    /// The row's parts drawn over the bubble from outside it (sender name, mark, role chip, forwarded
    /// line), when `source` is a native row's bubble. Empty for anything else.
    private func squeezeRiders(of source: UIView) -> [UIView] {
        var v: UIView? = source.superview
        while let s = v, !(s is MessageRowCell) { v = s.superview }
        guard let cell = v as? MessageRowCell, cell.previewBubble === source else { return [] }
        return cell.liftOverlays
    }

    /// ⛔ THE NAME SQUEEZES WITH THE POST (owner 2026-11-12, channel quote post: on long-press the
    /// bubble zoomed out but the channel name above its words stayed full size where it was, hanging
    /// off the shrunk bubble's corner). The name, mark, role chip and forwarded line are the row's
    /// own views, not the bubble's children, so the bubble's transform never reached them. Each one
    /// now scales about the BUBBLE's centre (not its own), so it stays at its place in the bubble.
    private func setSqueeze(_ source: UIView, _ scale: CGFloat) {
        source.transform = scale == 1 ? .identity : CGAffineTransform(scaleX: scale, y: scale)
        guard let parent = source.superview else { return }
        let c = source.center
        for v in squeezeRiders(of: source) {
            guard scale != 1, let vp = v.superview else { v.transform = .identity; continue }
            let vc = vp.convert(v.center, to: parent)
            let move = CGPoint(x: (1 - scale) * (c.x - vc.x), y: (1 - scale) * (c.y - vc.y))
            v.transform = CGAffineTransform(translationX: move.x, y: move.y).scaledBy(x: scale, y: scale)
        }
    }

    private func presentCustomMenu(id: String, actions: [CMAction],
                                   src: (source: UIView, snapshot: UIView, frame: CGRect)) {
        guard let window = view.window else {
            UIView.animate(withDuration: 0.2) { self.setSqueeze(src.source, 1) }
            return
        }
        // Shadow-friendly wrapper: the overlay shadows the container, the snapshot keeps its alpha.
        // The snapshot MUST resize with the container — the overlay shrinks a tall message's frame to
        // fit bar + message + menu, and without this mask the picture inside stayed original size and
        // spilled off the screen's right edge while the menu parked on top of it (the owner's
        // long-message screenshot, build 414). A snapshot view stretches its captured content to its
        // bounds, so the flexible mask is the whole fix.
        src.snapshot.frame = CGRect(origin: .zero, size: src.frame.size)
        src.snapshot.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let container = UIView(frame: CGRect(origin: .zero, size: src.frame.size))
        container.addSubview(src.snapshot)

        let react = customReactConfig(id).map { cfg in
            CMReactConfig(emojis: cfg.emojis, selected: cfg.selected,
                          extras: cfg.extras, showsMore: cfg.more) { [weak self] selection in
                self?.onCustomReact(id, selection)
            }
        }
        // My messages hug the right edge; alignment follows the bubble's own side.
        let alignRight = src.frame.midX > window.bounds.midX

        // ⚠️ ARMED FIRST, BEFORE THE KEYBOARD IS TOUCHED. `onMenuCloseKeyboard` resigns the first
        // responder synchronously, which posts the hide notification on this same turn — so if the
        // flag were set after it (as it was), `updateInsets` would already have walked the list by
        // the time the guard existed.
        contextMenuVisible = true
        // ⛔ THE KEYBOARD GOES DOWN FOR THE MENU AND COMES BACK AFTERWARDS, AND THE LIST DOES NOT
        // MOVE EITHER WAY. The owner's own words, 2026-08-27, ruling on this directly:
        //
        //   "The keyboard may be hidden as part of the long-press interaction, but the message list
        //    must remain completely stable… When the user closes the context menu, the keyboard
        //    should come back automatically, without changing the message list's scroll position."
        //
        // ⚠️ AND THAT REVERSES WHAT THIS BLOCK USED TO SAY. It read the reference's delegate as never
        // dismissing for a message menu and hard-wired this to `false`, which is what left the menu
        // to be drawn under a keyboard that was still up. His ruling is the authority on which
        // behaviour we want, and it is also the model the surrounding code was BUILT for: the two
        // callbacks, the `keyboardWasUp` field on `activeMenu`, and the deliberate flag ordering in
        // `customMenuDidEnd` all exist for exactly this and were doing nothing.
        //
        // THE LIST STAYING STILL IS `contextMenuVisible`, ARMED ON THE LINE ABOVE THIS ONE — before
        // the keyboard is touched, because the resign posts its hide notification synchronously on
        // this same turn. With the flag already up, `updateInsets` stands down and the clearance
        // change is absorbed without walking the conversation. Coming back is the mirror image and is
        // deliberately NOT symmetric: see the note in `customMenuDidEnd` for why the flag is dropped
        // BEFORE the keyboard is restored.
        // ⛔ REVERSED ON HIS WORD, 2026-09-28: "when the keyboard is open and I try to react, the
        // keyboard closes by itself and the reaction does not work, fix it". The 08-27 ruling
        // below (keyboard down for the menu, back after) is history. The keyboard now STAYS UP and
        // the menu opens in its own window above the keyboard's (`presentsAboveKeyboard`), which
        // is the reference app's model and the machinery 90195a37 built for it. Nothing moves, so
        // there is nothing to restore: `keyboardWasUp` is false and `onMenuCloseKeyboard` is not
        // called.
        let keysUp = keyboardIsUp
        let keyboardWasUp = false
        let overlay = CMOverlay(previewView: container, sourceFrame: src.frame,
                                alignRight: alignRight, actions: actions, react: react) { [weak self] in
            self?.customMenuDidEnd()
        }
        // The lifted copy carries the name (addLiftOverlays), so the row's own name goes with the
        // bubble while the menu is up, and both come back at customMenuDidEnd.
        menuRiders = squeezeRiders(of: src.source)
        src.source.isHidden = true
        setSqueeze(src.source, 1)
        menuRiders.forEach { $0.isHidden = true }
        activeMenu = (overlay, src.source, keyboardWasUp)
        contextMenuVisible = true
        contextMenuSourceId = id
        // The pressed CELL goes touch-dead for the menu's lifetime: cutting it cancels the hosted
        // SwiftUI tap that was still tracking this finger — without this, lifting over a photo fired
        // its open-tap underneath the menu (user: "when long press some photo will open").
        if let ip = dataSource.indexPath(for: id), let cell = collectionView.cellForItem(at: ip) {
            cell.isUserInteractionEnabled = false
            activeMenuCell = cell
        }
        // The scroll stays LOCKED while the menu is up (exclusivity already prevents the pressing
        // finger's pan; this also blocks a second finger from scrolling the chat behind the blur).
        collectionView.panGestureRecognizer.isEnabled = false
        // ⛔ NO WINDOW OF ITS OWN ANY MORE, AND THE LINE ABOVE IS WHY. That machinery exists to let
        // the menu out-draw a keyboard that is still on screen; the keyboard is now on its way down
        // before this line runs, so there is nothing to out-draw. Leaving it on would publish the
        // menu into a second window for no reason, and a window above the app's is something every
        // sheet presented later has to be reasoned about — the more-emoji picker already needed a
        // special case for exactly that. `keyboardIsUp` would still read true here, because the guide
        // travels with the keys' animation, so this is set flatly rather than asked.
        overlay.presentsAboveKeyboard = keysUp   // (the note above is the 08-27 era; see the top of this block)
        // The keys' top in window coordinates, so the menu never lays its list under them (owner,
        // 2026-09-29).
        // ⛔ FROM `keyboardOverlap`, NOT FROM `keyboardTracker` — owner, 2026-09-30, third report.
        // The tracker hangs from the SYSTEM guide, which does not move in this shell (see
        // `adoptSystemKeyboardGuide`): it sat at the resting strip with the keys up, so the menu
        // was handed a "keyboard top" near the bottom of the screen and laid out as if there were
        // no keyboard. `keyboardOverlap` is the height the composer itself rides, measured from
        // this view's bottom, so the edge is taken in the view and converted.
        overlay.keyboardTop = keysUp
            ? view.convert(CGPoint(x: 0, y: view.bounds.maxY - keyboardOverlap), to: nil).y
            : nil
        // ⛔ THE KEYBOARD THE MENU CLOSES TAKES THE LIST WITH IT (owner 2026-11-07: after closing, the
        // post jumped). The list stood still for the keys going down, then paid the whole move after
        // the bubble had flown home to its old spot. Now it follows the keys at once, hidden under the
        // blur, and the bubble flies home to where its row is now.
        overlay.onWillCloseKeyboard = { [weak self] in
            guard let self else { return }
            self.contextMenuVisible = false
        }
        let source = src.source
        // A plain message's copy is bigger than its box (the name line is on it, 2026-12-25), so it
        // goes home by the same step from the box that it was lifted with.
        var step: CGVector?
        if rowModels[id]?.plain == true {
            let box = source.convert(source.bounds, to: nil)
            step = CGVector(dx: src.frame.minX - box.minX, dy: src.frame.minY - box.minY)
        }
        let lifted = src.frame.size
        overlay.liveSourceFrame = { [weak overlay, weak source] in
            guard let overlay, overlay.closedKeyboard, let source, source.window != nil else { return nil }
            let box = source.convert(source.bounds, to: nil)
            guard let step else { return box }
            return CGRect(origin: CGPoint(x: box.minX + step.dx, y: box.minY + step.dy), size: lifted)
        }
        overlay.present(in: window, startAtSqueeze: true)
    }

    /// The overlay finished its return spring: unhide the real bubble, drop the gates, settle.
    /// Take the menu down from the outside — the screen is going away, so there is nobody left to
    /// dismiss it by tapping. `customMenuDidEnd` is the shared teardown, and calling it directly
    /// rather than through the overlay's own completion is deliberate: on a pop there may be no next
    /// runloop turn on this controller for a completion block to arrive in.
    private func dismissCustomMenu(animated: Bool) {
        guard let menu = activeMenu else { return }
        menu.overlay.dismiss(animated: animated)
        customMenuDidEnd(restoringKeyboard: false)
    }

    private func customMenuDidEnd(restoringKeyboard: Bool = true) {
        guard let menu = activeMenu else { return }
        RxTrace.begin("menu ended y=\(collectionView.contentOffset.y) keyboardWasUp=\(menu.keyboardWasUp)")
        menu.sourceView.isHidden = false
        menu.sourceView.transform = .identity
        menuRiders.forEach { $0.isHidden = false; $0.transform = .identity }
        menuRiders = []
        activeMenuCell?.isUserInteractionEnabled = true
        activeMenuCell = nil
        collectionView.panGestureRecognizer.isEnabled = true
        // ⛔ CLEAR THE FLAG BEFORE THE KEYBOARD COMES BACK. Theirs is asymmetric on purpose, and
        // their own sequencing proves it: the menu controller is niled as the out-animation
        // completes, and only then does `popKeyBoard()` run — so the keyboard-show layout passes
        // land with `isPresentingContextMenu == false` and ARE compensated.
        //
        // Dismissing the keyboard for the menu is uncompensated (the list must not move); restoring
        // it afterwards is compensated (the list must come back). Restoring while the flag was still
        // up would suppress the return shift and leave the conversation a keyboard's height short.
        activeMenu = nil
        contextMenuVisible = false
        contextMenuSourceId = nil
        // Not when the screen itself is leaving: raising the keyboard on a chat being popped puts it
        // up over whatever comes next.
        if restoringKeyboard, menu.keyboardWasUp { onMenuRestoreKeyboard() }
        interactionHoldUntil = Date()
        // Owner audit 2026-10-06 chat #36: pay an inset shift the menu stood down for. Not when the
        // screen itself is leaving.
        if restoringKeyboard, owedShiftAtOffset != nil { updateInsets() }
        settleFlush()   // land everything the menu held back
        // A reaction picked from this menu usually lands while the menu is still up, when
        // `restoreReaderPosition` stands down; this is the first moment it may act on it.
        restoreReaderPosition()
        // Chat #64: a jump parked while the press owned the touch runs now (not on a screen that
        // is leaving), on the next turn so it never runs inside the menu's teardown.
        if restoringKeyboard {
            DispatchQueue.main.async { [weak self] in self?.releaseParkedNewestJump() }
        }
    }

    // THE REAL MENU LIFETIME, from UIKit, replacing a long-press proxy that could not see it.
    //
    // the reference app's land gate blocks on `collectionViewActiveContextMenuInteraction.contextMenuVisible`. Ours
    // approximated that with the passive long-press recogniser, whose window closes one second after the
    // finger lifts â€” but a menu ACTION is tapped seconds later, while the user reads the menu. So when
    // "Select" was chosen, the gate was already wide open and the route flip it triggers (selection mode
    // routes every row to the SwiftUI cell, so every visible row RELOADS) landed in the middle of the
    // menu's dismissal.
    //
    // A context menu dismisses by animating its lifted preview back INTO the source cell. Destroy that
    // cell mid-flight and the animation has nowhere to land: it strands the system's full-screen blurred
    // backdrop on screen with no menu on it, which is the user's "when I select, all screen is going
    // blur". Waiting for the animator's completion is the whole fix.
    func collectionView(_ collectionView: UICollectionView,
                        willDisplayContextMenu configuration: UIContextMenuConfiguration,
                        animator: UIContextMenuInteractionAnimating?) {
        contextMenuVisible = true
        // WHICH row the menu belongs to. The configuration's identifier IS the row id (see
        // contextMenuConfig). Only THIS cell must survive untouched until the dismissal ends — the
        // stranded-blur bug was its destruction mid-flight, not any other cell's. Knowing which one
        // lets the selection UI land on every OTHER row immediately (see refreshSelectionExceptMenuSource).
        contextMenuSourceId = configuration.identifier as? String
    }

    func collectionView(_ collectionView: UICollectionView,
                        willEndContextMenuInteraction configuration: UIContextMenuConfiguration,
                        animator: UIContextMenuInteractionAnimating?) {
        guard let animator else {
            contextMenuVisible = false; contextMenuSourceId = nil; settleFlush(); return
        }
        animator.addCompletion { [weak self] in
            self?.contextMenuVisible = false
            self?.contextMenuSourceId = nil
            self?.settleFlush()   // land everything the menu held back, now that the cell is free
        }
    }

    // MARK: - Scroll observation

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        // owner audit 2026-10-06 chat #41: its two siblings stand down for our own stop and this one
        // did not, so the end of a glide that a NEWER glide had just replaced could clear the new
        // glide's flags mid-flight and open the land gate under it. An end is ignored when:
        // it comes from inside our own stop or glide start; no glide is in flight (it was already
        // completed by the arrival check or ended by the reader); or it arrives within a few frames
        // of a new glide setting off while the list is nowhere near that glide's target.
        guard !ignoringScrollEvents, !startingGlide else { return }
        guard programmaticScrollAnimating || sendAnimating else { return }
        if let t = glideTarget, abs(scrollView.contentOffset.y - t) > 2,
           CACurrentMediaTime() - glideStartedAt < 0.1 { return }
        sendAnimating = false
        scrollingAnimationDidComplete()
    }
    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        // owner audit 2026-10-06 chat #6: a pan ends a programmatic glide, and UIKit sends no end
        // callback for that, so the glide is closed here rather than by the 5s watchdog.
        guard !ignoringScrollEvents else { return }
        pendingJumpHighlight = nil   // the reader took over: no flash on a row they scrolled away from
        glideInterruptedByReader()
    }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { VideoStickerEngine.shared.noteScrollEnded() }   // video stickers resume (2026-12-01)
        guard !ignoringScrollEvents else { return }
        // The finger has left. If the keyboard shrank the inset out from under a reader who was at the
        // newest message (interactive dismissal), this is the first honest moment to put them back.
        if !decelerate { payOwedBottomPin(); restoreReaderPosition(); recordDistanceFromBottom(); reportReadingPosition(); settleFlush() }
        // The lift is the moment a jump asked for mid-drag becomes allowed. It runs whether the list
        // is about to coast or not: perform() kills the coast on its way past.
        releaseParkedNewestJump()
    }

    /// Owner audit 2026-10-06 chat #64: a drag also "ends" when a long press or a reply swipe takes
    /// the touch over (the press cancels the pan, the swipe disables it). The finger is still down
    /// there, on a lifting bubble or a swiped cell, and the parked jump used to run under it. It now
    /// stays parked until the menu or the swipe is over (`customMenuDidEnd`, `resetSwipe`, a press
    /// that dies before its menu), and runs then.
    private var pressOrSwipeOwnsTouch: Bool {
        activeMenu != nil || contextMenuVisible || swipingCell != nil
            || customPress.state == .began || customPress.state == .changed
    }
    private func releaseParkedNewestJump() {
        guard let animated = pendingNewestJump, !pressOrSwipeOwnsTouch else { return }
        pendingNewestJump = nil
        perform(.newest(animated: animated))
    }
    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        VideoStickerEngine.shared.noteScrollEnded()   // video stickers resume (2026-12-01)
        guard !ignoringScrollEvents else { return }   // our own stop, not the reader's — see stopScrolling
        payOwedBottomPin()   // owner audit 2026-10-06 chat #37
        restoreReaderPosition(); recordDistanceFromBottom(); reportReadingPosition(); settleFlush()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        // Video stickers hold their frame during a fast fling (2026-12-01, VideoStickerEngine). Only a
        // finger's scroll (or its coast) counts: a jump the list makes itself has no end event, and a
        // "fast" seen there would hold every sticker still until the next touch.
        if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating {
            VideoStickerEngine.shared.noteScroll(scrollView)
        }
        // ⚠️ DIAGNOSTIC (owner 2026-11-09, video IMG_1520: a chat opens on old messages, then snaps
        // to the newest half a second later). A big move in the first 5 s after the land, not by
        // a finger, with every flag that names a mover.
        let jumpY = scrollView.contentOffset.y
        if didFirstLand, !scrollView.isTracking, !scrollView.isDragging,
           Date().timeIntervalSince(landedAt) < 5, abs(jumpY - lastJumpLogY) > 150, jumpLogs < 6 {
            jumpLogs += 1
            DiagLog.add("JUMP# cid=\(cid.suffix(5)) y \(Int(lastJumpLogY))->\(Int(jumpY)) max=\(Int(maxContentOffsetY)) t=\(Int(Date().timeIntervalSince(landedAt) * 1000))ms send=\(sendAnimating) prog=\(programmaticScrollAnimating) newestJump=\(pendingNewestJump.map { "\($0)" } ?? "nil") repin=\(awaitingInitialRepin) pinUnread=\(pinUnreadLanding) held=\(Date() < landingHoldUntil) dist=\(lastKnownDistanceFromBottom.map { "\(Int($0))" } ?? "nil") rows=\(currentIds.count) target=\((landedTarget?.id ?? nil).map { String($0.suffix(5)) } ?? "nil")")
        }
        lastJumpLogY = jumpY
        if Self.scrollDiag { noteScrollTick(scrollView) }
        RxTrace.log("scroll y=\(scrollView.contentOffset.y) insetTop=\(scrollView.contentInset.top) h=\(scrollView.contentSize.height)")
        // A finger on the list ends the one-shot re-pin: whatever the insets do from here, this
        // reader has chosen where they are. See `repinIfTopInsetArrived`.
        if scrollView.isDragging || scrollView.isTracking { awaitingInitialRepin = false; endLandingHold(); revealNow() }
        // THE WALLPAPER SLICES FOLLOW THE SCROLL, BEFORE ANY OF THE GUARDS BELOW. An incoming bubble
        // on a wallpaper shows the piece of blurred wallpaper that sits under it (see
        // `WallpaperBlur`), and a cell that scrolls is moved by this view's offset, not laid out — so
        // nothing else would ever tell the slice it has moved. This is the reference app's
        // `updateScrollingContent`, called on every tick including the ones the pill and the
        // read-tracking below deliberately ignore: a programmatic scroll and a capture freeze both
        // still move the bubbles across the picture.
        WallpaperBlurSliceView.repositionAll()
        BubbleFillView.repositionGradients()   // a gradient chat colour is cut from the screen, like the slices
        // A group sender's photo follows their run of messages (owner 2026-10-26, pinRunAvatars).
        // Placed once at the end of the layout pass this scroll causes (audit L10).
        requestRunAvatarPin()
        guard !ignoringScrollEvents else { return }   // ditto: a stop is not a scroll
        // A finger dragging the keyboard down moves the guide, and the bar with it, on this event.
        followKeyboardUnderFinger()
        if scrollView.isDragging || scrollView.isTracking || scrollView.isDecelerating {
            // ⛔ NOTHING IS LATCHED HERE ANY MORE. A `readerHasScrolled` flag used to be raised on
            // this line and never lowered, and it permanently disabled the only two-directional
            // bottom correction in the file — so the chat behaved one way before the reader's first
            // drag and another way for the rest of its life. The reader's place is a live fact,
            // recorded on the next line and re-read whenever it is needed; see `restoreReaderPosition`.
            lastStableOffset = scrollView.contentOffset.y
            recordDistanceFromBottom()   // the reader is choosing a position; remember it
            userScrolledSinceTimer = true
            // Topmost visible row, for the floating date pill. Owner audit 2026-10-06 chat #66: this
            // ran `viewportIndexPaths()` every frame (an attributes object per live cell, a filter and
            // a sort, for `.first`). The layout's frames are stacked in order, so the same row is a
            // binary search with no allocation.
            updateScrollingDate()
        } else if !isNearNewest {
            // Owner audit 2026-10-06 chat #67: a programmatic landing (a jump to an old reply, a
            // restored place) inside the three-screen zone never asked for the next page until the
            // reader dragged again. A move away from the newest end may page too. Not at the newest
            // end, so a send or arrival in a short chat does not ask for history on every message.
            // The repository refuses a page with none left or one already in flight.
            userScrolledSinceTimer = true
        }
        // Heavier per-scroll work (pagination trigger, the isAtBottom SwiftUI write) is DEBOUNCED onto a
        // 0.1s one-shot timer on the COMMON runloop mode: scrollViewDidScroll itself stays cheap and never
        // mutates state that re-enters layout inline.
        scheduleScrollWorkTimer()
    }

    // MARK: - Disable Sharing › No Screenshots

    /// ⛔ THE LIST MOVES INTO THE SECURE CANVAS WHILE NO SCREENSHOTS IS ON — owner, 2026-10-03.
    /// The canvas of a secure text field is left out of screenshots and recordings, and a view inside
    /// it inherits that: the one-time photo's mechanism (`CaptureProtected`), applied to the list in
    /// place so nothing about how it scrolls or lays out changes. Moved on a change only, and the
    /// offset is put back, because a scroll view re-parented mid-read must not jump.
    /// Screen recording is the guaranteed half: the list is hidden while `UIScreen.isCaptured`.
    /// ⚠️ If iOS does not hand over the canvas, the list stays where it is and only the recording
    /// half applies — the failure mode `CaptureProtected` documents.
    private let captureField = UITextField()
    /// The chat header's blur — see `ChatHeaderBlurView`.
    private let headerBlur = ChatHeaderBlurView()

    /// The long-press peek has no header, so it shows no header blur (owner, 2026-10-11).
    func setHeaderBlurHidden(_ hidden: Bool) {
        if headerBlur.isHidden != hidden { headerBlur.isHidden = hidden }
    }

    /// From the top of the screen to 34pt below the bar and never under 100pt, the reference chat's
    /// reach. `safeAreaInsets.top` on this full-screen view is the status bar plus the bar.
    private func layoutHeaderBlur(animated: Bool = false) {
        // A pinned bar keeps the full reach; without one the blur stops closer to the bar.
        let tail = topOverlayHeight > 0.5 ? ChatHeaderBlurView.tailBelowBar : ChatHeaderBlurView.tailBelowBarNoPin
        let height = max(ChatHeaderBlurView.minHeight, view.safeAreaInsets.top + tail)
        let frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: height)
        if headerBlur.frame != frame {
            // ⛔ ON A PIN OR UNPIN THE BLUR'S EDGE EASES WITH THE BAR (owner 2026-11-21, animation
            // pass: the lower edge snapped 18pt while the pinned bar was still fading). Same length
            // as the bar's 0.4 s; the blur view eases its fade mask in step (`layoutSubviews`).
            // Never on the first frames, on a width change or for Reduce Motion.
            if animated, didReveal, view.window != nil, !UIAccessibility.isReduceMotionEnabled,
               headerBlur.frame.width == frame.width, headerBlur.frame.height > 0 {
                UIView.animate(withDuration: 0.4, delay: 0,
                               options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                    self.headerBlur.frame = frame
                    self.headerBlur.layoutIfNeeded()
                }
            } else {
                headerBlur.frame = frame
            }
        }
        // The chat's own background, lined up with the screen (see `ChatHeaderBlurView`).
        headerBlur.update(cid: cid, screenSize: view.bounds.size)
        // Above the list, wherever the list is (it moves into the secure canvas and back).
        let list: UIView = collectionView.superview === view ? collectionView : (collectionView.superview ?? collectionView)
        if let li = view.subviews.firstIndex(of: list), let hi = view.subviews.firstIndex(of: headerBlur), hi < li {
            view.insertSubview(headerBlur, aboveSubview: list)
        }
    }
    private var captureCanvas: UIView?
    private var captureOn = false
    private var captureObserver: NSObjectProtocol?

    func setCaptureProtected(_ on: Bool) {
        guard on != captureOn, isViewLoaded else { return }
        captureOn = on
        // ⛔ THE READER'S PLACE AS A DISTANCE FROM THE NEWEST MESSAGE, NOT A RAW OFFSET — owner,
        // 2026-10-03: switching Restricted Chat on or off sent the messages up and under the
        // composer. Moving the list re-runs its layout and inset pass, and writing the OLD offset
        // back over that left the list short of its own bottom by the composer. Measured from the
        // bottom, the place survives whatever the insets do.
        let fromBottom = max(0, maxContentOffsetY - collectionView.contentOffset.y)
        if on {
            if captureCanvas == nil, let canvas = SecureCanvas.of(captureField) {
                canvas.subviews.forEach { $0.removeFromSuperview() }
                canvas.isUserInteractionEnabled = true
                captureCanvas = canvas
            }
            if let canvas = captureCanvas, collectionView.superview === view {
                let index = view.subviews.firstIndex(of: collectionView) ?? 0
                collectionView.removeFromSuperview()
                canvas.removeFromSuperview()
                CaptureProtectedController<EmptyView>.pin(canvas, in: view)
                CaptureProtectedController<EmptyView>.pin(collectionView, in: canvas)
                // ⛔ BACK TO ITS OWN LAYER AFTER `pin` — owner, 2026-10-03, second report: the
                // bubbles drew OVER the composer after Restricted Chat was switched. `pin` calls
                // `addSubview`, which puts the view on TOP of the page, above the composer, the date
                // pill and the jump button. Re-inserting at the saved index after it is what keeps
                // the list where it was. (An earlier fix put it "below the composer" instead, which
                // hid this, and was then removed as unneeded: that is how the bug came back.)
                view.insertSubview(canvas, at: index)
            }
            if captureObserver == nil {
                captureObserver = NotificationCenter.default.addObserver(
                    forName: UIScreen.capturedDidChangeNotification, object: nil, queue: .main
                ) { [weak self] _ in self?.applyRecordingHide() }
            }
        } else if let canvas = captureCanvas, collectionView.superview === canvas {
            let index = view.subviews.firstIndex(of: canvas) ?? 0
            collectionView.removeFromSuperview()
            canvas.removeFromSuperview()
            CaptureProtectedController<EmptyView>.pin(collectionView, in: view)
            view.insertSubview(collectionView, at: index)   // after `pin`, which puts it on top — see above
        }
        // Owner audit 2026-10-06 chat #56: the recording observer belongs to the "on" state. It used
        // to stay until deinit and keep firing for a chat that no longer restricts anything.
        if !on, let obs = captureObserver {
            NotificationCenter.default.removeObserver(obs)
            captureObserver = nil
        }
        view.layoutIfNeeded()
        layoutHeaderBlur()   // the header blur back above the list's new place
        // The insets first (the composer's clearance, against the list's new place in the tree),
        // then the reader back at the same distance from the newest message.
        updateInsets()
        collectionView.layoutIfNeeded()
        collectionView.setContentOffset(
            CGPoint(x: 0, y: max(minContentOffsetY, maxContentOffsetY - fromBottom)), animated: false)
        recordDistanceFromBottom()
        applyRecordingHide()
    }

    private func applyRecordingHide() {
        collectionView.isHidden = captureOn && UIScreen.main.isCaptured
    }

    private func scheduleScrollWorkTimer() {
        guard scrollWorkTimer == nil else { return }
        let t = Timer(timeInterval: 0.1, repeats: false) { [weak self] _ in self?.scrollWorkTimerDidFire() }
        scrollWorkTimer = t
        RunLoop.main.add(t, forMode: .common)   // .common or it won't fire during scrolling
    }

    private func scrollWorkTimerDidFire() {
        scrollWorkTimer?.invalidate()
        scrollWorkTimer = nil
        guard isViewLoaded else { return }
        // The jump-to-latest button's affordance, coalesced to at most ten writes a second.
        let atBottom = isNearNewest
        if coordinator.parent.isAtBottom != atBottom { coordinator.parent.isAtBottom = atBottom }
        let showJump = shouldShowJumpButton
        if jumpButtonVisible != showJump {
            jumpButtonVisible = showJump
            coordinator.parent.onJumpButtonVisibility(showJump)
        }
        if userScrolledSinceTimer { autoLoadMoreIfNeeded() }
        userScrolledSinceTimer = false
    }

    // Page history in when the reader gets within three screens of the OLDEST loaded row, the top of the
    // content. Throttled; there is no zone-entry debounce, a short page leaves the reader inside the zone
    // and the time throttle alone lets the chain continue until content outruns the threshold.
    private func autoLoadMoreIfNeeded(afterLand: Bool = false) {
        guard didReveal else { return }
        let threshold = max(72, collectionView.bounds.height * 3)
        guard collectionView.contentOffset.y - minContentOffsetY <= threshold,
              // ⚠️ THIS WAS 2 SECONDS AND IT WAS THE WALL. Three screens of lead is generous, but a
              // hard flick clears three screens in well under two seconds — so the reader arrived at
              // the oldest row with the next page still forbidden and the scroll stopped dead. That
              // is the "their scroll never stops until you reach the beginning" the owner described,
              // and it was our own limit doing it, not the network.
              //
              // It only has to swallow a burst of identical asks in the same instant. The repository
              // already refuses a second `loadOlder` while one is in flight, so serialising was never
              // this timer's job.
              afterLand || Date().timeIntervalSince(lastLoadOlderAt) > 0.3 else { return }
        lastLoadOlderAt = Date()
        coordinator.parent.onReachedTop()
    }

    // Show the day of the topmost visible row while scrolling; fade ~1.2s after it stops. Runs entirely in
    // UIKit â€” no binding write, so scrolling never re-runs the SwiftUI conversation tree.
    // ⚠️ THIS RUNS ON EVERY SCROLL FRAME (owner, 2026-10-03, "scrolling has lag"), so it does no
    // work a frame does not need: the day is formatted only when the top row changes, and the fade
    // is ONE pending timer that re-checks the last touch when it fires, instead of a timer cancelled
    // and re-armed 120 times a second.
    private func hideParkedDate() {
        lastDateId = nil
        dateFadeWork?.cancel()
        dateFadeWork = nil
        datePill.layer.removeAllAnimations()
        datePill.alpha = 0
    }

    private func updateScrollingDate() {
        let plain = rowModels.values.first?.plain == true
        var readable = collectionView.bounds
        if plain {
            let offset = collectionView.adjustedContentInset.top + 6
            readable.origin.y += offset
            readable.size.height = max(0, readable.height - offset)
        }
        guard let index = layout.topItem(in: readable) else {
            if plain { hideParkedDate() }
            return
        }
        let path = IndexPath(item: index, section: 0)
        if plain, let cell = collectionView.cellForItem(at: path) as? MessageRowCell,
           let midY = cell.inlineDateMidY(in: collectionView), midY > readable.minY {
            hideParkedDate()
            return
        }
        updateDatePill(topId: dataSource.itemIdentifier(for: path))
    }

    private func updateDatePill(topId: String?) {
        guard didReveal, let topId else { return }
        if topId != lastDateId {
            guard let label = dayLabelFor(topId) else { return }
            lastDateId = topId
            // A new day while the pill is up cross-fades the words and eases the width instead of
            // snapping (owner 2026-11-21, animation pass). The dissolve runs on the label only, never
            // on the glass, which would blink. Only when the day really changes, which is rare next
            // to the scroll frames this runs on; a hidden pill just takes the words.
            if dateLabel.text != label, datePill.alpha > 0.01 {
                UIView.transition(with: dateLabel, duration: 0.15,
                                  options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
                    self.dateLabel.text = label
                }
                if !UIAccessibility.isReduceMotionEnabled {
                    UIView.animate(withDuration: 0.15, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
                        self.datePill.superview?.layoutIfNeeded()
                    }
                }
            } else {
                dateLabel.text = label
            }
        }
        if datePill.alpha < 1 {
            UIView.animate(withDuration: 0.15) { self.datePill.alpha = 1 }
        }
        lastDateTouch = CACurrentMediaTime()
        if dateFadeWork == nil { scheduleDateFade(after: Self.dateFadeDelay) }
    }

    private static let dateFadeDelay: CFTimeInterval = 1.2
    private var lastDateTouch: CFTimeInterval = 0

    private func scheduleDateFade(after delay: CFTimeInterval) {
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.dateFadeWork = nil
            let idle = CACurrentMediaTime() - self.lastDateTouch
            if idle < Self.dateFadeDelay {
                self.scheduleDateFade(after: Self.dateFadeDelay - idle)   // still scrolling: wait out the rest
                return
            }
            UIView.animate(withDuration: 0.35) { self.datePill.alpha = 0 }
        }
        dateFadeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    // MARK: - Screenshot recovery

    // iOS 26 full-page screenshots scroll the view PROGRAMMATICALLY (no drag flags) right after the
    // notification, to capture every page. Freeze all landings for the capture window and snap back to the
    // last stable offset once it has finished.
    // MARK: - Voice pause / continue (the recording's floating control)

    /// ⛔ THIRD HOME, AND THE ONE WHERE TOUCHES PROVABLY LAND — owner, 2026-08-25, build 682: "still
    /// is not working pause button". As a SwiftUI overlay over this list it was dead (08-24), and as
    /// the composer bar's own subview reaching outside its bounds it was dead again: the hosting
    /// view resolves hits from its own layout and never asks a platform view about points outside
    /// the frame SwiftUI gave it. The region ABOVE the bar belongs to THIS view — the jump arrow
    /// beside it takes taps every day — so the button lives here, told what to be by ThreadView.
    var onVoiceControlTap: () -> Void = {}
    private var voiceControlButton: UIButton?
    private var voiceControlKind = 0          // 0 none · 1 pause · 2 continue (reviewing)
    /// The bar's side inset, written by `positionBottomBar` — the one place that decides it.
    private var voiceControlInset: CGFloat = 20

    /// Build the bar on first sight, then hand it the state on every pass.
    ///
    /// ⚠️ NOT AUTO LAYOUT INSIDE THE BAR. `ChatComposerView` lays its contents out by frame from
    /// its own bounds — that is its whole design — so the container gives it a size and it does the
    /// rest. Only the OUTER insets are constraints, because those are what SwiftUI used to apply.
    func applyComposer(state: ChatComposerState, actions: ChatComposerActions,
                       recorder: AudioRecorder, margin: CGFloat) {
        // The container stamps the SAME clock the bar does, so the conversation's deferred dismissal
        // treats a tap in the margin around the bar exactly as it treats a tap on the bar itself.
        // Re-assigned on every pass because `actions` is rebuilt with the body.
        bottomBarContainer.onTouch = actions.barTouched
        let bar: ChatComposerView
        if let existing = composerBar as? ChatComposerView {
            bar = existing
        } else {
            bar = ChatComposerView(recorder: recorder)
            composerBar = bar
            bar.translatesAutoresizingMaskIntoConstraints = false
            bottomBarContainer.addSubview(bar)
            let lead = bar.leadingAnchor.constraint(equalTo: bottomBarContainer.leadingAnchor)
            let trail = bar.trailingAnchor.constraint(equalTo: bottomBarContainer.trailingAnchor)
            // ⛔ THEIRS, LITERALLY: `bottomView.bottomAnchor.constraint(equalTo:
            // keyboardLayoutGuide.topAnchor)`. It used to hang off the VIEW's bottom with the whole
            // keyboard band written into its constant. The constant is now only the product rule
            // (8pt above the keys, or sunk `composerRestDip` below the safe line at rest), never the
            // keyboard — that is the guide's job, and UIKit's.
            let bottom = bar.bottomAnchor.constraint(equalTo: keyboardGuide.topAnchor)
            let height = bar.heightAnchor.constraint(equalToConstant: 40)
            barLeading = lead; barTrailing = trail; barBottom = bottom; barHeightC = height
            NSLayoutConstraint.activate([lead, trail, bottom, height])
            // The container's TOP follows the bar's, so its height is a CONSEQUENCE of the bar's
            // layout rather than a number kept in step by hand. When the bar grows a reply preview
            // inside its own animation, the container grows in that same animation, and so does the
            // inset — which is exactly why theirs never jumps.
            let topPin = bottomBarContainer.topAnchor.constraint(equalTo: bar.topAnchor,
                                                                 constant: -Self.barTopPad)
            barTopPin = topPin
            NSLayoutConstraint.activate([topPin])
            // The bar asks for a new height when its contents change (a banner, a second line).
            // It arrives on the bar's OWN animation clock, and the container follows on the same
            // one — which is the same rule the keyboard block follows one level up.
            bar.onHeightChange = { [weak self] _ in self?.resizeBottomBar() }
        }
        // ⛔ NO INSET IS WRITTEN STRAIGHT ONTO A CONSTRAINT HERE. `positionBottomBar` is the one
        // writer of all three (bottom and both sides) and it derives them from the keyboard band,
        // so the rest/keyboard switch rides the keyboard's own animation block. Two things went
        // wrong when ThreadView's values were written here instead: the keyboard handler and this
        // method were two authors of one constraint, and the bottom one was NEVER written until the
        // first keyboard event — the composer rested on the screen edge (his 2026-08-26 report).
        // Coming back from selection / search / a blocked chat — see `hideComposer`.
        // The reference fades the returning panel in from 0 inside the same layout transition that
        // re-pins it, so the bar, its container and the list bottom arrive on one clock. Only a bar
        // that is coming BACK on a live screen fades; its first appearance lands at once.
        let cameBack = bar.isHidden
        let fadeBack = cameBack && view.window != nil
        if cameBack {
            composerGhost?.removeFromSuperview()
            composerGhost = nil
            if fadeBack { bar.alpha = 0 }
            bar.isHidden = false
            barTopPin?.isActive = true
        }
        composerMargin = margin
        positionBottomBar()
        bar.actions = actions
        bar.apply(state)
        if fadeBack {
            let moveLayout = !UIAccessibility.isReduceMotionEnabled
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                bar.alpha = 1
                if moveLayout {
                    self.resizeBottomBar()
                    self.view.layoutIfNeeded()
                }
            }
            if !moveLayout { resizeBottomBar() }
        } else {
            resizeBottomBar()
        }
    }

    /// A picture of the composer at the moment it left, fading out where it stood while SwiftUI's
    /// bar (selection, search, blocked) takes the bottom. The real bar is hidden AT ONCE, so every
    /// "hidden means hidden" guard in this file stays true from the first frame — only this
    /// static copy is still on screen, and it takes no touches.
    private var composerGhost: UIView?

    /// ⛔ THE COMPOSER LEAVES WHEN SOMETHING ELSE TAKES THE BOTTOM. The reference SWAPS its bottom
    /// bar — `updateBottomBar` installs the one the conversation currently needs and the previous
    /// one is gone. Ours built the composer once and never removed it, so entering selection,
    /// opening search, or a chat that is blocked / a message request / muted drew SwiftUI's bar on
    /// top of a composer that was still there and still taking taps. `canShowComposer`'s own note
    /// warns about two bars stacked; this is that, from the other side.
    ///
    /// ⚠️ HIDING IS NOT ENOUGH ON ITS OWN: a hidden view still takes part in Auto Layout, so the
    /// container's top pin would hold it open at the composer's full height. The pin comes out and
    /// the low-priority height constant (0) takes over, which is exactly the state the announcements
    /// list has always run in.
    func hideComposer() {
        guard let bar = composerBar, !bar.isHidden else { return }
        // The reference fades the dismissed panel to 0 on the layout transition. Ours fades a
        // snapshot (see `composerGhost`) so the real bar can be hidden this frame, as before.
        let live = view.window != nil && bar.bounds.width > 1 && bar.alpha > 0.01
        if live, let ghost = bar.snapshotView(afterScreenUpdates: false) {
            composerGhost?.removeFromSuperview()
            ghost.frame = bar.convert(bar.bounds, to: view)
            ghost.isUserInteractionEnabled = false
            view.insertSubview(ghost, aboveSubview: bottomBarContainer)
            composerGhost = ghost
            UIView.animate(withDuration: 0.2, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
                           animations: { ghost.alpha = 0 },
                           completion: { [weak self, weak ghost] _ in
                guard let ghost else { return }
                ghost.removeFromSuperview()
                if self?.composerGhost === ghost { self?.composerGhost = nil }
            })
        }
        bar.isHidden = true
        barTopPin?.isActive = false
        bottomBarHeight?.constant = 0
        if live, !UIAccessibility.isReduceMotionEnabled {
            UIView.animate(withDuration: 0.2, delay: 0,
                           options: [.curveEaseOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.updateInsets()
                self.view.layoutIfNeeded()
            }
        } else {
            updateInsets()
        }
    }

    /// The bar changed height — a reply preview arrived or left, the text grew a line.
    ///
    /// ⛔ THE INSET MOVES INSIDE THE SAME ANIMATION AS THE BAR. That is the entire reason their
    /// reply preview never jumps, and their own comment says so at the offset write: "This offset
    /// change will be animated by UIKit's UIView animation block which updateContentInsets() is
    /// called within." One animation, one curve, one layout pass — the bar grows, the container
    /// grows with it, the inset follows, and `updateInsets`'s lockstep shift keeps the reader on
    /// the same message.
    ///
    /// ⛔ NO ANIMATOR OF ITS OWN — the 2026-08-26 audit. Theirs animates in the TOOLBAR (one
    /// animator for the banner's alpha, its constraints and the layout), and the list follows
    /// because the toolbar's bounds observer runs inside that animator. This used to start a second
    /// spring here while the bar's contents ran their own 0.2s ease, so the banner faded in ahead of
    /// the frame. Now the bar calls this from INSIDE its own animation block (see
    /// `ChatComposerView.apply` and `textViewDidChange`), and every write below rides that block:
    /// the constants, the inset, and the one layout pass. Called outside any block — first sight —
    /// it lands at once, which is right for a bar that was not there a frame ago.
    private func resizeBottomBar() {
        // Hidden means hidden — the same rule as `syncBottomBarGeometry`, and for the same reason:
        // the collapsed container must stay collapsed until `applyComposer` puts the bar back.
        guard let bar = composerBar as? ChatComposerView, !bar.isHidden,
              let heightC = barHeightC, let containerC = bottomBarHeight else { return }
        let width = max(1, view.bounds.width - (barLeading?.constant ?? 0) * 2)
        let barH = bar.preferredHeight(forWidth: width)
        // The pad above the pill + the bar + everything below it (the keyboard and the bar's
        // bottom inset, both carried by `barBottom`). That total IS the content inset, which is why
        // it has to be complete — a term missing here is a term of clearance the newest message
        // loses, and it lands under the composer.
        let container = Self.barTopPad + barH + (-(barBottom?.constant ?? 0)) + keyboardOverlap
        // ⚠️ THEIR THRESHOLD IS 1pt, NOT A HAIR. Their toolbar's `bounds` observer reads
        // `abs(old.height - new.height) > 1` before telling anyone, so sub-point noise from a
        // layout pass never starts an animation or moves the reader.
        guard abs(heightC.constant - barH) > 1 || abs(containerC.constant - container) > 1 else { return }
        heightC.constant = barH
        containerC.constant = container
        updateInsets()
        view.layoutIfNeeded()
    }

    /// The composer's PRODUCT rule, and nothing else. The keyboard is not in here any more: the bar's
    /// bottom is constrained to `view.keyboardLayoutGuide.topAnchor`, so where the keys are is Auto Layout's
    /// business and this only decides how the pill sits relative to them:
    ///   · riding the keyboard: 8 above the keys, sides at the system margin;
    ///   · at rest: the pill sinks `composerRestDip` BELOW the safe-area line and the sides match that
    ///     height (owner, 2026-08-24: "use same size as bottom"); a home-button phone has no strip, so
    ///     it keeps the 8 and the margin.
    ///
    /// ⚠️ ONE WRITER, ALL THREE CONSTRAINTS. Writing the sides from ThreadView's pass put the width
    /// change OUTSIDE the keyboard's animation — a snap from 29 to 20 mid-open.
    ///
    /// ⚠️ A POSITIVE CONSTANT SINKS THE BAR BELOW THE GUIDE'S TOP, which is what the rest dip is: the
    /// guide is exactly the home-indicator strip tall when the keys are down, and the pill sits 5pt
    /// into it. Against the keys the constant is negative — 8pt of clearance above them.
    private func positionBottomBar() {
        let safe = restSafeBottom   // never the keyboard-polluted view value — see `restSafeBottom`
        let keyboardUp = keyboardIsUp
        // Resting on a visible tab bar (the right-hand pane only): 8 above the bar, as above the
        // keys, never sunk into it. Off the pane `restsOnTabBar` is false and this is the old line.
        let bottomInset = (keyboardUp || safe <= 0 || restsOnTabBar)
            ? Self.composerKeyboardGap : -Self.composerRestDip
        let side = keyboardUp ? composerMargin : max(composerMargin, safe - Self.composerRestDip)
        // Guarded writes — see `syncBottomBarGeometry`: this runs on layout passes too.
        let bottomTarget = -bottomInset
        if let c = barBottom, abs(c.constant - bottomTarget) > 0.01 {
            c.constant = bottomTarget
        }
        if let c = barLeading, abs(c.constant - side) > 0.01 { c.constant = side }
        if let c = barTrailing, abs(c.constant + side) > 0.01 { c.constant = -side }
        // The same numbers reach the bar itself (it places its overlays against the padded box)
        // and the floating pause button, from here — not from a SwiftUI copy of this arithmetic
        // that arrived a pass later and could disagree with it.
        voiceControlInset = side
        if let bar = composerBar as? ChatComposerView {
            let ins = UIEdgeInsets(top: Self.barTopPad, left: side, bottom: bottomInset, right: side)
            if bar.outerInsets != ins { bar.outerInsets = ins }
        }
    }

    /// The container's height without animating it — used inside a block that is already animating.
    private func syncBottomBarGeometry() {
        // ⛔ NOT WHILE THE COMPOSER IS HIDDEN. `hideComposer` collapses the container by taking the
        // top pin out and setting this constant to 0, and with the pin gone that low-priority
        // constant is the ONLY thing left answering for the container's height. This method rewrites
        // it from the hidden bar's own dimensions, and it used to run on every tracked scroll — so a
        // scroll in selection, search or a blocked chat silently re-inflated a container that is
        // supposed to be gone, and the dock overlays pinned to it jumped
        // by a composer's height.
        guard let bar = composerBar as? ChatComposerView, !bar.isHidden,
              let heightC = barHeightC, let containerC = bottomBarHeight else { return }
        let width = max(1, view.bounds.width - (barLeading?.constant ?? 0) * 2)
        let barH = bar.preferredHeight(forWidth: width)
        let container = Self.barTopPad + barH + (-(barBottom?.constant ?? 0)) + keyboardOverlap
        // Guarded writes: this runs from the safe-area handler on every change, and a
        // constant rewritten to its own value would dirty layout again for nothing.
        if abs(heightC.constant - barH) > 0.01 { heightC.constant = barH }
        if abs(containerC.constant - container) > 0.01 { containerC.constant = container }
    }

    func setVoiceControl(_ kind: Int) {
        positionVoiceControl()
        guard kind != voiceControlKind else { return }
        voiceControlKind = kind
        if kind == 0 {
            guard let b = voiceControlButton else { return }
            UIView.animate(withDuration: 0.2, animations: { b.alpha = 0 },
                           completion: { [weak self] _ in
                if self?.voiceControlKind == 0 { b.isHidden = true }
            })
            return
        }
        let b: UIButton
        if let existing = voiceControlButton {
            b = existing
        } else {
            var cfg = UIButton.Configuration.glass()
            cfg.cornerStyle = .capsule
            cfg.contentInsets = .zero
            b = UIButton(configuration: cfg)
            b.alpha = 0
            b.addAction(UIAction { [weak self] _ in self?.onVoiceControlTap() }, for: .touchUpInside)
            view.addSubview(b)
            voiceControlButton = b
        }
        // PAUSE (16 semibold) while recording; the review's red mic (18) to CONTINUE. RED, not the
        // accent — red is the recording signal everywhere in the bar.
        var cfg = b.configuration ?? .glass()
        cfg.image = UIImage(systemName: kind == 2 ? "mic.fill" : "pause.fill")
        cfg.preferredSymbolConfigurationForImage = kind == 2
            ? UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            : UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        cfg.baseForegroundColor = .systemRed
        b.configuration = cfg
        b.accessibilityLabel = kind == 2 ? "Continue recording" : "Pause and listen back"
        b.isHidden = false
        view.bringSubviewToFront(b)
        positionVoiceControl()
        UIView.animate(withDuration: 0.2) { b.alpha = 1 }
    }

    /// The pause / continue button while recording: the composer's own side column, just above the
    /// bar's top edge.
    ///
    /// ⛔ THE SAME OVERLAP HAS NOW BEEN REPORTED TWICE, WITH TWO DIFFERENT CAUSES. Build 683,
    /// 2026-08-25: the pause and the send button "are overlapping" — that time the arithmetic
    /// forgot that the bar sits ON TOP of the home-indicator band, so measuring only the bar from
    /// the physical bottom put this a whole band too low. It was fixed by adding the band.
    ///
    /// ⛔ PLACED FROM THE BAR'S OWN CONTAINER, NOT FROM A MEASUREMENT THAT NO LONGER HAPPENS.
    /// His report, 2026-08-26: the pause button and the send button overlap while recording.
    ///
    /// This used to be `maxY - keyboardBand - composerBarH - 16 - 40`, where `composerBarH` was the
    /// bar's height as measured by SwiftUI's `GeometryReader`. When the bar moved into this
    /// controller, that reader was left measuring a zero-height spacer, and `setComposerBarHeight`
    /// rejects anything under 30 — so the value froze and the button was placed 56pt above the
    /// screen bottom, which is the bar's own row.
    ///
    /// The container's top edge IS the bar's top less its pad, and it is live: it moves with the
    /// keyboard and grows with the bar. The side inset is the bar's own leading constant, so the
    /// two edges are one number by construction (his 2026-08-24 rule for the floating buttons).
    private func positionVoiceControl() {
        guard let b = voiceControlButton else { return }
        let top = bottomBarContainer.frame.minY
        let side = barLeading?.constant ?? voiceControlInset
        b.frame = CGRect(x: view.bounds.maxX - side - 40,
                         y: top - 12 - 40,
                         width: 40, height: 40)
    }
}

// MARK: - The UIKit rows' taps
//
// The cell hit-tests its own plan and says WHICH part was hit; the controller only forwards. Nothing
// here reads app state, which is why a row's taps behave identically whether it is on screen, being
// recycled, or under a menu.

extension MessageListController: MessageRowCellDelegate {
    func rowCell(_ cell: MessageRowCell, didTapLink url: URL) {
        onTapLink(url, cell.rowId)
    }

    func rowCell(_ cell: MessageRowCell, didTapQuoteJumpTo id: String) {
        onTapQuote(id)
    }

    func rowCell(_ cell: MessageRowCell, didTapStoryQuote id: String) {
        guard let rowId = cell.rowId else { return }
        onTapStoryQuote(rowId, id)
    }

    func rowCellDidTapPill(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapPill(id)
    }

    func rowCellDidTapMedia(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapMedia(id)
    }

    func rowCell(_ cell: MessageRowCell, didTapAlbumTile index: Int) {
        guard let id = cell.rowId else { return }
        onTapAlbumTile(id, index)
    }

    func rowCellDidToggleVoice(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onToggleVoice(id)
    }

    func rowCellDidTapStoryReply(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapStoryReplyCard(id)
    }

    func rowCellDidTapLinkCard(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapLinkCard(id)
    }

    func rowCellDidTapLinkProfile(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapLinkProfile(id)
    }

    /// A call card's Join button or card body: straight to the pre-join lobby, the same door a
    /// tapped call link takes. Debounced, because the cell's single-tap recogniser fires on EACH
    /// tap of a double tap, and two lobby opens in a row would stack.
    func rowCellDidTapCallJoin(_ cell: MessageRowCell) {
        guard let id = cell.rowId,
              case .bubble(let row)? = rowModels[id]?.content, case .text(let t) = row.body,
              case .call(let key)? = t.linkPreview?.shape else { return }
        let now = CACurrentMediaTime()
        guard now - lastCallJoinAt > 1.0 else { return }
        lastCallJoinAt = now
        CallLinkDoor.open(key: key)
    }

    func rowCellDidTapFile(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapFile(id)
    }

    func rowCellDidTapLocation(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapLocation(id)
    }

    func rowCellDidTapPollResults(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapPollResults(id)
    }

    func rowCellDidTapQuotes(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapQuotes(id)
    }

    func rowCellDidTapForwardSource(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapForwardSource(id)
    }

    func rowCellDidTapContactCard(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapContactCard(id)
    }

    /// A channel article's card (2026-12-01): the reader, grown from the card's cover. Everything it
    /// needs is in the row model, so the chat screen is not asked.
    func rowCellDidTapArticle(_ cell: MessageRowCell) {
        // Also an article forwarded, linked or quoted into a chat (2026-12-01, SPEC 11.7): it
        // opens on its own channel's post.
        guard let id = cell.rowId, case .bubble(let row)? = rowModels[id]?.content,
              let a = row.body.shownArticle else { return }
        // A quoted sentence ("Quote in chat") opens the reader at those words (SPEC 11.7).
        // The card's cover goes along so the reader's hero has it on its first frame.
        ArticleEntry.openReader(cid: a.cid, aid: a.aid, card: a.card, from: cell.articleSourceView,
                                quoted: a.quoted, coverRef: a.coverUrl, coverBlurhash: a.coverBlurhash)
    }

    func rowCellDidTapContactMessage(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapContactMessage(id)
    }

    func rowCellDidTapReactions(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        if let e = cell.tappedReaction, onTapReactionPill(id, e) { return }
        onTapReactions(id)
    }

    func rowCellDidTapShare(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapShare(id)
    }

    func rowCellDidTapRetry(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        // ⛔ THE QUESTION POINTS AT THE BADGE YOU TAPPED — owner, 2026-09-27, the "Message not sent"
        // box pointing at the header. It was a SwiftUI confirmationDialog attached to the whole chat,
        // and iOS 26 draws that as a popover anchored to the view it hangs from: the screen's top.
        // Presented here instead, with the red (!) as its source, as the system's own menus anchor.
        guard let a = failedActions(id), let badge = cell.failBadgeRect else { onTapRetry(id); return }
        let sheet = UIAlertController(title: "Message not sent", message: a.message, preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(title: "Resend", style: .default) { _ in a.resend() })
        sheet.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in a.delete() })
        sheet.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        if let pop = sheet.popoverPresentationController {
            pop.sourceView = cell.contentView
            pop.sourceRect = badge
            // No arrow (owner, 2026-10-05: "remove that arrow"). It still opens from the badge.
            pop.permittedArrowDirections = []
        }
        present(sheet, animated: true)
    }

    /// The red (!) badge's own menu (owner, 2026-10-06): the badge is a system menu button, so the
    /// menu grows out of it with iOS 26's motion. Same three outcomes as the old box.
    func rowCellFailMenuItems(_ cell: MessageRowCell) -> [UIMenuElement] {
        guard let id = cell.rowId else { return [] }
        guard let a = failedActions(id) else {
            return [UIAction(title: "Resend", image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in
                self?.onTapRetry(id)
            }]
        }
        let items: [UIMenuElement] = [
            UIAction(title: "Resend", image: UIImage(systemName: "arrow.clockwise")) { _ in a.resend() },
            UIAction(title: "Delete", image: UIImage(systemName: "trash"), attributes: .destructive) { _ in a.delete() }
        ]
        if let why = a.message, !why.isEmpty {
            return [UIMenu(title: why, options: .displayInline, children: items)]
        }
        return items
    }

    /// Audit 2026-11-26 (A9): the VoiceOver Resend / Delete actions, the same outcomes as the
    /// badge's menu. With no actions to hand, Resend falls back to the plain retry as the menu does.
    func rowCellDidChooseFailAction(_ cell: MessageRowCell, resend: Bool) {
        guard let id = cell.rowId else { return }
        guard let a = failedActions(id) else {
            if resend { onTapRetry(id) }
            return
        }
        if resend { a.resend() } else { a.delete() }
    }

    func rowCellDidTapCancelUpload(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onCancelUpload(id)
    }

    func rowCellDidToggleSelection(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onToggleSelect(id)
    }

    func rowCell(_ cell: MessageRowCell, didTapSender uid: String) {
        // A channel quote post's name carries the channel's id; ThreadView opens the channel's page.
        onTapSender(uid)
    }

    func rowCellDidTapCallRow(_ cell: MessageRowCell) {
        guard let id = cell.rowId else { return }
        onTapCallRow(id)
    }

    func rowCellDidTapPinNotice(_ cell: MessageRowCell, jumpTo id: String) {
        onTapPinNotice(id)
    }

    func rowCell(_ cell: MessageRowCell, didTapNoticeAction id: String) {
        // One answer per second, as Join: a double tap must not answer twice.
        let now = CACurrentMediaTime()
        guard let row = cell.rowId, now - lastNoticeActionAt > 1.0 else { return }
        lastNoticeActionAt = now
        onTapNoticeAction(row, id)
    }
}

// Pre-measured layout: cell heights are known before layout (never self-sized), so every frame is
// exact on the first pass. Item 0 is the oldest loaded message at content y = 0; rows stack downward.
// `heightForItem` reads the controller's measured-height cache; prepare() stacks the rows into exact
// frames and an exact content height.
final class MessageLayout: UICollectionViewLayout {

    var heightForItem: ((Int) -> CGFloat)?
    // A render-state id: an O(1) identity check instead of re-stacking frames on every prepare(). The
    // controller bumps this whenever ids/heights change; unchanged generation + width + count â†’ the cached
    // frames are reused untouched (prepare() is called constantly during scrolling).
    var generation = 0

    private var frames: [CGRect] = []
    private var contentHeight: CGFloat = 0
    /// Their `ConversationStyle.contentMarginBottom` on iOS 26.
    static let contentMarginBottom: CGFloat = 8
    private(set) var layoutWidth: CGFloat = 0
    private var builtGeneration = -1
    private var builtCount = -1
    // FROZEN during a reply swipe: a horizontal gesture has no reason to change any frame, so the layout is
    // fully locked and the only thing that moves is the swiped bubble's transform.
    var frozen = false
    /// Room above the oldest row for the history header (see `setHistoryHeader`). Changing it must
    /// come with a `generation` bump.
    var headerHeight: CGFloat = 0

    /// Perf audit 2026-11-11, L5: a height change at row `item` moves only that row and the ones
    /// after it, so the next prepare re-stacks from there instead of from the top. Honoured only
    /// when it is the ONE change since the last build (same width and count, generation exactly one
    /// ahead); anything else, a header change or a second bump, takes the full re-stack.
    private var restack: (item: Int, generation: Int)?
    func markRestack(from item: Int) { restack = (item, generation) }

    override func prepare() {
        super.prepare()
        if frozen { return }   // keep the current frames untouched for the whole swipe
        guard let cv = collectionView else { return }
        // CRASH GUARD (build 283 SIGABRT): before the FIRST snapshot lands, the diffable data source
        // reports ZERO sections â€” asking numberOfItems(inSection: 0) then trips UIKit's internal assertion
        // and aborts. An empty brand-new chat hit exactly this.
        guard cv.numberOfSections > 0 else {
            frames = []; contentHeight = 0; builtCount = -1; builtGeneration = -1
            return
        }
        let count = cv.numberOfItems(inSection: 0)
        if builtGeneration == generation, cv.bounds.width == layoutWidth, count == builtCount { return }
        if let r = restack, r.generation == generation, builtGeneration == generation - 1,
           cv.bounds.width == layoutWidth, count == builtCount, frames.count == count, r.item >= 0, r.item < count {
            restack = nil
            var y = frames[r.item].minY
            for i in r.item..<count {
                let h = heightForItem?(i) ?? 44
                frames[i] = CGRect(x: 0, y: y, width: layoutWidth, height: h)
                y += h
            }
            contentHeight = y + Self.contentMarginBottom
            builtGeneration = generation
            onFramesRebuilt?()
            return
        }
        restack = nil
        layoutWidth = cv.bounds.width
        frames.removeAll(keepingCapacity: true)
        frames.reserveCapacity(count)
        var y: CGFloat = headerHeight
        for i in 0..<count {
            let h = heightForItem?(i) ?? 44
            frames.append(CGRect(x: 0, y: y, width: layoutWidth, height: h))
            y += h
        }
        // Theirs, verbatim: `contentBottom += conversationStyle.contentMarginBottom` — 8pt of
        // content after the last message (24 before iOS 26), so the newest bubble never sits
        // directly on the inset line. The 2026-08-26 audit: ours added nothing here, which with the
        // bar's own pad made the bubble-to-pill gap 6pt against their 16.
        contentHeight = y + Self.contentMarginBottom
        builtGeneration = generation
        builtCount = count
        onFramesRebuilt?()
    }

    /// Called after the frames are re-stacked (rows added, removed or resized). Owner audit
    /// 2026-10-06 chat #26: the jump arrow and `isAtBottom` were only re-read on a scroll, so a
    /// message arriving or being deleted under a still reader left them stale. The controller
    /// arms its debounced scroll work from here; it must only schedule, never lay out.
    var onFramesRebuilt: (() -> Void)?

    override var collectionViewContentSize: CGSize { CGSize(width: layoutWidth, height: contentHeight) }

    // ONE-CONNECTED-SHEET (the the reference app model): keep a full viewport of rows rendered on each side of the
    // visible rect, so every bubble is already fully rendered before it scrolls on screen. Without this,
    // each hosted bubble builds its SwiftUI at the moment it enters the viewport â€” bubbles pop in one at a
    // time behind the moving sheet, which reads as independent elements instead of one surface. Gated
    // until after the first reveal so the carefully-tuned instant open never pays the extra cells.
    var overdrawScreens: CGFloat = 0

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        let overdraw = overdrawScreens * (collectionView?.bounds.height ?? 0)
        let expanded = rect.insetBy(dx: 0, dy: -overdraw)
        let range = Self.verticalRange(frames, in: expanded)
        var result: [UICollectionViewLayoutAttributes] = []
        result.reserveCapacity(range.count)
        for i in range where frames[i].intersects(expanded) {
            result.append(attributes(for: i))
        }
        return result
    }

    // Layout stacks rows monotonically. Search the two edges, including during
    // animated restacks. The final intersection also handles horizontal clipping.
    static func verticalRange(_ frames: [CGRect], in rect: CGRect) -> Range<Int> {
        guard !rect.isNull else { return 0..<0 }
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if frames[mid].maxY < rect.minY { lo = mid + 1 } else { hi = mid }
        }
        let first = lo
        hi = frames.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if frames[mid].minY <= rect.maxY { lo = mid + 1 } else { hi = mid }
        }
        return first..<lo
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> UICollectionViewLayoutAttributes? {
        guard indexPath.item < frames.count else { return nil }
        return attributes(for: indexPath.item)
    }

    /// The first row whose frame reaches into `rect` (the viewport's topmost row), or nil. The same
    /// test `viewportIndexPaths` applies, by binary search: frames are stacked top to bottom with no
    /// gaps, so `maxY` only grows with the index. Chat #66, the per-frame date pill lookup.
    func topItem(in rect: CGRect) -> Int? {
        var lo = 0, hi = frames.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if frames[mid].maxY > rect.minY { hi = mid } else { lo = mid + 1 }
        }
        guard lo < frames.count, frames[lo].minY < rect.maxY else { return nil }
        return lo
    }

    private func attributes(for item: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: item, section: 0))
        a.frame = frames[item]
        return a
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: CGRect) -> Bool {
        if frozen { return false }   // never re-stack during a swipe
        return newBounds.width != layoutWidth
    }

    // AUTHORITATIVE heights: never let a cell self-size and override our pre-measured frames. A
    // UIHostingConfiguration cell reports a preferred size on any re-layout (including the transform
    // applied during a reply swipe) â€” answering false here means those reports can never shift a
    // neighbour. The controller's measured cache remains the only height authority.
    override func shouldInvalidateLayout(forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
                                         withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes) -> Bool {
        false
    }

    // ===== Scroll continuity =====
    // When a load lands, the controller computes the anchor row's frame delta (before vs after the update)
    // and parks it here. UIKit consults targetContentOffset(forProposedContentOffset:) DURING the batch
    // update â€” answering with proposed + delta shifts the offset ATOMICALLY with the layout change, so no
    // frame ever renders at the stale offset.
    //
    // Fed by the controller for any change above the reader: a page of history, a row above them that
    // changed height, a deletion above them. Zero for everything at or below the viewport.
    var pendingContentOffsetAdjustment: CGFloat = 0

    override func targetContentOffset(forProposedContentOffset proposed: CGPoint) -> CGPoint {
        RxTrace.log("targetContentOffset proposed=\(proposed.y) adj=\(pendingContentOffsetAdjustment)")
        guard pendingContentOffsetAdjustment != 0 else { return proposed }
        return CGPoint(x: proposed.x, y: proposed.y + pendingContentOffsetAdjustment)
    }

    override func finalizeCollectionViewUpdates() {
        pendingContentOffsetAdjustment = 0   // one-shot: consumed by the batch update that lands the load
        super.finalizeCollectionViewUpdates()
    }
}


/// TEMPORARY DIAGNOSTIC — 2026-09-27, the reaction "double jump" and the short-chat gap. Owner:
/// "before you fix, get the real bug, no guessing". Every step that can move the list logs its
/// numbers, with milliseconds since the event, for two seconds after a reaction lands or the message
/// menu closes, and is silent the rest of the time. Read in the Appetize preview's log. REMOVE once
/// the cause is proven. Debug builds only (release audit 2026-11-10): a release build never opens
/// the window, so `log` returns at once and builds no line.
enum RxTrace {
    private static var start: Date?
    static func begin(_ what: @autoclosure () -> String) {
        #if DEBUG
        if start == nil || Date().timeIntervalSince(start!) > 2 { start = Date() }
        let line = "BEGIN " + what()
        log(line)
        #endif
    }
    /// `@autoclosure`: `scrollViewDidScroll` calls this on every frame, and the message is only built
    /// inside the two-second trace window, not 120 times a second for nothing (2026-10-03).
    static func log(_ what: @autoclosure () -> String) {
        guard let s = start, Date().timeIntervalSince(s) <= 2 else { return }
        NSLog("[RX] +%4.0fms %@", Date().timeIntervalSince(s) * 1000, what())
    }
}

/// What the failed-send question offers for one message (see `rowCellDidTapRetry`).
struct FailedMessageActions {
    var message: String?
    var resend: () -> Void
    var delete: () -> Void
}

extension CAMediaTimingFunction {
    /// The curve's progress at time `t` (0...1): x(s) = t solved for s by Newton steps with a
    /// bisection fallback, then y(s). For the send glide, which writes the scroll offset itself.
    func value(at t: Double) -> Double {
        guard t > 0 else { return 0 }
        guard t < 1 else { return 1 }
        var c1: [Float] = [0, 0], c2: [Float] = [0, 0]
        getControlPoint(at: 1, values: &c1)
        getControlPoint(at: 2, values: &c2)
        let x1 = Double(c1[0]), y1 = Double(c1[1]), x2 = Double(c2[0]), y2 = Double(c2[1])
        func bez(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * s * a + 3 * u * s * s * b + s * s * s
        }
        func dBez(_ s: Double, _ a: Double, _ b: Double) -> Double {
            let u = 1 - s
            return 3 * u * u * a + 6 * u * s * (b - a) + 3 * s * s * (1 - b)
        }
        var s = t
        for _ in 0..<8 {
            let err = bez(s, x1, x2) - t
            if abs(err) < 1e-6 { return bez(s, y1, y2) }
            let d = dBez(s, x1, x2)
            if abs(d) < 1e-6 { break }
            s -= err / d
        }
        var lo = 0.0, hi = 1.0
        s = t
        for _ in 0..<30 {
            let x = bez(s, x1, x2)
            if abs(x - t) < 1e-6 { break }
            if x < t { lo = s } else { hi = s }
            s = (lo + hi) / 2
        }
        return bez(s, y1, y2)
    }
}
