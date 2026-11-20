//
// The story viewer's own front door — a screen we present, not a sheet we argue with.
//
// WHY THIS EXISTS, and the crash that ordered it. The stories-row viewer used to be a SwiftUI
// `fullScreenCover`, and the custom open/close flew the card by transforming UIPageViewController's
// INTERNAL `_UIQueuingScrollView`. Build 481 died with that class asserting from
// `queuingScrollView:didEndManualScroll:toRevealView:` while UIKit cleaned up a transition we had a
// transform on. The owner's spec (2026-08-07) draws the line the crash proved: the viewer must be a
// screen OUR code owns end to end — our presentation, our gesture, our animation — with no native
// sheet underneath, no private view touched, and no competing dismissal anywhere.
//
// WHAT THIS IS. A `.overFullScreen` presentation with `animated: false` on both ends: UIKit is
// asked to add and remove the screen and NOTHING else — every visible open and close is drawn by
// us, on views we created:
//
//   window ▸ containerVC.view      ← THE WALL: opaque black at rest; the flight's dim writes here,
//            └ flightView          ← the ONE view the flight transforms (StoryCardMorph.flightCard)
//               └ UIHostingController(StoryViewer…)
//
// The flight shrinks `flightView` — the whole presented screen — and masks it down to the story
// card, so the chat list behind shows through exactly as far as the dim allows. Everything inside
// (pager blacks, footers, reply bar) is cropped by the same mask, which is why none of it has to be
// asked to step aside any more, and why the video keeps playing untouched: the AVPlayerLayer rides
// inside the transformed container and is never reparented, snapshotted or restarted.
//
// The drive itself (thresholds, springs, the drag state machine) is unchanged in StoriesViews —
// only its target moved off Apple's view onto ours. See StoryCardMorph.flightCard for that half.
//
// SCOPE (owner's spec §9): the stories-row door ONLY. Chat-ring, archive, profile and reply-quote
// doors keep Apple's zoom until this one is proven on a real phone.
//

import SwiftUI
import UIKit
import StoryUI

@MainActor
enum StoryZoomPresenter {
    private static var container: StoryZoomContainerVC?

    /// One viewer at a time; the row's onOpen guards on this too.
    static var isActive: Bool { container != nil }

    /// The `.storyRow` source key of the person whose picture is on the cover RIGHT NOW, nil while
    /// no viewer is up. Written by `present` and by `retargetCover`, read by the close: the landing
    /// may only wear the cover when the cover is a picture of the very card it is landing on — a
    /// wrong-picture landing is worse than none (see `commitHero`'s note). Before the swipe
    /// retarget existed this was implied by "the cover is the tapped card"; now the cover follows
    /// the swipe, the key has to travel with the picture.
    static var coverSourceKey: String? { container == nil ? nil : coverKey }
    private static var coverKey: String?

    /// THE COVER FOLLOWS THE SWIPE. A page swipe makes a new person the close's landing card, and
    /// the cover photographed at tap time is a picture of somebody else — which forced the close
    /// after a swipe onto a second, fade-style landing he reported as "a different transition".
    /// The door photographs the new card and swaps it in here; the same landing can then wear it.
    static func retargetCover(_ image: UIImage, sourceKey: String) {
        guard let vc = container else { return }
        vc.retargetCover(image)
        coverKey = sourceKey
    }

    /// ⛔ THE COVER IS A PHOTOGRAPH, AND A PHOTOGRAPH GOES STALE — owner, 2026-08-23: delete the
    /// story you are on, land on the one before it, drag down to close, and the DELETED one flashes
    /// on the card as it settles.
    ///
    /// ⚠️ NOTHING ABOUT THE VIEWER IS WRONG IN THAT REPORT, WHICH IS WHY IT LOOKED LIKE A REFRESH
    /// PROBLEM. The story on screen is already the right one; the state is already right. What is
    /// wrong is the picture the CLOSE wears. `present` photographs the row card at tap time, and at
    /// tap time that card was showing the story he has since deleted — the card is a picture of a
    /// bucket's newest item, so deleting that item changes it. The close then does exactly what it
    /// is built to do: it fades the cover in at the row end so the landing is seamless, and the
    /// cover is seamless with a card that no longer exists.
    ///
    /// Forgetting it is the honest repair, and it lands somewhere the code already supports: with no
    /// cover, the flight carries the LIVE viewer all the way home, which is the story he is actually
    /// on. `coverKey` goes too, or the close would still believe it is wearing this person's card.
    ///
    /// ⚠️ NOT A RE-PHOTOGRAPH. The row card is alpha 0 for the whole visit (`MediaSourceVisibility`)
    /// and renders blank from its own layer tree, so a shot taken now would be an empty rectangle —
    /// a worse landing than none, and the exact failure `retarget` refuses to risk.
    static func invalidateCover() {
        guard let vc = container else { return }
        vc.dropCover()
        coverKey = nil
    }

    /// `coverFrom`: the tapped row card's live view. It is photographed HERE, at tap time while it
    /// is definitely on screen, and the snapshot rides the flight as the cover the open wears —
    /// the shared-element look he named from the reference app: the thumbnail itself expands, opaque from
    /// the first pixel, and dissolves into the live story mid-flight. Nil (card scrolled away, or
    /// capture failed) degrades to the open without a cover, which is the pre-cover behaviour.
    /// - Parameter coverRadius: the radius `source` is drawn with. The shot is cut to it, so the
    ///   corners of the crop — which are the chat list, not the card — never ride the flight. See
    ///   `StoryCardShot.crop`, which is where his white corners are actually removed.
    static func present<Content: View>(_ content: Content, coverFrom source: UIView? = nil,
                                       coverRadius: CGFloat = 0, coverKey: String = "") {
        guard container == nil else { return }
        guard let top = topController() else { return }
        Self.coverKey = coverKey.isEmpty ? nil : coverKey
        let vc = StoryZoomContainerVC()
        // ⚠️ THE WINDOW IS PHOTOGRAPHED AND CROPPED, NOT THE REGISTERED VIEW, and the difference is
        // the whole cover. `MediaOpenRects` registers an ANCHOR: a `.background` view whose frame is
        // the card's frame and which draws NOTHING — the SwiftUI card is its sibling, not its
        // subtree. `drawHierarchy` renders the receiver's own hierarchy, so photographing the anchor
        // returned a fully transparent image, and the shared element has been an invisible cover
        // ever since it was written. That is his B-pops-to-A report arriving from the direction
        // nobody looked: the seat and the landing had nothing to wear, so the row card's picture was
        // swapped for the live story in one frame at both ends. Cropping the window at the card's
        // rectangle takes the pixels that are actually on screen — the photo AND the avatar ring
        // drawn over it — which is what the row card is.
        // ONE copy of that crop, in `StoryCardShot` — the row's long-press lift needs exactly the
        // same picture of exactly the same card, and two functions that have to agree pixel for
        // pixel is the mistake this area keeps writing down.
        if let source, let shot = StoryCardShot.crop(source, cornerRadius: coverRadius) {
            vc.setCoverImage(shot)
        }
        vc.setContent(AnyView(content))
        container = vc
        // animated:false is the whole design: the card flying out of the row IS the open animation
        // (`stageHeroOpen`), and a system presentation under it would be a second one nobody asked
        // for — the exact note the cover carried.
        top.present(vc, animated: false)
        // ⛔ A REFUSED PRESENT MUST NOT LEAVE `isActive` TRUE (owner, 2026-10-11: after a repost's
        // credit tap "no matter how many times I tap a Story to open it, nothing happens"). UIKit
        // refuses a present on a screen that is still leaving and says so only in the console. The
        // flag was already raised, the screen never appeared, so no `viewDidDisappear` belt could
        // lower it, and every story door after it returned at its `isActive` guard until relaunch.
        // A successful present links the two controllers at once; no link means it did not happen.
        if vc.presentingViewController == nil {
            container = nil
            Self.coverKey = nil
            MediaSourceVisibility.shared.reveal()
        }
    }

    /// Push a chat over the story on screen (see `StoryZoomContainerVC.showChat`), landing on
    /// `messageId` when given. False when no viewer is up or one chat is already over it.
    /// A "View post" tap is on its way (lookups run before the push). A second tap meanwhile, or
    /// while the chat is up, is swallowed: it used to fall through to close-then-open and push a
    /// second copy of the channel in the main stack.
    static var postOpening = false
    static var chatShowing: Bool { postOpening || (container?.hasChat ?? false) }

    static func pushChat(_ chat: ChatTarget, messageId: String) -> Bool {
        guard let vc = container, vc.isViewLoaded else { return false }
        if vc.hasChat { return true }   // one chat is already over the story: nothing to do
        if !messageId.isEmpty {
            // Spent by the chat's ThreadView as it opens, as a post link's jump is.
            AppRouter.shared.pendingMessageId = messageId
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if AppRouter.shared.pendingMessageId == messageId { AppRouter.shared.pendingMessageId = nil }
            }
        }
        vc.showChat(chat)
        return true
    }

    /// The visitor page of a channel I do not follow, pushed over the story like `pushChat`.
    static func pushPage(_ page: PublicGroupTarget, messageId: String) -> Bool {
        guard let vc = container, vc.isViewLoaded else { return false }
        if vc.hasChat { return true }
        if !messageId.isEmpty {
            AppRouter.shared.pendingMessageId = messageId
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
                if AppRouter.shared.pendingMessageId == messageId { AppRouter.shared.pendingMessageId = nil }
            }
        }
        vc.showStack(StoryChatStack(chat: nil, page: page, onPopped: {}))
        return true
    }

    /// Delete-refeed: swap the viewer for one fed the remaining stories, in place, no re-present.
    /// `.id(UUID())` forces a fresh identity so the new viewer starts with fresh @State instead of
    /// inheriting the deleted story's — the same reason the old cover did its nil→fresh dance.
    static func replaceContent<Content: View>(_ content: Content) {
        container?.setContent(AnyView(content.id(UUID())))
    }

    /// The flight has landed (or the viewer must leave NOW): take the screen away with no animation
    /// of its own. Anything else would play a second close over the one the finger just drew.
    /// - Parameter then: runs once the screen has really left the window. For a door that opens
    ///   another viewer straight after (`StoryDoor.reopen`): on iOS 26 an `animated: false` dismissal
    ///   is still finishing a tick later, and a present made then lands on the leaving screen.
    static func finish(then: (() -> Void)? = nil) {
        let vc = container
        container = nil
        if let vc { vc.tearDown(then: then) } else { then?() }
    }

    /// The close that has nowhere to fly (the row card scrolled away, or geometry never came good):
    /// a short drift down and fade, drawn by us, then the instant removal. Gentler than the old
    /// "instant exit is the honest answer", and still honest — it never pretends to land anywhere.
    static func closeWithDrift() {
        guard let vc = container else { return }
        container = nil
        vc.driftAwayThenTearDown()
    }

    /// BELT, from the container's `viewDidDisappear`: if the screen left the stage by ANY path —
    /// including one we did not drive — the presenter must not go on believing a viewer is up.
    /// `isActive` stuck true would leave every story card dead until relaunch.
    static func noteDismissed(_ vc: StoryZoomContainerVC) {
        if container === vc { container = nil }
        // ⚠️ AND GIVE THE SOURCE BACK. The open HIDES whatever it flew out of, so the row shows a
        // waiting hole while the story is up, and every exit we drive reveals it again through
        // `storyPresenterClosed`. This belt did not: it cleared the flag and left the hole.
        //
        // That was survivable while the only door was the stories row, where a missing card reads as
        // a gap in a strip. It is not survivable now the CHAT LIST's ringed avatars use this: an
        // exit we did not drive would leave a permanent blank circle in the main screen of the app,
        // with no way back short of a relaunch. Idempotent, so calling it on every path is free.
        MediaSourceVisibility.shared.reveal()
        // Same belt for the fold flag, which `tearDown` clears on the driven paths: left raised by
        // an exit we did not drive, it would keep the NEXT story's cube flat for the whole visit.
        StoryCardMorph.heroDismissActive = false
        // And for the flight registration: identity-checked, so a driven exit (already detached)
        // and a successor's live flight are both no-ops. An undriven exit that skipped this would
        // leave `storyFlightMask` raised, and the next viewer's card would render bare-cornered.
        StoryCardMorph.shared.detachFlight(vc.flightView)
        // And for the video: an exit the door never saw would leave a retained item view holding a
        // live player, decoding behind a chat list. Idempotent like everything else here.
        StoryVideoHost.viewerClosed()
    }

    private static func topController() -> UIViewController? {
        var top = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }
}

/// The cover: the row card's photograph, drawn TWICE — and the second copy is what killed the
/// corner bleed.
///
/// The photograph has the card's rounded corners baked into it at the ROW CARD'S size. The flight
/// draws it far larger for most of the journey (the crop rect is in the card's untransformed
/// coordinates), so the baked corner renders at 50-100pt while the flight mask cuts at 24 — and
/// everything between the two curves showed whatever was BEHIND the cover. Once the corner fix let
/// the story fill the mask hole square, that gap was bright story pixels: his 2026-08-08 pair of
/// screenshots, dark green fins under the bottom corners mid-close and a thin green rim around the
/// landed card. (Before that fix the gap showed the dimmed wall, which matched the list behind it —
/// which is why he "saw it small" then and loudly now.)
///
/// His own instruction names the fix: "if you cant remove just Hide put behind image." The backing
/// is the SAME picture, over-zoomed 15%, so its own baked corners are pushed outside the view: any
/// point the front picture's corner cut leaves bare now shows card pixels from the backing instead
/// of the story. The over-zoom is enough because the flight mask trims the view's corner tip — the
/// deepest bare point is the mask's 24pt curve, well inside the zoomed copy at every fraction of
/// the flight. At the landing the front picture fits exactly, so the backing is never seen at all.
///
/// The morph drives this view exactly as it drove the plain UIImageView — alpha, frame, and a
/// layer corner clip (`masksToBounds` is set there) that cuts both copies together.
final class StoryCoverView: UIView {
    private let backing = UIImageView()
    private let front = UIImageView()
    var image: UIImage? {
        didSet { backing.image = image; front.image = image }
    }
    init() {
        super.init(frame: .zero)
        clipsToBounds = true
        for iv in [backing, front] {
            // Aspect-fill, never stretch, same reason as always: the crop opens towards 9:16 while
            // the cover is already dissolving out, and the picture must not deform on the way.
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            addSubview(iv)
        }
        backing.transform = CGAffineTransform(scaleX: 1.15, y: 1.15)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layoutSubviews() {
        super.layoutSubviews()
        front.frame = bounds
        // Centre + bounds rather than frame: the backing carries a transform, and setting `frame`
        // on a transformed view is undefined by contract.
        backing.center = CGPoint(x: bounds.midX, y: bounds.midY)
        backing.bounds = CGRect(origin: .zero, size: bounds.size)
    }
}

/// The presented screen. Deliberately dumb: it owns the wall, the flight container and the hosted
/// SwiftUI content, and nothing about the transition itself — the drive lives with the viewer.
final class StoryZoomContainerVC: UIViewController {
    let flightView = UIView()
    private var hosting: UIHostingController<AnyView>?
    private var pendingRoot: AnyView?
    /// The snapshot of the tapped row card, worn by the open and by the close's landing. Lives
    /// INSIDE flightView (top-most), so it rides the flight's transform and mask for free; framed
    /// to the card strip by `StoryCardMorph.applyCore`; alpha driven only by the flight's ticks.
    /// Born invisible: before the flight has geometry its frame falls back to the whole screen,
    /// and a full-screen cover flash is exactly the kind of frame this system exists to kill.
    /// A `StoryCoverView`, not a bare UIImageView — see its note for the corner bleed it exists
    /// to hide, on the open and the close alike.
    private var coverView: StoryCoverView?

    init() {
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .overFullScreen
        // The story is black; the clock over it must be white whatever theme the app is in.
        modalPresentationCapturesStatusBarAppearance = true
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var preferredStatusBarStyle: UIStatusBarStyle { chatHost == nil ? .lightContent : .default }

    /// A chat pushed OVER the story (Repost to Story's "View post", owner 2026-11-15): a clear
    /// SwiftUI NavigationStack laid over the whole stage whose root is empty, so the chat slides in
    /// from the right with the system push, the edge swipe / Back pops it with the system pop, and
    /// the story shows through the empty root the whole time. Gone once popped.
    private var chatHost: UIHostingController<StoryChatStack>?
    var hasChat: Bool { chatHost != nil }

    func showChat(_ chat: ChatTarget) {
        showStack(StoryChatStack(chat: chat, onPopped: {}))
    }

    /// A chat or a visitor page over the story (`StoryChatStack`); its pop hands the story back.
    func showStack(_ stack: StoryChatStack) {
        guard chatHost == nil, isViewLoaded else { return }
        // The story holds still under the chat; its own reason, so a sheet's resume cannot start it.
        NotificationCenter.default.post(name: .init("pauseStory"), object: "chat")
        var root = stack
        root.onPopped = { [weak self] in self?.hideChat() }
        let hc = UIHostingController(rootView: root)
        hc.view.backgroundColor = .clear
        addChild(hc)
        hc.view.frame = view.bounds
        hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(hc.view)
        hc.didMove(toParent: self)
        chatHost = hc
        setNeedsStatusBarAppearanceUpdate()
    }

    private func hideChat() {
        guard let hc = chatHost else { return }
        chatHost = nil
        hc.willMove(toParent: nil)
        hc.view.removeFromSuperview()
        hc.removeFromParent()
        setNeedsStatusBarAppearanceUpdate()
        NotificationCenter.default.post(name: .init("resumeStory"), object: "chat")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        // THE WALL. Opaque black AT REST — a friend's full-bleed story has no black of its own
        // (that was the cover's `.presentationBackground`), so without it the chat list would show
        // through the letterbox. But BORN TRANSPARENT: the screen goes up with no animation, and an
        // opaque wall on frame one would snap the whole display to black before the flight has even
        // found its geometry — the tap must keep showing the chat list until the card lifts off the
        // row. Who paints it after that: `applyFlight`'s dim writes this alpha every frame of a
        // flight (up to 0.45, judged against the reference app, letting go before the landing), and `resetFlight`
        // makes it opaque at every arrival at rest — the open landing, a cancelled drag springing
        // home, and the no-flight fallback alike.
        view.backgroundColor = UIColor.black.withAlphaComponent(0)
        flightView.backgroundColor = .clear
        flightView.frame = view.bounds
        flightView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(flightView)
        StoryCardMorph.shared.attachFlight(flightView)
        if let root = pendingRoot {
            pendingRoot = nil
            mount(root)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Fully off the presentation stack (not covered by a sheet): tell the presenter, in case
        // this exit was not one of ours. See `StoryZoomPresenter.noteDismissed`.
        if presentingViewController == nil { StoryZoomPresenter.noteDismissed(self) }
    }

    func setContent(_ root: AnyView) {
        if let hosting {
            hosting.rootView = root
        } else if isViewLoaded {
            mount(root)
        } else {
            pendingRoot = root
        }
    }

    func setCoverImage(_ image: UIImage) {
        // Framed by `applyCore` to the flight's CROP, whose aspect is the row card's exactly, so at
        // the row end this fills it with nothing spare. See `StoryCoverView` for why it is two
        // copies of the picture rather than one.
        let v = StoryCoverView()
        v.image = image
        v.alpha = 0
        coverView = v
    }

    /// Swap the cover's picture for the person a swipe has made current. The image view is reused
    /// (its alpha is 0 at rest — flights alone drive it), and if the OPEN had no cover to
    /// photograph, one is created and mounted here: that open flew bare, but this close does not
    /// have to.
    /// Take the cover off the flight and forget it. See `StoryZoomPresenter.invalidateCover`.
    /// `StoryCardMorph.flightCover` is cleared too — it is the handle the close drives the alpha
    /// through, and a view removed from the tree but still pointed at is the shape of bug the
    /// retarget note above already had to be written about once.
    func dropCover() {
        coverView?.removeFromSuperview()
        coverView = nil
        StoryCardMorph.shared.flightCover = nil
    }

    func retargetCover(_ image: UIImage) {
        if let coverView { coverView.image = image; return }
        setCoverImage(image)
        if let coverView, isViewLoaded, hosting != nil {
            flightView.addSubview(coverView)
            StoryCardMorph.shared.flightCover = coverView
        }
    }

    private func mount(_ root: AnyView) {
        let hc = UIHostingController(rootView: root)
        hc.view.backgroundColor = .clear   // the wall behind answers for what shows through
        addChild(hc)
        hc.view.frame = flightView.bounds
        hc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        flightView.addSubview(hc.view)
        hc.didMove(toParent: self)
        hosting = hc
        // The cover sits ABOVE the content, inside the transformed container: it rides the flight's
        // transform and mask untouched, and only its alpha is ever driven.
        if let coverView {
            flightView.addSubview(coverView)
            StoryCardMorph.shared.flightCover = coverView
        }
    }

    func tearDown(then: (() -> Void)? = nil) {
        // ⚠️ BLANK FIRST, DISMISS SECOND — the iOS 26 giant-blink, his 01:12 screenshot. This used
        // to dismiss first and trust `animated: false` to have the screen out of the window before
        // `detachFlight` ran `resetFlight`, which snaps the container back to identity and full
        // screen. iOS 27 honours that trust; iOS 26 keeps the screen up for one more frame — and
        // that frame was the landed story back at FULL SIZE wearing the row-card cover, giant,
        // because the cover reference was also nilled before the detach so the reset could not even
        // zero its alpha. Hiding the view first costs nothing when the removal is synchronous and
        // paints nothing when it is not: the teardown no longer depends on which OS it runs on.
        view.isHidden = true
        // From the PRESENTER, so this screen goes even when something sits on top of it (a profile
        // sheet, the composer). `dismiss` sent to a controller that is presenting another takes only
        // the one above, and left this stage in the window: hidden, so invisible, still taking every
        // touch on the page under it.
        if let presenter = presentingViewController {
            presenter.dismiss(animated: false, completion: then)
        } else {
            then?()
        }
        // THE CUBE STAYS FLAT UNTIL THE SCREEN IS GONE. The landing used to clear this, but the
        // landing is 0.03s before the removal on this door — and an unflagged card that is still
        // parked on the row card computes a large fold angle from its global minX. See the note in
        // `land`, and StoryDetailView's own for what that fold looks like.
        StoryCardMorph.heroDismissActive = false
        // Identity-checked detach, same contract as the pagers': a successor presented before this
        // teardown finishes must not lose its registration. BEFORE the cover reference is dropped,
        // so `resetFlight` can zero the cover's alpha — the other half of the blink above.
        StoryCardMorph.shared.detachFlight(flightView)
        if StoryCardMorph.shared.flightCover === coverView { StoryCardMorph.shared.flightCover = nil }
    }

    func driftAwayThenTearDown() {
        // All ours: one short ease-in drift while the wall lets go, then the instant removal. The
        // numbers are the chat media viewer's no-destination fallback, halved — this path is rare
        // and should feel like a door closing, not an animation performing.
        let animator = UIViewPropertyAnimator(duration: 0.2, curve: .easeIn) { [self] in
            flightView.transform = CGAffineTransform(translationX: 0, y: 90).scaledBy(x: 0.96, y: 0.96)
            flightView.alpha = 0
            view.backgroundColor = UIColor.black.withAlphaComponent(0)
        }
        animator.addCompletion { [weak self] _ in self?.tearDown() }
        animator.startAnimation()
    }
}

// MARK: - The story composer, over the viewer

/// ⛔ THE REPOST COMPOSER IS PRESENTED BY UIKIT, `.overFullScreen`, NOT AS A SWIFTUI FULL-SCREEN
/// COVER — his 2026-09-24 "when I repost a story it is frozen".
///
/// A `.fullScreenCover` is a `.fullScreen` modal, and once that transition lands UIKit TAKES THE
/// PRESENTING SCREEN OUT OF THE WINDOW. The presenting screen here is the story stage above: its
/// hosting controller and every page under it get `viewDidDisappear`, so the viewer's own
/// `.onDisappear` ran its teardown belt (an ungated `resumeStory`, the morph reset, the chrome
/// restore) on a viewer that had not closed, every page's `.onAppear` ran a second time when the
/// composer went, and nothing had paused the story in between — it kept its clock running under the
/// composer, on a stage that was no longer on screen. The post itself always worked; the stage the
/// composer handed back was the wreck.
///
/// `.overFullScreen` leaves the stage in the window: no disappearance, no belt, and the viewer's
/// ordinary sheet pause/resume covers the composer like any other sheet over the story. The composer
/// closes itself through SwiftUI's `dismiss`, which dismisses a modally presented hosting controller
/// like any other presentation; `onDismissed` reports every way out — Post, Discard, the X, or the
/// stage being torn down underneath — so the viewer can put its flag down.
enum StoryComposerPresenter {
    /// `fade`: in and out as a cross-fade instead of the slide, for Edit Story (owner 2026-11-20:
    /// the editor fades in over the paused story, no zoom, and fades out as the story resumes).
    static func present<Content: View>(_ content: Content, fade: Bool = false, onDismissed: @escaping () -> Void) {
        guard let top = topController() else { onDismissed(); return }
        let vc = StoryComposerHostVC(rootView: AnyView(content))
        if fade { vc.modalTransitionStyle = .crossDissolve }
        vc.onDismissed = onDismissed
        top.present(vc, animated: true)
    }

    private static func topController() -> UIViewController? {
        var top = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        return top
    }

    /// Close the topmost thing this presenter put up — a story opened over a story closes itself here.
    static func dismissTop() {
        guard let vc = topController() as? StoryComposerHostVC else { return }
        vc.dismiss(animated: true)
    }
}

final class StoryComposerHostVC: UIHostingController<AnyView> {
    var onDismissed: (() -> Void)?

    override init(rootView: AnyView) {
        super.init(rootView: rootView)
        modalPresentationStyle = .overFullScreen
        // ⛔ NO KEYBOARD REGION (owner 2026-11-05, the emoji-key freeze in the story caption): every
        // layer of the editor already ignores the keyboard and lifts its caption by hand, so the host
        // has nothing to gain from tracking it, and a host that tracks it is laid out inside the
        // keyboard's own pass. The Aa editor bounds itself with UIKit's `keyboardLayoutGuide`.
        safeAreaRegions = .container
        // The composer is black; the clock over it must be white whatever theme the app is in.
        modalPresentationCapturesStatusBarAppearance = true
    }

    @MainActor required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // Off the stack for good — not merely covered by a sheet or picker of its own. The same
        // test `StoryZoomContainerVC` makes for the stage.
        if isBeingDismissed || presentingViewController == nil {
            onDismissed?()
            onDismissed = nil
        }
    }
}

/// The chat pushed over a story (`StoryZoomContainerVC.showChat`). Its root is EMPTY and clear, so
/// the story is what shows under the chat as it slides in and as it is swiped back; the chat is the
/// stack's first page, which gives it the system Back, the edge swipe and every page it pushes
/// itself (member profiles, info), exactly as in the chat list's stack.
struct StoryChatStack: View {
    let chat: ChatTarget?
    /// A channel I do not follow: its visitor page instead of a chat (owner 2026-11-16).
    var page: PublicGroupTarget? = nil
    var onPopped: () -> Void
    @State private var path = NavigationPath()
    @State private var pushed = false

    var body: some View {
        NavigationStack(path: $path) {
            Color.clear
                .toolbar(.hidden, for: .navigationBar)
                .containerBackground(.clear, for: .navigation)
                .navigationDestination(for: ChatTarget.self) { t in
                    if OfficialChannel.isOfficial(t.id) {
                        OfficialChatView().id(t.id)
                    } else {
                        ThreadView(cid: t.id, title: t.name, photoUrl: t.photo)
                            .id(t.id)
                    }
                }
                .navigationDestination(for: PublicGroupTarget.self) { t in
                    PublicGroupSheet(target: t, pushed: true, openInStack: { chat in
                        // Followed from the page: the chat takes its place, Back still the story.
                        var p = NavigationPath(); p.append(chat); path = p
                    }).id(t.id)
                }
        }
        .onAppear {
            guard !pushed else { return }
            pushed = true
            // A turn after the stack is on screen, so this is a real push with its slide.
            DispatchQueue.main.async {
                if let chat { path.append(chat) } else if let page { path.append(page) }
            }
        }
        .onChange(of: path.count) { _, n in
            guard n == 0, pushed else { return }
            // Back to the empty root: once the pop's slide has finished, the layer goes and the
            // story runs again.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { onPopped() }
        }
    }
}
