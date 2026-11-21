import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass   // DirectionalSheetPan sets `state = .failed`

// The story viewers sheet, in UIKit.
//
// WHY IT MOVED. The SwiftUI version worked, but it had to be argued into working: THREE
// `DragGesture`s (the handle, the list, the backdrop) all writing one `progress`, a `SheetDragArbiter`
// class to stop them writing on alternate frames, `scrollDisabled(progress < 1 || dragStart != nil)`
// to keep the list from fighting the sheet, `scrollBounceBehavior(.basedOnSize)` to kill a rubber-band
// that fought the collapse, and a watchdog to un-park a sheet left mid-air by a cancelled drag. Every
// one of those is a patch over the same missing thing: SwiftUI gives no way to say "this pan and that
// scroll view are one interaction".
//
// UIKit does, and it is one method. `gestureRecognizer(_:shouldRecognizeSimultaneouslyWith:)` lets the
// sheet's pan and the table's own pan run together, and the handler decides which of them owns the
// movement on each event by asking one question: is the list at its top and is the finger going down.
//
// TOUCH ROUTING (the 2026-08-05 rebuild — the reference app's model, read from its source):
//
// This view is full-screen, and `hitTest` partitions the screen into exactly three territories so
// every touch has ONE owner:
//   1. THE PANEL — the sheet machinery: its own pan (drag the sheet, hand off to the list), the
//      tabs, the search, the table.
//   2. THE CAROUSEL BAND (a rect the host publishes), only while the sheet is fully open — passed
//      through to SwiftUI, where the carousel's own horizontal drag and card taps live.
//   3. EVERYTHING ELSE ABOVE THE PANEL — ours: a tap collapses the sheet, and a pan on the WINDOW
//      drags the story card + sheet as one connected surface (on the window because the carousel
//      band hit-tests through this view, and a vertical drag on the shrunken card must collapse
//      the sheet exactly like the reference app's; only the band's horizontal drags are refused, so the
//      cover-flow keeps them).
//
// WHY THE WINDOW PANS EXIST AT ALL: Apple's zoom transition installs its own interactive-dismiss pan
// up the presentation chain, and it sees every touch in the cover no matter who hit-tests it. That
// pan tracking a sheet drag is why dragging the sheet down used to close the WHOLE story viewer.
// `require(toFail:)` on it was tried and DID NOT HOLD on the device (build 466) — so while the
// sheet is in a window the foreign pans up the chain are DISABLED outright and restored on unmount:
// see `suspendForeignPans`. The reference app does the same thing by policy: its outer gestures are
// refused entirely while the view list is open (its own interactive-gestures flag going false in
// its list container).
//
// RELEASE: no internal animator any more. Every finger-up reports (progress, where the drag started,
// velocity) to the host, which owns the ONE spring that settles sheet + story morph + carousel on the
// same per-frame value. The old `UIViewPropertyAnimator` settle animated the panel beautifully and
// reported progress ONCE — the story snapped to its end state while the sheet glided, which is
// exactly the disconnection the owner reported.
//
// WHAT IS STILL SWIFTUI, DELIBERATELY: the row's contents, through `UIHostingConfiguration`.
//
// WHAT THIS VIEW IS NOT ANY MORE: the viewers list. Everything a list is made of — the table, the
// search field, the tabs, the filter, the people — moved to `StoryViewersPanelView`, one instance
// per story id, because a sheet that can slide sideways has to be able to hold two of them at once.
// See that file's header for why, and `handlePagePan` below for the geometry that moves them.
final class StoryViewersSheetView: UIView {

    // MARK: Public surface

    /// 0 shut, 1 fully open. The host reads this to drive the live story's morph, so it is the same
    /// number the card is scaled by — the sheet and the story cannot disagree about how far open it is.
    var onProgress: ((CGFloat) -> Void)?
    var onClose: (() -> Void)?
    var onSendMessage: ((StoryViewerInfo) -> Void)?
    /// Tap the row → that person's profile. Blocking is the host's job too: it writes the
    /// conversation and revokes my live stories from them (see `ChatService.setBlocked`), neither of
    /// which belongs to a sheet that only knows how to draw a list.
    var onOpenProfile: ((StoryViewerInfo) -> Void)?
    var onBlock: ((StoryViewerInfo) -> Void)?
    /// Finger lifted: (progress now, progress when the drag began, velocity in progress-units/sec,
    /// + = opening). The host decides open/close (the reference app's thresholds) and runs the one spring.
    var onRelease: ((CGFloat, CGFloat, CGFloat) -> Void)?
    /// A finger owns progress right now (any of our pans is live). The host cancels its spring on
    /// true and holds its parked-sheet watchdog while it is true.
    var onDragActive: ((Bool) -> Void)?
    /// Tap on the dark area above the panel → collapse (NOT dismiss the viewer).
    var onCollapseTap: (() -> Void)?
    /// Swipe the sheet sideways → the NEIGHBOUR story's sheet (+1 next, -1 previous), the reference app's
    /// own page-swipe gesture: its sheet at .half slides horizontally into the next item's own list.
    /// The host switches `sheetStoryId`; everything else (list reload, carousel recentre, the
    /// frozen story jumping underneath) already follows that one value.
    var onPage: ((Int) -> Void)?
    /// LIVE sideways page drag as a FRACTION OF ONE PANEL WIDTH, signed, rubber-banded past the ends.
    /// The host spends it as card units, so one full width of travel is exactly one card.
    ///
    /// ⚠️ THIS HAS BEEN BOTH WAYS IN ONE DAY AND THIS IS THE ONE HE WANTS. It shipped in 470 as raw
    /// POINTS, divided by the row's own points-per-card, because he said the row "is not working
    /// like when I'm using my finger" — and 1:1 points does make the two gestures move the row at
    /// the same rate. But it cannot also keep them in step, because the two gestures have different
    /// journeys: the row brings a card home in `fullDist`, about half a screen, while the panel
    /// needs a whole width. 1:1 points therefore ran the row about two cards for one sheet.
    ///
    /// His newer spec is synchronisation, in his words: "if I swipe 10% in the sheet viewer, the top
    /// image should also move 10%… when the sheet viewer reaches the next image, the corresponding
    /// top image should also be centered". That is proportional, so proportional it is. The cost is
    /// the one he reported this morning — dragging the SHEET moves the row at about half the rate
    /// dragging the ROW does — and it is unavoidable while the two have different lengths to cover.
    var onPageDrag: ((CGFloat) -> Void)?
    /// Whether a neighbour exists on each side — no neighbour means the drag rubber-bands.
    var hasPrev = false
    var hasNext = false
    /// Where the my-stories carousel row sits (screen coords). Touches here pass through to SwiftUI
    /// while the sheet is fully open, so the cover-flow swipe and card taps keep working.
    var carouselBand: CGRect = .zero

    /// Height as a fraction of the screen. Matches `StoryViewersBottomSheet.heightFraction`, which the
    /// carousel still derives its slot from.
    ///
    /// ⚠️ THIS ONE NUMBER IS BOTH HALVES OF HIS 2026-08-09 ASK — "make the sheet slightly taller,
    /// not too tall" AND "make the thumbnail cards slightly smaller to give the sheet space". They
    /// are the same number because `cardSlot` lays the cards out in what is LEFT: its `avail` is
    /// `screen − sheetH − topInset`, so the sheet growing is the cards shrinking, and nothing has
    /// to be kept in step by hand.
    ///
    /// 0.60 → 0.64 (2026-08-09) → 0.58 (2026-08-17) → 0.60 (2026-08-17, his number). Every step is
    /// his call, which is why the trail is written down rather than tuned quietly — 0.58 was tried
    /// for one build and he asked for 0.60 the same day, which lands it back exactly where it began.
    ///
    /// On a 926pt screen 0.60 is ~556pt of sheet against 0.58's 537, so the card block above it gives
    /// back about 19pt and every thumbnail shrinks with it — `cardSlot` lays the cards out in what is
    /// LEFT (`screen − sheetH − topInset`), so the sheet growing IS the cards shrinking and nothing
    /// has to be kept in step by hand. Still the only number to move.
    static let heightFraction: CGFloat = 0.60

    private(set) var progress: CGFloat = 0

    // MARK: The panels

    /// EVERY LIVE PANEL, BY STORY ID — the reference app's `viewLists: [StoryId: ViewList]`.
    ///
    /// Normally three: the story on screen and its two neighbours. A page that is still settling can
    /// leave a fourth behind for the length of the settle (see `pageActive`), which is deliberate —
    /// nothing is torn down while it is moving.
    private var panels: [String: StoryViewersPanelView] = [:]
    private var centerId = ""
    private var prevId = ""
    private var nextId = ""

    /// The panel the sheet's own gestures talk to: the one at slot 0.
    private var centerPanel: StoryViewersPanelView? { panels[centerId] }

    /// Where the story-viewers panels live and what the sheet knows about their order. The host
    /// calls this whenever the story on screen or either neighbour changes; slots are re-asserted
    /// from it, so the host always has the last word about which story is which.
    ///
    /// `slide` is the tap's one-shot direction hint (+1 the tapped card was to the right, -1 to the
    /// left). With it, the change of centre PAGES — the old list slides out and the new one slides
    /// in, the reference app's committed-navigation behaviour. Without it (a scroll of the row, the
    /// sheet opening), the centre swaps in place, which is also the reference app's behaviour for
    /// exactly those cases.
    func setStories(center: String, prev: String, next: String, slide: Int? = nil) {
        guard center != centerId || prev != prevId || next != nextId else { return }
        // A slide needs a real outgoing panel and a real screen to cross; anything short of that
        // falls through to the swap, which is always safe.
        if let dir = slide, dir != 0, center != centerId, !centerId.isEmpty,
           panels[centerId] != nil, bounds.width > 1 {
            slideToNewCenter(center: center, prev: prev, next: next, dir: dir > 0 ? 1 : -1)
            return
        }
        centerId = center
        prevId = prev
        nextId = next
        ensurePanel(center, slot: 0)
        ensurePanel(prev, slot: -1)
        ensurePanel(next, slot: 1)
        // ⚠️ NEVER MID-MOTION. A panel removed while it is sliding is the bug the whole snapshot
        // approach was working around; the reference app has the same fence
        // (`viewListPanState != nil || isCompletingViewListPan` keeps every built list valid).
        if !pageActive { dropStalePanels() }
        setNeedsLayout()
    }

    /// A TAP ON A SIDE THUMBNAIL, ANSWERED THE WAY A COMMITTED PAGE IS — the reference app pages
    /// its viewers list to the tapped story's list on the same 0.3s transition the row springs on;
    /// this is that, built out of the page-commit's own moves so there is one choreography, not two.
    ///
    /// The rebase is `handlePagePan`'s, run from rest: the arriving panel is put one travel out on
    /// the tapped side, every slot shifts by `-dir`, and the strip's displacement takes up the
    /// difference — so no panel moves on screen in this pass — and the settle then carries the
    /// displacement to zero on `StoryRowSettle.commit`, the same clock the row's own spring is on.
    ///
    /// ⚠️ THE FAR-SIDE PANELS JOIN AFTER THE ANIMATION HAS ITS VALUES, deliberately last. By then
    /// `pageOffset`'s model value is already zero, so `ensurePanel`'s join-the-strip line does not
    /// apply and they take their resting seats — offscreen — instead of riding the exit. On a tap
    /// one card over that is a no-op (the new prev IS the old centre, already in place); on a far
    /// tap it is what keeps the fresh side panel from covering the one sliding out: the reference
    /// app clamps its `indexDistance` to ±1 for the same reason, every committed navigation is one
    /// page of travel no matter how far the model jumped.
    private func slideToNewCenter(center: String, prev: String, next: String, dir: Int) {
        // A settle still in flight is landed, not reversed — the page-pan's `.began` rule, for the
        // same reason: the resting layout is the committed one.
        if pageActive {
            for p in panels.values { p.layer.removeAllAnimations() }
        }
        pageCycle &+= 1
        pageActive = true
        pageOffset = 0
        applyPageOffset()
        ensurePanel(center, slot: CGFloat(dir))
        for p in panels.values { p.slot -= CGFloat(dir) }
        pageOffset += CGFloat(dir) * pageTravel
        centerId = center
        prevId = prev
        nextId = next
        setNeedsLayout()
        layoutIfNeeded()               // slots are frames; land them before the spring
        applyPageOffset()              // and hold the picture still across the rebase
        let cycle = pageCycle
        StoryRowSettle.commit.run({
            self.pageOffset = 0
            self.applyPageOffset()
        }, completion: { [weak self] _ in
            self?.endPageCycle(cycle)
        })
        ensurePanel(prev, slot: -1)
        ensurePanel(next, slot: 1)
    }

    func setViewers(_ v: [StoryViewerInfo], for id: String) {
        panels[id]?.loadFailed = false
        panels[id]?.viewers = v
    }
    func setLoading(_ l: Bool, for id: String) { panels[id]?.isLoading = l }
    /// Repeated failed reads: the skeleton goes and the panel says so (see `loadFailed`).
    func setLoadFailed(for id: String) {
        panels[id]?.isLoading = false
        panels[id]?.loadFailed = true
    }
    /// The host's answer for a story's audience, read when a panel is BUILT so its first tab wears
    /// the right name from the first frame instead of a placeholder swapped a pass later.
    var audienceFor: ((String) -> (title: String, bothTabs: Bool))?
    func setAudience(title: String, bothTabs: Bool, for id: String) {
        panels[id]?.audience = (title, bothTabs)
    }
    /// Group story (owner 2026-10-23): its tabs become Views and Replies. See the panel's `groupId`.
    func setGroupId(_ gid: String?, for id: String) {
        guard let p = panels[id], p.groupId != gid else { return }
        p.groupId = gid
    }

    /// Build the panel for a story if it is not up yet, and wire it to the sheet. Empty id = no
    /// neighbour that way, which is not an error and not a panel.
    ///
    /// ⚠️ THE SLOT GOES IN BEFORE THE FIRST LAYOUT, NOT AFTER. Every panel starts at slot 0, so a
    /// neighbour laid out first and slotted second is laid out ON TOP OF THE ONE ON SCREEN for
    /// however long it takes the next layout pass to come round.
    @discardableResult
    private func ensurePanel(_ id: String, slot: CGFloat) -> StoryViewersPanelView? {
        guard !id.isEmpty else { return nil }
        if let existing = panels[id] {
            existing.slot = slot
            return existing
        }
        let p = StoryViewersPanelView(storyId: id)
        p.slot = slot
        if let a = audienceFor?(id) { p.audience = a }
        p.onSendMessage = { [weak self] v in self?.onSendMessage?(v) }
        p.onOpenProfile = { [weak self] v in self?.onOpenProfile?(v) }
        p.onBlock = { [weak self] v in self?.onBlock?(v) }
        p.onSearchActive = { [weak self] on in self?.setSearchExpanded(on) }
        p.shouldPinScroll = { [weak self] in self?.dragOwnsSheet ?? false }
        panels[id] = p
        addSubview(p)
        // Laid out before it is ever seen: a panel built for a neighbour is created off the edge,
        // and a first layout inside an animation block would fly it in from wherever zero is. It
        // also joins the strip where the strip currently is — a panel the host hands us mid-page
        // must not sit one displacement away from its siblings.
        layoutPanel(p)
        if pageOffset != 0 { p.transform = CGAffineTransform(translationX: pageOffset, y: 0) }
        return p
    }

    private func dropStalePanels() {
        for (id, p) in panels where id != centerId && id != prevId && id != nextId {
            p.removeFromSuperview()
            panels.removeValue(forKey: id)
        }
    }

    // MARK: Gestures

    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
    private lazy var tapAbove = UITapGestureRecognizer(target: self, action: #selector(handleTapAbove(_:)))
    /// The drag on the story card / dark area, attached to the WINDOW so it also sees the carousel
    /// band (which hit-tests through to SwiftUI). NOT direction-locked: every drag above the panel
    /// must be OURS (a horizontal one just moves nothing), because any drag we fail is a drag
    /// Apple's interactive dismiss is free to take — the whole-viewer-closes bug through a side
    /// door. The one exception is horizontal drags in the carousel band, refused in shouldBegin so
    /// the cover-flow keeps them (bandGuard blocks the system pans there instead).
    ///
    /// ⚠️ AXIS-LOCKED NOW, AND THAT IS A BUG FIX RATHER THAN A TIDY-UP. It was a plain
    /// `UIPanGestureRecognizer` whose direction was decided in `shouldBegin` from the INSTANTANEOUS
    /// velocity at the ~10pt mark, and it won every tie. A thumb swiping the thumbnails along a
    /// slight arc reported `|vy| >= |vx|` at that one instant, so this took the gesture, cancelled
    /// the row's touches underneath it, and collapsed the sheet instead. It is a
    /// `DirectionalSheetPan` on the vertical axis now, which fails itself after 2pt of dominant
    /// horizontal travel — the reference app's own rule, and far earlier than either could begin.
    private lazy var outsidePan = DirectionalSheetPan(axis: .vertical, target: self, action: #selector(handleOutsidePan(_:)))
    /// Begins on horizontal drags in the carousel band and does NOTHING except exist: the system
    /// dismiss pans are subordinated to it, so a cover-flow swipe can never feed Apple's
    /// interactive dismiss. `cancelsTouchesInView = false` keeps the SwiftUI carousel tracking.
    private lazy var bandGuard = DirectionalSheetPan(axis: .horizontal, target: self, action: #selector(handleBandGuard(_:)))
    private weak var installedWindow: UIWindow?
    /// Foreign pans switched OFF while the sheet exists — see `suspendForeignPans`.
    private var suspendedPans: [UIPanGestureRecognizer] = []

    /// Progress when the current drag began, so the finger maps 1:1 from wherever it grabbed.
    private var dragStart: CGFloat = 0
    /// Translation already accumulated when the pan engaged (the recognizer begins ~10pt in);
    /// subtracted so the first frame moves nothing — the engagement snap the owner once measured.
    private var panBaselineY: CGFloat = 0
    /// The sheet's height in points when the current drag began — their `viewListHeight` at the start
    /// of a pan, and the thing a finger's travel is added to.
    private var dragStartHeight: CGFloat = 0
    /// Whether that drag began above the half stop, so a release that has come back down to exactly
    /// the stop still knows it belongs to the expand rule rather than to the close rule.
    private var dragStartExpand: CGFloat = 0
    private var outsideDragStart: CGFloat = 0
    private var outsideBaselineY: CGFloat = 0
    /// True once a drag has decided the SHEET owns it rather than the list.
    private var dragOwnsSheet = false
    /// TRUE FOR THE REST OF A GESTURE THAT WAS SPENT COLLAPSING THE SEARCH. One touch does one
    /// thing: the drag that steps the sheet back from full to half is finished the moment it has
    /// done that, and cannot go on to take the sheet and dismiss it. See `handlePan`.
    private var dragSpentOnSearch = false

    /// SEARCH GROWS THE SHEET TO (almost) THE WHOLE SCREEN — the reference app's rule, read from its
    /// source on his order (2026-08-09: "there is not enough space when the keyboard appears…
    /// first go read the reference app"). Its viewers panel has two resting states, half and full, and
    /// focusing search jumps it to full = screen height minus 60 on a 0.5s spring; leaving search
    /// steps it back to half. Ours maps their "half" to the resting `heightFraction` sheet and their "full"
    /// to this flag — same layout path, one number changes, so every child lays out through the
    /// code that already positions it.
    /// HOW FAR PAST THE HALF STOP THE SHEET IS: 0 = half, 1 = full screen.
    ///
    /// ⚠️ THE REFERENCE APP HAS THREE RESTING STATES AND WE ONLY EVER HAD TWO. Theirs are hidden,
    /// half and full, and the way to full is to DRAG THE LIST UP — the whole of
    /// `viewListDismissPanGesture`'s upward half exists for it. Ours could only reach full by
    /// focusing the search field, so a long viewers list had no way to be made bigger.
    ///
    /// Theirs is not a third flag either. It is ONE height, clamped between two stops:
    ///
    ///     viewListHeight += -verticalPanState.accumulatedOffset
    ///     viewListHeight = max(minViewListHeight, min(maxViewListHeight, viewListHeight))
    ///     self.targetViewListDisplayStateIsFull = viewListHeight > midViewListHeight
    ///
    /// so the drag past the half stop is continuous and the state is a description of where the
    /// height ended up rather than something the gesture has to decide as it goes. `progress` and
    /// this are the two halves of that one height: `progress` covers hidden → half, this covers
    /// half → full, and `dragHeight` below is the single number the finger actually writes.
    private var expand: CGFloat = 0

    private var halfHeight: CGFloat { bounds.height * Self.heightFraction }
    /// Their `maxViewListHeight = availableSize.height - 60.0`, with our safe-area floor.
    private var fullHeight: CGFloat { bounds.height - max(60, safeAreaInsets.top + 8) }
    private var sheetHeight: CGFloat { halfHeight + (fullHeight - halfHeight) * expand }
    private var panelTop: CGFloat { bounds.height - sheetHeight * progress }

    /// THE ONE NUMBER A VERTICAL DRAG WRITES — their `viewListHeight`. Reading it turns the two
    /// stored fractions back into points; writing it splits the points back into the two, which is
    /// what keeps a single finger travelling smoothly across the half stop instead of stalling at it.
    private var dragHeight: CGFloat {
        get { halfHeight * progress + (fullHeight - halfHeight) * expand }
        set {
            let h = max(0, min(fullHeight, newValue))
            setProgress(min(1, h / max(1, halfHeight)))
            setExpand(max(0, h - halfHeight) / max(1, fullHeight - halfHeight))
        }
    }

    private func setExpand(_ v: CGFloat) {
        let clamped = max(0, min(1, v))
        guard abs(clamped - expand) > 0.0001 else { return }
        expand = clamped
        setNeedsLayout()
        layoutIfNeeded()
    }

    // MARK: Init

    /// The horizontal sheet-to-sheet pan (see `onPage`). On SELF like the vertical pan; the two are
    /// axis-partitioned — the vertical pan's shouldBegin demands |vy| ≥ |vx| and this one is
    /// direction-locked horizontal, so exactly one of them takes any given drag.
    private lazy var pagePan = DirectionalSheetPan(axis: .horizontal, target: self, action: #selector(handlePagePan(_:)))
    private var pageBaselineX: CGFloat = 0
    /// HOW FAR THE WHOLE STRIP OF PANELS IS DISPLACED, IN POINTS. Applied as a translation transform
    /// to every panel, so the strip moves as one and each panel's own resting place (its `slot`)
    /// stays a plain frame the sheet's height animations can keep writing. Zero at rest.
    private var pageOffset: CGFloat = 0
    /// TRUE from the first millimetre of a page drag until its settle has landed. While it is true
    /// no panel is ever removed — see `setStories`.
    private var pageActive = false
    /// Bumped on every `.began`, captured by each settle's completion, so a settle that a new finger
    /// interrupted cannot clear `pageActive` out from under the drag that replaced it.
    private var pageCycle = 0
    /// One panel width plus the gap the reference app leaves between two lists, so a departing
    /// panel's shadow and rounded corners clear the screen edge before the next one arrives.
    private var pageTravel: CGFloat { bounds.width + 20 }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        // ALWAYS DARK (owner 2026-08-05: "search in viewer plz make it dark mode always"). The
        // panel's own colours are hard-coded dark, but the SYSTEM pieces inside it — the search
        // field's text, placeholder, loupe and cursor, the table's scroll indicator — resolve from
        // the interface style, and on a light-mode phone they came out light-on-light. One override
        // here and every system control inside the sheet resolves dark, matching the story area's
        // standing rule.
        overrideUserInterfaceStyle = .dark
        pan.delegate = self
        addGestureRecognizer(pan)
        tapAbove.delegate = self
        addGestureRecognizer(tapAbove)
        pagePan.delegate = self
        addGestureRecognizer(pagePan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Touch routing

    /// The three territories. See the header note.
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard bounds.contains(point) else { return nil }
        if point.y >= panelTop { return super.hitTest(point, with: event) }
        // The carousel is only interactive once the sheet has settled open (it fades in over the
        // last tenth of the pull) — mid-drag its band belongs to us like everything else.
        if progress > 0.95, carouselBand.contains(point) { return nil }
        return self
    }

    /// The window pans install when the sheet enters a window and leave with it. They live on the
    /// window because the carousel band hit-tests through this view: a pan attached HERE would never
    /// see a vertical drag that starts on the shrunken story card, and that drag is the single most
    /// natural collapse gesture there is (it is how the reference app closes theirs).
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if let old = installedWindow, old !== window {
            old.removeGestureRecognizer(outsidePan)
            old.removeGestureRecognizer(bandGuard)
            installedWindow = nil
            restoreForeignPans()
        }
        guard let window else { return }
        if installedWindow !== window {
            outsidePan.delegate = self
            bandGuard.delegate = self
            bandGuard.cancelsTouchesInView = false
            window.addGestureRecognizer(outsidePan)
            window.addGestureRecognizer(bandGuard)
            installedWindow = window
        }
        subordinateSystemPans()
        suspendForeignPans()
    }

    /// THE OWNER'S RULE, VERBATIM: "when sheet is open disable scroll down to close story."
    ///
    /// `require(toFail:)` was tried first and DID NOT HOLD on the device (build 466: dragging the
    /// open sheet rode the whole cover down into Apple's zoom dismissal — his screenshot). Whatever
    /// recognizer drives that dismissal either never matched the "_UI" name test or never honoured
    /// the requirement, and there is no way to know which from here. So no more asking it to wait:
    /// while this sheet is IN A WINDOW, every foreign pan recognizer up the chain is switched OFF
    /// and remembered, and switched back on the moment the sheet leaves.
    ///
    /// Why this is safe where the requirement was not: a pan that is DISABLED when a touch begins
    /// never receives that touch at all, and enabling it later does not deliver the touch
    /// retroactively — so it cannot take over mid-gesture the way a merely-waiting recognizer can
    /// the instant its requirement dies. SwiftUI's own recognizers ("SwiftUI…") are left strictly
    /// alone: the carousel's swipe and every other content gesture multiplex through them.
    ///
    /// Re-run on every drag start as well as on mount, because system recognizers can be created
    /// lazily — a pan that did not exist when the sheet mounted must still be caught.
    private func suspendForeignPans() {
        var node: UIView? = superview
        while let cur = node {
            for g in cur.gestureRecognizers ?? [] {
                guard let p = g as? UIPanGestureRecognizer,
                      p !== pan, p !== outsidePan, p !== bandGuard,
                      !suspendedPans.contains(where: { $0 === p }) else { continue }
                guard !NSStringFromClass(type(of: p)).hasPrefix("SwiftUI") else { continue }
                if p.isEnabled {
                    p.isEnabled = false
                    suspendedPans.append(p)
                }
            }
            node = cur.superview
        }
    }

    private func restoreForeignPans() {
        for p in suspendedPans { p.isEnabled = true }
        suspendedPans.removeAll()
    }

    /// Every system "_UI…" pan up the chain (Apple's zoom-transition interactive dismiss lives
    /// there) must wait for OUR pans to fail while the sheet exists. Ours begin on every vertical
    /// drag anywhere and on horizontal drags in the carousel band, so the system dismiss never
    /// engages under the sheet — dragging the sheet down can no longer close the whole viewer.
    /// Name is READ only, no private API is called; if iOS renames them this degrades to the old
    /// behaviour rather than breaking. Requirements on recognizers that are later removed from the
    /// window are inert (a detached recognizer is not analyzing any touch), so Apple's dismiss is
    /// back to normal the moment the sheet unmounts.
    private func subordinateSystemPans() {
        var node: UIView? = superview
        while let cur = node {
            for g in cur.gestureRecognizers ?? [] {
                guard g is UIPanGestureRecognizer, g !== outsidePan, g !== bandGuard else { continue }
                if NSStringFromClass(type(of: g)).hasPrefix("_UI") {
                    g.require(toFail: pan)
                    g.require(toFail: outsidePan)
                    g.require(toFail: bandGuard)
                }
            }
            node = cur.superview   // ends at (and includes) the UIWindow
        }
    }

    // MARK: Layout

    /// EVERY PANEL, PLACED BY ONE FORMULA — the reference app's, line for line:
    ///
    ///     var viewListFrame = CGRect(origin: CGPoint(x: viewListBaseOffsetX, ...
    ///     let indexDistance = CGFloat(max(-1, min(1, itemIndex - currentIndex)))
    ///     viewListFrame.origin.x += indexDistance * (availableSize.width + 20.0)
    ///
    /// `slot` is their `indexDistance` and `pageOffset` is their `viewListBaseOffsetX`. One number
    /// for the strip, one number per panel, and the neighbour is placed by the same arithmetic as
    /// the one on screen rather than by a second code path.
    ///
    /// ⚠️ CENTRE AND BOUNDS, NOT `frame`. Every panel carries the strip's translation as a transform
    /// (see `handlePagePan`), and setting `frame` on a transformed view is undefined. Their
    /// `setPosition`/`setBounds` pair is the same choice for the same reason. It is also what keeps
    /// the sheet's HEIGHT animations (`animateExpand`, the host's settle) independent of the
    /// sideways motion: one writes bounds and centre, the other writes the transform, and neither
    /// can cancel the other's animation.
    override func layoutSubviews() {
        super.layoutSubviews()
        for p in panels.values { layoutPanel(p) }
    }

    private func layoutPanel(_ p: StoryViewersPanelView) {
        let h = sheetHeight
        let size = CGSize(width: bounds.width, height: h)
        if p.bounds.size != size { p.bounds = CGRect(origin: .zero, size: size) }
        p.center = CGPoint(x: p.slot * pageTravel + bounds.width / 2,
                           y: bounds.height - h * progress + h / 2)
    }

    // MARK: Progress

    /// Move the sheet, without animation. The host's spring drives this frame by frame during a
    /// release, exactly as the finger does during a drag, so there is one path and one feel.
    func setProgress(_ p: CGFloat) {
        let clamped = max(0, min(1, p))
        guard abs(clamped - progress) > 0.0001 else { return }
        progress = clamped
        // A SHEET ON ITS WAY DOWN IS NOT AN EXPANDED SHEET.
        //
        // The host's release spring writes this directly, frame by frame, and knows nothing about the
        // half → full stop. Left standing, `expand` would keep `sheetHeight` at the FULL height for
        // the whole of a close, so the panel would slide out at full height and the story behind it
        // would be measured against a sheet that is no longer there. Zeroed without animation on
        // purpose: the sheet is already moving, and a spring on top of a spring is two curves.
        if clamped < 0.999, expand > 0 { expand = 0 }
        setNeedsLayout()
        layoutIfNeeded()
        onProgress?(clamped)
    }

    // MARK: Gesture handlers

    @objc private func handlePan(_ g: UIPanGestureRecognizer) {
        let translation = g.translation(in: self).y
        let velocity = g.velocity(in: self).y

        switch g.state {
        case .began:
            dragSpentOnSearch = false
            // A DRAG WHILE THE KEYBOARD IS UP STEPS BACK ONE LEVEL, the reference app's rule: search →
            // half, and only the NEXT drag can dismiss.
            //
            // ⚠️ IT ASKS THE SEARCH FIELD NOW, NOT THE HEIGHT. The test used to be `searchExpanded`,
            // which was the same thing while search was the only way to reach the full stop. A drag
            // can reach it now, and a sheet a finger opened must be closable by that finger's next
            // drag rather than spending a whole gesture doing nothing.
            if let c = centerPanel, c.isSearchFocused {
                c.endSearchEditing()
                setSearchExpanded(false)
                g.setTranslation(.zero, in: self)
                dragOwnsSheet = false
                // AND NOW SOMETHING ENFORCES THAT CLAIM. Returning here used to leave the same touch
                // live: the very next `.changed` asked `shouldSheetTakeDrag` again, got a yes (the
                // list is at its top and the finger is still coming down), took the sheet, and the
                // release dismissed it. So one flick collapsed the search AND closed the sheet, when
                // the rule above says the close belongs to a second, separate drag. The flag spends
                // this gesture on the collapse and on nothing else.
                dragSpentOnSearch = true
                return
            }
            onDragActive?(true)   // finger beats spring: the host cancels any in-flight settle
            suspendForeignPans()  // catch any lazily-created system pan before it can ride along
            dragStart = progress
            dragStartHeight = dragHeight
            dragStartExpand = expand
            panBaselineY = translation
            dragOwnsSheet = shouldSheetTakeDrag(velocity: velocity)
            holdListIfScrolled()
        case .changed:
            if dragSpentOnSearch { return }
            if !dragOwnsSheet {
                // The list is scrolling. Re-check on every event, because the moment it reaches its
                // top and the finger is still coming down, the sheet takes over mid-gesture — that
                // hand-off is the thing the SwiftUI version could not express.
                if shouldSheetTakeDrag(velocity: velocity) {
                    dragOwnsSheet = true
                    dragStart = progress
                    dragStartHeight = dragHeight
                    dragStartExpand = expand
                    g.setTranslation(.zero, in: self)
                    panBaselineY = 0
                    holdListIfScrolled()
                }
                return
            }
            centerPanel?.pinScrollToTop()      // pin it while the sheet owns the movement
            // ⚠️ ONE HEIGHT, IN POINTS, ACROSS BOTH STOPS. This was `setProgress(dragStart - travel /
            // sheetHeight)`, which is only the hidden → half half of the journey and stalls dead at
            // the half stop. Writing the height instead lets one finger carry the sheet from closed,
            // through half, up to full without the gesture noticing there is a stop in the middle —
            // which is what theirs does with `viewListHeight`.
            dragHeight = dragStartHeight - (translation - panBaselineY)
        case .ended, .cancelled:
            // Balanced with `.began`. A gesture spent on the collapse never said a finger owns
            // progress, so it must not say one has let go either: it moved no sheet, there is no
            // settle for the host to cancel and nothing for its parked-sheet watchdog to hold.
            if dragSpentOnSearch {
                dragSpentOnSearch = false
                return
            }
            onDragActive?(false)
            heldPanel?.freezeScroll(false)
            heldPanel = nil
            guard dragOwnsSheet else { return }
            dragOwnsSheet = false
            // ⚠️ THE EXPAND ZONE HAS ITS OWN RELEASE RULE, AND IT IS NOT THE HOST'S.
            //
            // Theirs, for a release that happened above the half stop (`accumulatedOffset < 0`):
            //
            //     if verticalPanState.fraction <= -0.05 || velocity.y <= -80.0 {
            //         self.viewListDisplayState = .full
            //     } else {
            //         self.viewListDisplayState = .half
            //     }
            //
            // on a 0.4s spring. `fraction` is the drag as a share of the SCREEN height and negative is
            // upward, so it commits to full on a twentieth of the screen where the close asks for
            // three tenths. An expand is meant to be easy; a dismiss is not.
            if progress > 0.999, expand > 0.0001 || dragStartExpand > 0.0001 {
                let fraction = (translation - panBaselineY) / max(1, bounds.height)
                animateExpand(to: (fraction <= -0.05 || velocity <= -80) ? 1 : 0)
                return
            }
            // Dropped back below the half stop: the gesture is a collapse and the host owns that
            // decision, exactly as before. Anything left of the expansion goes home with it.
            if expand > 0.0001 { animateExpand(to: 0) }
            // ⚠️ `halfHeight`, NOT `sheetHeight`. The host's settle maths is written against the half
            // height (`StoryViewersSheetView.heightFraction`), so the velocity handed to it has to be
            // in those units. `sheetHeight` is bigger than that whenever the sheet is expanded, and
            // dividing by it would under-report the speed of exactly the drags that come down from
            // full — the ones most likely to be a deliberate close.
            onRelease?(progress, dragStart, -velocity / max(1, halfHeight))
        default:
            break
        }
    }

    /// The story-card / dark-area drag: the card and the sheet move as one connected surface, both
    /// directions, exactly as if the finger were on the panel.
    @objc private func handleOutsidePan(_ g: UIPanGestureRecognizer) {
        let ty = g.translation(in: self).y
        switch g.state {
        case .began:
            onDragActive?(true)
            suspendForeignPans()  // same lazily-created-pan guard as the sheet pan's
            outsideDragStart = progress
            outsideBaselineY = ty
        case .changed:
            setProgress(outsideDragStart - (ty - outsideBaselineY) / sheetHeight)
        case .ended, .cancelled:
            onDragActive?(false)
            onRelease?(progress, outsideDragStart, -g.velocity(in: self).y / sheetHeight)
        default: break
        }
    }

    /// Exists so the system dismiss pans have something to wait for over the carousel band. The
    /// SwiftUI carousel keeps the touches (`cancelsTouchesInView = false`).
    @objc private func handleBandGuard(_ g: UIPanGestureRecognizer) {}

    @objc private func handleTapAbove(_ g: UITapGestureRecognizer) {
        guard g.location(in: self).y < panelTop else { return }
        onCollapseTap?()
    }

    /// THE SIDEWAYS PAGE: TWO REAL PANELS, ONE NUMBER, NO PHOTOGRAPH.
    ///
    /// WHAT THIS USED TO DO AND WHY IT WAS WRONG. There was one panel, so showing two sheets at once
    /// meant `snapshotView`-ing the one being left behind and re-pointing the real panel at the
    /// neighbour's list mid-drag. Everything about that was a consequence of the panel not being a
    /// view you could have two of: the departing sheet was a picture (it could not scroll, could not
    /// answer a touch, and a fetch landing during the drag drew into the sheet under the finger
    /// rather than into the one it belonged to), and the arriving sheet was the same table being
    /// rewritten under the gesture. A cancelled drag then had to put the old story's list BACK into
    /// that one panel, which is why the teardown had two modes and why an interrupted settle could
    /// leave the wrong list on screen.
    ///
    /// WHAT IT DOES NOW, which is the reference app's `viewListPanGesture` and its layout pass:
    ///   · every story keeps its own real panel (`panels`, their `viewLists` keyed by story id);
    ///   · the drag writes ONE displacement in points, carried by every panel as a transform, so the
    ///     strip moves together and the neighbour follows the finger from the first millimetre;
    ///   · the release commits on their thresholds and REBASES — the arriving panel becomes slot 0
    ///     and the displacement is shifted by exactly one travel, so the picture does not move at
    ///     the instant the story id changes — then the strip springs home from wherever it is;
    ///   · nothing is created, destroyed or re-pointed during the gesture.
    ///
    /// Their commit is `fraction <= -0.3` / `>= 0.3`, or `0.05` with 200pt/s behind it, and ours are
    /// the same numbers on the same fraction. No neighbour that way → a quarter-strength rubber-band
    /// and a spring home, as before.
    @objc private func handlePagePan(_ g: UIPanGestureRecognizer) {
        let rawX = g.translation(in: self).x
        let w = max(bounds.width, 1)
        switch g.state {
        case .began:
            onDragActive?(true)
            suspendForeignPans()
            // ⚠️ THE LISTS STOP MOVING VERTICALLY FOR THE WHOLE SIDEWAYS DRAG (owner 2026-08-22:
            // "when I swipe left or right the viewers should stay completely fixed in place and must
            // never move vertically"). Two things moved them and this holds both still:
            //
            //  · the finger. A sideways swipe is never perfectly level, and the table's own pan is a
            //    separate recogniser that keeps its touches — with `alwaysBounceVertical` on, the
            //    across-axis wobble rubber-banded the rows even when this recogniser had already
            //    direction-locked to horizontal.
            //  · the data. Viewers for the arriving story land mid-swipe, and a `reloadData` under
            //    `automaticDimension` re-estimates every row it has not measured, which moves the
            //    content under a scrolled list.
            //
            // ⛔ IT HOLDS THE CURRENT OFFSET, IT DOES NOT ZERO IT. `shouldPinScroll` zeroes, and that
            // is right for the sheet's own vertical drag because the sheet only takes that drag when
            // the list is already at its top. Here the list can be anywhere, and zeroing would BE
            // the jump this is meant to prevent.
            for p in panels.values { p.freezeScroll(true) }
            // A SETTLE STILL IN FLIGHT IS LANDED, NOT REVERSED. Theirs does exactly this — the
            // `.began` clears `isCompletingViewListPan` and starts from the current translation, so
            // the strip snaps to its resting layout and follows the new finger from there. It is
            // coherent because the id already changed at the previous release: the resting layout IS
            // the committed one. This is what the old `pageCommitted` flag was hand-rolling around
            // the snapshot, and it is why "fast fast" swiping used to land the wrong list.
            //
            // ⚠️ ONLY WHEN A PAGE IS ACTUALLY IN FLIGHT. Clearing the panels' animations
            // unconditionally would also kill an `animateExpand` in progress and snap the sheet's
            // height — the two motions are deliberately on different properties (transform vs
            // bounds/centre) so that neither has to cancel the other.
            if pageActive {
                for p in panels.values { p.layer.removeAllAnimations() }
            }
            pageCycle &+= 1
            pageActive = true
            pageOffset = 0
            applyPageOffset()
            // ⚠️ AND THE ROW IS TOLD, WHICH IT WAS NOT. Zeroing `pageOffset` here moves OUR panels
            // back to their slots but said nothing to the row, and the row subtracts this number
            // from its own position (`rowPosition`: `scroll·f + centralIndex·(1-f) - pageDrag`).
            //
            // So a page pan that begins and never reaches `.ended` or `.cancelled` — a gesture the
            // system takes over, a drag that turns into a scroll — left the LAST fraction standing
            // in the row for the rest of the sitting, with our own panels already back at zero. The
            // row is then permanently off by whatever the abandoned drag had reached, and because
            // nothing else writes it, it survives into the next tap and biases that too. That is
            // the owner's "when I swipe the sheet sideways the row misbehaves", and it is why it
            // then misbehaves on a tap he makes afterwards.
            //
            // Both numbers describe one thing, so they are written in one place.
            onPageDrag?(0)
            pageBaselineX = rawX
        case .changed:
            let tx = rawX - pageBaselineX
            // Under half a point is not a direction. Without this the first frame (which is ~0 by
            // construction, see pageBaselineX) would pick whichever side the sign of zero named.
            guard abs(tx) >= 0.5 else {
                pageOffset = 0
                applyPageOffset()
                onPageDrag?(0)
                return
            }
            let dir = tx < 0 ? 1 : -1          // finger left → the NEXT story arrives
            // The FLAG AND THE ID BOTH. The flag is the host's answer and the id is what a panel can
            // actually be built from; a side with no id has nothing real to slide in and must
            // rubber-band even if the flag says otherwise.
            let allowed = dir == 1 ? (hasNext && !nextId.isEmpty) : (hasPrev && !prevId.isEmpty)
            guard allowed else {
                pageOffset = tx * 0.25
                applyPageOffset()
                onPageDrag?(pageOffset / pageTravel)   // the rubber-band, same units as below
                return
            }
            // Clamped at one panel width, theirs: `fraction = max(-1, min(1, translation.x / width))`.
            // Clamped to the panel's own travel, which is what the fraction below is measured
            // against — clamping to `w` capped the row a hair short of a whole card.
            pageOffset = max(-pageTravel, min(pageTravel, tx))
            applyPageOffset()
            // ⚠️ A FRACTION OF THE PANEL'S OWN JOURNEY, AND IT MUST STAY ONE. Twice now I have
            // "corrected" this into a distance and both times it was wrong, so the reasoning is
            // written down here rather than in a commit nobody re-reads.
            //
            // The sheet commits exactly ONE story per full panel travel, and at that commit the row
            // snaps to exactly one card. So the row has to cross exactly one card over that same
            // full travel, or the snap is a jump. A fraction spent as card units does that by
            // construction: 1 screen of panel = 1.0 card.
            //
            // Measured on a 14 Pro, where fullDist is about 90pt: dividing this by fullDist (build
            // 493, mine) moves the row 0.01 of a card and it looks frozen; sending raw points and
            // dividing (my next attempt) moves it 4.4 cards and it overshoots by four to one. Only
            // the fraction lands where the commit lands.
            //
            // It does mean the row travels slower than a finger ON the row, where one card is 90pt.
            // That is not a bug: these two gestures are pacing different things. The row's own pan
            // paces CARDS; this one paces PANELS, and the row is following the panel.
            //
            // ⚠️ AND THE DIVISOR IS `pageTravel`, NOT `w`. The note above says it in as many words —
            // "the row has to cross exactly one card over that same full travel" — and the travel is
            // `bounds.width + 20`, because of the gap left between two lists. Divided by `w` the row
            // reached a whole card while the panel still had 20pt to go, so through every drag the
            // two were about 4.7% out of step and only agreed at the ends. One number, both readers.
            onPageDrag?(pageOffset / pageTravel)
        case .ended, .cancelled:
            onDragActive?(false)
            // Released here rather than after the settle: the panels are already where they belong
            // by the time the spring runs, and holding the lists through the animation would swallow
            // the first flick of a list somebody starts scrolling straight afterwards.
            for p in panels.values { p.freezeScroll(false) }
            let tx = rawX - pageBaselineX
            let vx = g.velocity(in: self).x
            let dir = tx < 0 ? 1 : -1
            let allowed = dir == 1 ? (hasNext && !nextId.isEmpty) : (hasPrev && !prevId.isEmpty)
            let commit = g.state == .ended && allowed && abs(tx) >= 0.5
                && (abs(tx) > w * 0.30 || (abs(tx) > w * 0.05 && abs(vx) > 200))
            let cycle = pageCycle
            if commit {
                // THE REBASE, WHICH IS THE WHOLE OF THE COMMIT. The arriving panel is at
                // `slot * travel + pageOffset`; shifting every slot by -dir and the displacement by
                // +dir * travel leaves every panel exactly where it already is on screen while
                // making the arriving one slot 0. Theirs is the same move on fractions:
                //
                //     if case .previous = direction { fraction = 1.0 + fraction }
                //     else { fraction = fraction - 1.0 }
                //
                // In points rather than fractions because our panels are one travel apart (a width
                // PLUS the 20pt gap), and rebasing by a bare width would leave a 20pt jump.
                for p in panels.values { p.slot -= CGFloat(dir) }
                pageOffset += CGFloat(dir) * pageTravel
                // What the sheet knows about the new order until the host confirms it: the story we
                // came from is now the neighbour behind us, and the far side is unknown until the
                // host's next pass (which arrives on the same runloop turn — `onPage` writes the
                // host's state directly).
                let arriving = dir == 1 ? nextId : prevId
                if dir == 1 { prevId = centerId; nextId = "" } else { nextId = centerId; prevId = "" }
                centerId = arriving
                setNeedsLayout()
                layoutIfNeeded()               // slots are frames; land them before the spring
                applyPageOffset()              // and hold the picture still across the rebase
                // THE ID FLIPS NOW, not when the animation lands. The host zeroes the row's drag in
                // the same transaction, so the carousel glides its remaining distance while these
                // panels finish theirs — one motion. Nothing reloads: the arriving panel has had
                // this story's viewers in it since the sheet learned it was a neighbour.
                onPage?(dir)
                // THE INTERRUPTION PATH ABOVE MUST STAY REACHABLE. `UIView.animate` needed
                // `.allowUserInteraction` for that (his 2026-08-09 "swipe back does not work until
                // the first swipe completes"); `StoryRowSettle.run`'s property animator never turns
                // touch delivery off, so the same guarantee holds without the flag.
                //
                // ⚠️ AND THE CURVE IS THE ROW'S OWN, NOT A FOURTH ONE. This was 0.28 ease-out while
                // the cards it belongs to settled over a 0.3s spring, and the abandon below was a
                // third number again — so the viewers list and the row arrived at different times on
                // different curves for one gesture. Theirs runs both off ONE transition; both read
                // `StoryRowSettle` now, which is where their 0.3 and 0.4 live — and `run` is the one
                // statement of the curve as well as the length. See the note on `timing`.
                StoryRowSettle.commit.run({
                    self.pageOffset = 0
                    self.applyPageOffset()
                }, completion: { [weak self] _ in
                    self?.endPageCycle(cycle)
                })
            } else {
                onPageDrag?(0)
                // Their abandon is deliberately SLOWER than their commit — 0.4s against 0.3s — so a
                // drag that undoes itself does not read as decisive as one that meant something.
                // Ours was 0.3 at a different damping, i.e. neither their number nor our own commit's.
                // Same rule as the commit settle: `run` states the curve once, touches stay heard.
                StoryRowSettle.abandon.run({
                    self.pageOffset = 0
                    self.applyPageOffset()
                }, completion: { [weak self] _ in
                    self?.endPageCycle(cycle)
                })
            }
        default: break
        }
    }

    /// The strip's displacement, on every panel. A transform rather than a frame so it composes with
    /// the sheet's height rather than fighting it — see `layoutPanel`.
    private func applyPageOffset() {
        let t: CGAffineTransform = pageOffset == 0
            ? .identity
            : CGAffineTransform(translationX: pageOffset, y: 0)
        for p in panels.values where p.transform != t { p.transform = t }
    }

    /// The settle landed (or was abandoned by a finger that started a new one). Only the cycle that
    /// is still current may release the fence and clear away the panels the page left behind.
    private func endPageCycle(_ cycle: Int) {
        guard cycle == pageCycle else { return }
        pageActive = false
        dropStalePanels()
    }

    /// Gates for all four recognizers. IN THE CLASS BODY WITH `override`, not in the delegate
    /// extension: `UIView` already declares `gestureRecognizerShouldBegin(_:)` itself, so putting it
    /// in an extension is an override — and Swift does not allow overriding in an extension. The
    /// same method also serves as the DELEGATE gate for the two window pans (same selector).
    /// ⛔ ANOTHER SCREEN IS UP OVER THE STORY (owner 2026-11-02): a viewer's profile, opened from
    /// this sheet, is presented over the story in the same window, so the two WINDOW pans saw the
    /// drag that closes that profile and took the sheet down with it. While anything is presented
    /// above the controller this sheet lives in, the window pans are not ours to start.
    private var screenAboveMe: Bool {
        guard let root = window?.rootViewController else { return false }
        var top = root
        while let next = top.presentedViewController { top = next }   // a closing profile still counts
        return !isDescendant(of: top.view)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === pan {
            // The sheet's own pan starts only in the panel; vertical drags only.
            guard pan.location(in: self).y >= panelTop else { return false }
            let v = pan.velocity(in: self)
            return abs(v.y) >= abs(v.x)
        }
        if gestureRecognizer === outsidePan {
            // Only while mounted with the sheet actually up, and only above the panel — the panel
            // belongs to `pan`.
            guard window != nil, progress > 0.02, !screenAboveMe else { return false }
            // ⚠️ NO DIRECTION TEST HERE ANY MORE, AND ITS ABSENCE IS THE POINT. This used to compare
            // `|vy|` against `|vx|` inside the carousel band, which is an arbitration made from one
            // velocity sample at the moment UIKit happened to ask. The recogniser itself decides now,
            // from accumulated translation, and it has already failed on 2pt of dominant horizontal
            // travel by the time this is called — so a row swipe can no longer reach here at all,
            // anywhere on the screen, rather than only inside a rectangle we had to keep in step.
            return outsidePan.location(in: self).y < panelTop
        }
        if gestureRecognizer === bandGuard {
            guard window != nil, progress > 0.95, !screenAboveMe else { return false }
            return carouselBand.contains(bandGuard.location(in: self))
        }
        if gestureRecognizer === tapAbove {
            return tapAbove.location(in: self).y < panelTop
        }
        if gestureRecognizer === pagePan {
            // ⚠️ THE .half STATE AND NOTHING ELSE, WHICH IS THEIR RULE AND NOT AN APPROXIMATION OF IT.
            // Their allowed-directions closure opens with exactly this and returns nothing at all
            // otherwise:
            //
            //     if self.viewListDisplayState != .half { return [] }
            //
            // Their three states are hidden, half and full. `progress > 0.95` is "not hidden"; the
            // line below is "not full", and it was missing — so a sheet dragged up to full, or grown
            // by focusing search, still paged sideways. Theirs cannot: a tall list is a list you are
            // reading, and a horizontal drag inside it belongs to nothing.
            guard progress > 0.95, expand <= 0.0001 else { return false }
            // ⚠️ EVERYWHERE EXCEPT THE THUMBNAIL ROW, WHICH IS THEIR RULE VERBATIM. Theirs allows
            // left/right when the point is inside the screen and NOT inside the items container:
            //
            //     if self.bounds.contains(point), !self.itemsContainerView.frame.contains(point) {
            //         return [.left, .right]
            //     }
            //
            // Ours was gated to the panel alone, so a sideways swipe on the dark area beside the
            // shrunken story did nothing at all — and worse, it was a horizontal drag that none of
            // our recognisers claimed, which is precisely the kind of drag Apple's interactive
            // dismiss is free to pick up. The row keeps its own band because the row's scroller is
            // the thing that owns it, exactly as their items container owns theirs.
            return !carouselBand.contains(pagePan.location(in: self))
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    /// A sheet drag that took over from a list scrolled away from its top holds that list where it
    /// is, rather than zeroing it the way `pinScrollToTop` does for a pull down from the top: the
    /// Replies list sits at its newest reply, and jumping it to the oldest under the finger would be
    /// the wrong list. The panel lowers the held offset as it grows, so the last row stays down.
    private var heldPanel: StoryViewersPanelView?
    private func holdListIfScrolled() {
        guard dragOwnsSheet, heldPanel == nil, let c = centerPanel, c.scrollOffsetY > 0.5 else { return }
        c.freezeScroll(true)
        heldPanel = c
    }

    /// The one question the list hand-off turns on.
    private func shouldSheetTakeDrag(velocity: CGFloat) -> Bool {
        if progress < 0.999 { return true }               // not fully open → the sheet is the thing moving
        // ⚠️ AT HALF AND PUSHING UP, THE SHEET GROWS WHEREVER THE LIST IS (owner 2026-10-25: "reply
        // sheet sometimes scroll up is not working"). The Replies tab opens scrolled to the newest
        // reply, so its list is never at its top; asking the offset first sent the push to a list
        // already at its end, and nothing moved. The list is held where it is while the sheet grows
        // — see `holdListIfScrolled`.
        if velocity < 0 && expand < 0.999 { return true }
        // The list on screen — a neighbour's scroll position is nothing to do with this drag.
        if (centerPanel?.scrollOffsetY ?? 0) > 0.5 { return false }   // let it scroll
        if velocity > 0 { return true }                   // at the top and pulling down → collapse
        // ⚠️ AT THE TOP AND PUSHING UP: THE SHEET GROWS UNTIL IT IS FULL, and only then does the list
        // scroll. This line is the half → full gesture.
        //
        // Theirs is the same rule, written from the other side: while the list is in `.half` an
        // upward drag is accumulated into the sheet's height rather than into the scroll view —
        //
        //     if self.viewListDisplayState == .half && verticalPanState.didLockScrolling {
        //         verticalPanState.accumulatedOffset += -overflowY
        //
        // — and `didLockScrolling` is set the moment the scroll view is at its top. So the list is
        // only scrollable once there is no more sheet to open.
        return expand < 0.999
    }

    // MARK: Sheet height stops

    private func setSearchExpanded(_ on: Bool) {
        // The reference app's 0.5s spring for the search jump specifically; a drag-driven expand uses
        // their 0.4s, which is the number on that transition in their source.
        animateExpand(to: on ? 1 : 0, duration: 0.5, damping: 0.85)
    }

    /// Take the sheet to a stop, half (0) or full (1), on a spring.
    ///
    /// `expand` is a plain stored property and nothing animates it directly. What animates is the
    /// LAYOUT it produces: setting it inside the block and laying out there is the shape the search
    /// expansion has always used, and the frames that change are what carry the curve.
    /// `.allowUserInteraction` for the same reason every settle in this file has it — a finger has to
    /// be able to interrupt one.
    private func animateExpand(to target: CGFloat, duration: Double = 0.4, damping: CGFloat = 0.85) {
        guard abs(expand - target) > 0.0001 else { return }
        UIView.animate(withDuration: duration, delay: 0, usingSpringWithDamping: damping,
                       initialSpringVelocity: 0, options: [.allowUserInteraction]) {
            self.expand = target
            self.setNeedsLayout()
            self.layoutIfNeeded()
        }
    }

}

/// Axis-locked pan for the sheet's window-level gestures. Judges the CUMULATIVE movement since
/// touch-down and fails fast on the wrong axis, so a horizontal cover-flow swipe never loses its
/// first frames to a vertical recognizer and vice versa. (The reference app's own directional gesture
/// recognizer decides the same way: 2:1 dominance wins immediately, a distance deadline settles
/// ambiguous diagonals.)
/// AXIS-LOCKED PAN, USING THE REFERENCE APP'S OWN VALIDATION RULE.
///
/// ⚠️ THIS CLASS DECIDES WHICH GESTURE OWNS A TOUCH, AND THE OLD RULE WAS THE REASON A SWIPE ON THE
/// THUMBNAILS SOMETIMES MOVED THE SHEET INSTEAD OF THE ROW.
///
/// What it used to do: wait for 8pt of travel and then compare the two axes at a 1.2 ratio. What the
/// sheet's own outside pan did was worse — it was a plain `UIPanGestureRecognizer` and arbitrated in
/// `shouldBegin` on INSTANTANEOUS VELOCITY at the ~10pt mark. Velocity is a sample, not a summary: a
/// thumb that has already travelled 20pt sideways but happens to be drifting down at the instant the
/// recogniser asks reports `|vy| >= |vx|`, so the sheet took the whole gesture and cancelled the
/// row's touches under it.
///
/// Their rule, read from `InteractiveTransitionGestureRecognizer.touchesMoved` and reproduced here
/// exactly, arbitrates on ACCUMULATED TRANSLATION and decides far earlier:
///
///   · past 10pt of total travel, the larger axis simply wins (`>=`, so a perfect diagonal is
///     resolved rather than left hanging);
///   · below that, 2pt on the wrong axis with double the dominance FAILS the recogniser outright;
///   · below that, 2pt on the right axis with double the dominance VALIDATES it.
///
/// So a horizontal swipe kills the vertical recogniser after two points of movement — long before
/// either could have begun — and the row never has a competitor to lose to.
///
/// ⚠️ AND TOUCHES ARE WITHHELD FROM `super` UNTIL VALIDATION, WHICH IS THEIRS TOO. A pan that starts
/// accumulating translation before it knows it owns the gesture begins with a jump of however far
/// the finger travelled while it was deciding. Withheld, the translation starts at the moment of
/// validation, which is why `.began` can be forced at 2pt without the content leaping.
final class DirectionalSheetPan: UIPanGestureRecognizer {
    enum Axis { case vertical, horizontal }
    let axis: Axis
    private var startPoint: CGPoint?
    /// The gesture has been proven to be on our axis. Until then nothing reaches `super`.
    private var validated = false

    init(axis: Axis, target: AnyObject, action: Selector) {
        self.axis = axis
        super.init(target: target, action: action)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        startPoint = touches.first?.location(in: view)
    }

    override func reset() {
        super.reset()
        startPoint = nil
        validated = false
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        var fireBegan = false
        if !validated, let touch = touches.first {
            let loc = touch.location(in: view)
            let start = startPoint ?? loc
            // ON our axis and ACROSS it, named for the axis rather than for x and y, so the two
            // branches below are one piece of arithmetic instead of two mirrored copies.
            let along = axis == .vertical ? abs(loc.y - start.y) : abs(loc.x - start.x)
            let across = axis == .vertical ? abs(loc.x - start.x) : abs(loc.y - start.y)
            let total = sqrt(along * along + across * across)
            if total > 10 {
                // Force the dominant direction after 10pt. `>=` on OUR axis, matching theirs.
                if along >= across { validated = true; fireBegan = true } else { state = .failed; return }
            } else if across > 2, across > along * 2 {
                state = .failed
                return
            } else if along > 2, across * 2 < along {
                validated = true
                fireBegan = true
            }
        }
        guard validated else { return }
        super.touchesMoved(touches, with: event)
        if fireBegan, state == .possible { state = .began }
    }
}

// MARK: - Simultaneous recognition

extension StoryViewersSheetView: UIGestureRecognizerDelegate {
    /// THE ONE LINE THE SWIFTUI VERSION COULD NOT WRITE. The sheet's pan and the table's pan run
    /// together, and `handlePan` decides which of them the movement belongs to on each event. Without
    /// this the two recognisers cancel one another and you get the dead drag the arbiter existed to
    /// paper over. (The window pans are location-partitioned from `pan` in shouldBegin, so "always
    /// yes" cannot put two of OUR writers on one touch.)
    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }

}

// MARK: - Row contents

/// One viewer, exactly as the SwiftUI sheet drew it. Extracted so the UIKit cell and any future
/// caller render the same row rather than two that look alike today.
struct StoryViewerRowContent: View {
    let viewer: StoryViewerInfo
    var onSendMessage: () -> Void
    /// Open this person's profile. The whole row is the target — his ask: "if I click profile, user
    /// or name or other area, one tap shows that person's profile".
    var onOpenProfile: () -> Void = {}
    /// "Hide my stories from X", and the way back. The label flips, so one row is both states and
    /// there is never a menu offering to hide somebody who is already hidden.
    var onToggleHidden: () -> Void = {}
    var onBlock: () -> Void = {}
    var isHidden: Bool = false
    /// FARIIN PLUS, STORY REWATCH (owner 2026-11-19): how many times this person came back to the
    /// story. 0 draws nothing; only ever non-zero for a Plus author (see `PlusRewatch`).
    var rewatch: Int = 0
    /// The chip landed after the row was on screen (owner 2026-11-21): it fades in where it sits.
    var rewatchFadeIn: Bool = false
    @State private var rewatchTip = false
    /// A group story's admin who did not post it (owner 2026-10-23): the list only, no "…" menu.
    var readOnly: Bool = false

    /// How long ago, not the date (owner 2026-10-25: "only show like 26m ago, 1h ago").
    private func dateFmt(_ d: Date) -> String {
        let s = max(0, Int(Date().timeIntervalSince(d)))
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60)m ago" }
        if s < 86_400 { return "\(s / 3600)h ago" }
        return "\(s / 86_400)d ago"
    }

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: viewer.name, photoUrl: viewer.photoUrl, size: 46)
                // ⛔ ONE AVATAR PER PERSON (owner 2026-11-02: Salmo flashed test2's face). A reused row keeps
                // this view and its loaded picture while the next person's photo loads; a new id starts clean.
                .id(viewer.id)
                .overlay(alignment: .bottomTrailing) {
                    // HIS REFERENCE DESIGN (2026-08-05 image): a soft rose disc riding the
                    // avatar's bottom-right corner with a WHITE heart glyph — bigger than the old
                    // 19pt emoji-in-red-ring, no border, just a soft shadow lifting it off the
                    // photo. A liked story draws the heart; any other reaction emoji sits on the
                    // same disc so the row reads as one design.
                    if let r = viewer.reaction, !r.isEmpty {
                        // A liquid glass disc (owner 2026-10-27), the heart red on it.
                        ZStack {
                            if r == "❤️" {
                                Image(systemName: "heart.fill")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundStyle(Color(red: 1.0, green: 0.27, blue: 0.38))
                            } else {
                                Text(r).font(.system(size: 11))
                            }
                        }
                        .frame(width: 22, height: 22)
                        .liquidGlass(Circle())
                        .environment(\.colorScheme, .dark)
                        .offset(x: 5, y: 4)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(viewer.name).font(.body.weight(.semibold)).foregroundStyle(.white)
                // No tick, the time in bold (owner 2026-10-27).
                Text(dateFmt(viewer.viewedAt))
                    .font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.5))
            }
            Spacer()
            if rewatch > 0 {
                // A tap explains the chip in a small bubble (owner 2026-11-20), instead of opening
                // the profile like the rest of the row.
                Button { rewatchTip = true } label: { rewatchChip }
                    .buttonStyle(.plain)
                    .popover(isPresented: $rewatchTip, arrowEdge: .top) {
                        Text(rewatch == 1
                             ? "\(viewer.name) watched your story again."
                             : "\(viewer.name) watched your story \(rewatch) more times.")
                            .font(.footnote)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: 240, alignment: .leading)
                            .padding(.horizontal, 14).padding(.vertical, 10)
                            .presentationCompactAdaptation(.popover)
                    }
                    .modifier(RewatchChipFade(enabled: rewatchFadeIn))
                    // One chip per person: a reused row showing somebody else starts its own fade.
                    .id(viewer.id)
            }
            if !readOnly {
                Menu {
                    rowActions
                } label: {
                    Image(systemName: "ellipsis").font(.body).foregroundStyle(.white.opacity(0.55))
                        .frame(width: 38, height: 38).contentShape(Rectangle())
                }
            }
        }
        // ONE TAP ANYWHERE ON THE ROW OPENS THE PROFILE, and the contentShape is what makes the gaps
        // count: without it the empty space between the name and the "…" is not part of the row and
        // a tap there does nothing.
        .contentShape(Rectangle())
        .onTapGesture { onOpenProfile() }
        // ⚠️ NO LONG PRESS HERE, ON HIS 2026-08-18 ORDER: "when i long press and when i click that
        // 3dot button is using same menu same thing — remove long press, users will use that dot".
        //
        // It was deliberate once, on the reasoning that people reach for both and finding one of
        // them empty reads as broken. He has now used it and ruled the other way, and he is right
        // about the cost: a press-and-hold on a row whose TAP opens a profile means every slow tap
        // is a coin toss between a menu and a profile, and the "…" is already sitting at the end of
        // the row saying where the menu is.
        //
        // `rowActions` stays exactly where it was, behind the "…". Nothing about the menu changes.
    }

    /// A rewatch chip that lands after its row fades in over 0.25 s (owner 2026-11-21: they popped in).
    /// It sits in the room the row's spacer gives it, so the name and the "…" do not move.
    private struct RewatchChipFade: ViewModifier {
        let enabled: Bool
        @State private var shown = false
        init(enabled: Bool) { self.enabled = enabled }
        func body(content: Content) -> some View {
            content
                .opacity(enabled && !shown ? 0 : 1)
                .onAppear {
                    guard enabled, !shown else { return }
                    withAnimation(.easeOut(duration: 0.25)) { shown = true }
                }
        }
    }

    /// The ↻ chip beside a person who watched the story again (approved preview "7 REWATCH"): the
    /// count in the Plus colour on a soft capsule of the same colour.
    private var rewatchChip: some View {
        HStack(spacing: 3) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 11, weight: .bold))
            Text("\(min(rewatch, 999))")
                .font(.caption.weight(.semibold))
                .monospacedDigit()
        }
        // Owner 2026-11-20: black icon and number on a solid grey capsule (was Plus blue on a
        // blurry blue tint). The viewers panel is always dark, so the grey reads clearly on it.
        .foregroundStyle(Color.black)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color(white: 0.80)))
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(rewatch == 1 ? "Watched again once" : "Watched again \(rewatch) times")
    }

    /// The one definition of what you can do to a viewer, behind the "…" at the end of the row.
    @ViewBuilder private var rowActions: some View {
        Button(action: onSendMessage) { Label("Send message", systemImage: "message") }
        Button(action: onToggleHidden) {
            // The label carries the state, so the menu never offers to hide somebody already hidden.
            Label(isHidden ? "Don't hide my stories from \(viewer.name)"
                           : "Hide my stories from \(viewer.name)",
                  systemImage: isHidden ? "eye" : "eye.slash")
        }
        // Destructive and last, where iOS puts the action you least want to hit by accident.
        Button(role: .destructive, action: onBlock) {
            Label("Block \(viewer.name)", systemImage: "hand.raised")
        }
    }
}

// MARK: - SwiftUI bridge

/// Hosts `StoryViewersSheetView` and keeps it in step with the host's `progress`.
///
/// The binding is TWO-WAY on purpose and that is the whole point of it: the finger writes progress
/// from inside UIKit, and the host's own opens and closes (the swipe-up on the story, the settle
/// spring, the parked-sheet self-heal) write it from outside. One number, either direction, and
/// the live story's morph reads the same one — so the sheet and the card behind it cannot disagree
/// about how far open the sheet is.
struct StoryViewersSheet: UIViewRepresentable {
    let activeStoryId: String
    /// A story's audience, in words, and whether it earns a second tab — BY ID, not just for the one
    /// on screen. The sheet holds a real panel per story now and each of them wears its own
    /// audience, so the neighbour arrives with the right tabs already on it instead of inheriting
    /// the tabs of the story you were reading. See `storyAudienceTitle` in StoriesViews.
    var audienceFor: (String) -> (title: String, bothTabs: Bool) = { _ in ("All Viewers", true) }
    /// A story's group, by id (owner 2026-10-23): non-nil gives its panel Views and Replies tabs.
    var groupIdFor: (String) -> String? = { _ in nil }
    @Binding var progress: CGFloat
    var carouselBand: CGRect = .zero
    var hasPrev: Bool = false
    var hasNext: Bool = false
    /// The stories either side of `activeStoryId`. The sheet needs the IDS, not just whether they
    /// exist, because each of them is a real panel it builds and fills in advance — see
    /// `Coordinator.sync`. Empty string = no neighbour that way.
    var prevStoryId: String = ""
    var nextStoryId: String = ""
    var onClose: () -> Void
    var onCollapseTap: () -> Void = {}
    var onRelease: (CGFloat, CGFloat, CGFloat) -> Void = { _, _, _ in }
    var onDragActive: (Bool) -> Void = { _ in }
    var onPage: (Int) -> Void = { _ in }
    var onPageDrag: (CGFloat) -> Void = { _ in }
    /// Tap a viewer row → show that person's profile. The host owns the presentation.
    var onOpenProfile: (StoryViewerInfo) -> Void = { _ in }
    /// THE TAP'S ONE-SHOT SLIDE HINT — see `StorySheetPageDrag.pendingSheetSlide`. Consumed (not
    /// just read) on every sync, so a hint can never outlive the change of story it was written
    /// for. Nil box = no slides ever, which keeps every other construction of this sheet exactly
    /// what it was.
    var slideBox: StorySheetPageDrag? = nil
    /// BUMPED EVERY TIME THE SERVER'S VIEW COUNTER FOR THE STORY ON SCREEN MOVES. The host owns the
    /// listener (`observeViewCount`); this is the whole of what the sheet needs to know about it.
    /// Defaulted, so every other construction of this sheet is unchanged.
    var refreshTick: Int = 0

    func makeUIView(context: Context) -> StoryViewersSheetView {
        let v = StoryViewersSheetView()
        v.onProgress = { [slideBox] p in
            // ⚠️ THE ROW IS MOVED HERE, IN THE SHEET'S OWN CALLBACK, AND NOT IN THE SwiftUI PASS THE
            // BINDING BELOW SCHEDULES. THAT ONE HOP IS HIS "the sheet returns smoothly but the top
            // preview's centre item jumps or snaps back".
            //
            // The sheet lays ITSELF out inside `setProgress` — `setNeedsLayout` + `layoutIfNeeded`,
            // synchronously, in the same runloop turn the finger or the release spring wrote. The
            // live story did not: it went `progress` → `@State viewersProgress` → `.onChange` →
            // `driveMorph` → `setFraction`, which is at best one render later and at worst several
            // of the spring's frames folded into one pass, because SwiftUI is free to coalesce
            // writes that arrive between two of its renders. So the panel travelled every frame and
            // the card travelled in fewer, larger steps — one movement, two clocks, and the card
            // arriving in jumps is exactly what that looks like.
            //
            // The sideways page-drag already learned this and says so on `StorySheetPageDrag.deliver`
            // ("the row is moved inside this callback rather than inside the SwiftUI pass the write
            // schedules"). This is the same hop for the vertical one, which was the half that never
            // got it.
            //
            // ⚠️ IDEMPOTENT, SO THE OLD PATH IS LEFT ALONE RATHER THAN CUT. `driveMorph` still calls
            // `setFraction` with this same number on its own pass, and `setFraction` returns at once
            // when the fraction has not changed — so the SwiftUI route keeps every other thing it
            // does (the watchdog, the caption's progress, the latched content rect) and simply finds
            // the row already where it should be. Nothing here decides anything: the clamp is the
            // whole of `sheetSizeFraction`, whose own note explains why the two are one number.
            slideBox?.rowLink?.setFraction(max(0, min(1, p)))
            // `applying` guards the loop: without it, writing the binding here would come straight
            // back through updateUIView and fight the finger.
            context.coordinator.applying = true
            progress = p
            context.coordinator.applying = false
        }
        v.onClose = onClose
        v.onCollapseTap = onCollapseTap
        v.onRelease = onRelease
        v.onDragActive = onDragActive
        v.onPage = onPage
        v.onPageDrag = onPageDrag
        v.carouselBand = carouselBand
        v.hasPrev = hasPrev
        v.hasNext = hasNext
        v.onSendMessage = { viewer in
            AppRouter.shared.pendingChatName = viewer.name
            AppRouter.shared.pendingChatPhoto = viewer.photoUrl
            AppRouter.shared.pendingChatId = ChatService.convId(AuthService.shared.uid ?? "", viewer.id)
            onClose()
            NotificationCenter.default.post(name: .init("storyForceClose"), object: nil)
        }
        // Tap a row → that person's profile. Handed to the host rather than routed from here: the
        // host already presents exactly this sheet for the story header, and two presentations of
        // one screen would be two things to keep in step.
        v.onOpenProfile = { viewer in onOpenProfile(viewer) }
        // Block: writes the conversation AND revokes my live stories from them, which
        // `ChatService.setBlocked` already does — the audience is frozen at post time, so without
        // that reach-back a blocked person keeps watching for up to 24 hours.
        v.onBlock = { viewer in
            let cid = ChatService.convId(AuthService.shared.uid ?? "", viewer.id)
            Task { await ChatService.setBlocked(cid, true) }
        }
        context.coordinator.view = v
        context.coordinator.audienceFor = audienceFor
        context.coordinator.groupIdFor = groupIdFor
        context.coordinator.sync(active: activeStoryId, prev: prevStoryId, next: nextStoryId,
                                 slide: slideBox?.takePendingSheetSlide())
        return v
    }

    func updateUIView(_ v: StoryViewersSheetView, context: Context) {
        if !context.coordinator.applying { v.setProgress(progress) }
        // A view landed on the story on screen: ask its list again. See `Coordinator.refresh`.
        context.coordinator.refresh(active: activeStoryId, tick: refreshTick)
        v.carouselBand = carouselBand
        v.hasPrev = hasPrev
        v.hasNext = hasNext
        // The closure is rebuilt on every render and closes over this pass's story array, so it is
        // replaced rather than kept — a stale one would answer for stories that have since moved.
        context.coordinator.audienceFor = audienceFor
        context.coordinator.groupIdFor = groupIdFor
        context.coordinator.sync(active: activeStoryId, prev: prevStoryId, next: nextStoryId,
                                 slide: slideBox?.takePendingSheetSlide())
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    /// KEEPS THE THREE PANELS POINTED AT THE RIGHT THREE STORIES AND FED.
    ///
    /// There is no "preview" any more and no notion of the panel being borrowed. Each story has its
    /// own panel and its own fetch; this only decides which three stories are up and pushes each
    /// one's people into its own panel whenever they arrive. That is the reference app's shape too:
    /// it preloads the current item's list and both neighbours' (`preloadViewListIds`) so a sideways
    /// swipe never brings in a spinner.
    final class Coordinator {
        weak var view: StoryViewersSheetView?
        var applying = false
        var audienceFor: (String) -> (title: String, bothTabs: Bool) = { _ in ("All Viewers", true) }
        var groupIdFor: (String) -> String? = { _ in nil }
        private var activeId = ""
        private var prevId = ""
        private var nextId = ""
        /// One fetch per story at a time. Scrubbing the carousel walks `activeId` across every card,
        /// and without this each pass would start the same three reads again.
        private var tasks: [String: Task<Void, Never>] = [:]
        /// Failed reads in a row, per story. The second one ends the skeleton (`setLoadFailed`).
        private var failures: [String: Int] = [:]

        func sync(active: String, prev: String, next: String, slide: Int? = nil) {
            let moved = active != activeId || prev != prevId || next != nextId
            activeId = active; prevId = prev; nextId = next
            view?.audienceFor = audienceFor
            if moved { view?.setStories(center: active, prev: prev, next: next, slide: slide) }
            // Audience every pass, not only on a move: a story's own audience can be re-read by the
            // host (it comes from the live repository) without the neighbours changing.
            for id in [active, prev, next] where !id.isEmpty {
                let a = audienceFor(id)
                view?.setAudience(title: a.title, bothTabs: a.bothTabs, for: id)
                view?.setGroupId(groupIdFor(id), for: id)
            }
            guard moved else { return }
            for id in [active, prev, next] where !id.isEmpty { fill(id) }
        }

        /// Put a story's people in that story's own panel, fetching them once if they are not held.
        ///
        /// - Parameter force: ask again even when a list is already held. Used when the story's own
        ///   view COUNT has moved under an open sheet — see `refreshIfCountMoved`.
        private func fill(_ id: String, force: Bool = false) {
            // ⛔ A HIT IS SHOWN AT ONCE AND STILL REFRESHED BEHIND (owner 2026-08-22: "viewers,
            // they have a cache, make it like that, cache each story").
            //
            // Read on his instruction: the reference keeps a live list context per story id, in
            // memory, on the STORY SCREEN — so dismissing the viewers sheet and opening it again
            // shows the people instantly, and only closing the story entirely forgets them. Its
            // promise replays the last value to a new subscriber, which is what suppresses the
            // shimmer. Ours had all of that except the lifetime: the cache sat on this coordinator,
            // which SwiftUI builds fresh for every presentation of the sheet, so every reopen was a
            // cold start with a spinner.
            //
            // ⚠️ AND OURS REFRESHES ON A HIT, WHICH THEIRS DOES NOT. Theirs can afford not to because
            // its cache dies with the screen; a longer-lived one that never re-asks would show a
            // list that is quietly out of date. Showing the held list first and correcting it behind
            // is the same felt behaviour with none of that risk — and it is already the rule the
            // forced path below follows for exactly this reason.
            if let hit = StoryViewerListCache.get(id) {
                view?.setViewers(hit, for: id)
                view?.setLoading(false, for: id)
                guard tasks[id] == nil else { return }
                // fall through and re-ask quietly, with the list already on screen
            }
            guard tasks[id] == nil else { return }
            // A forced re-ask keeps the list that is already on screen rather than emptying it behind
            // a spinner: the people who watched are still the people who watched, plus whoever is new.
            let held = StoryViewerListCache.get(id) != nil
            if !held { view?.setLoading(true, for: id) }
            tasks[id] = Task { [weak self] in
                async let fetched = StoriesService.shared.fetchViewers(storyId: id)
                // ⛔ THE REWATCH CHIPS COME WITH THE ROWS (owner 2026-11-21: the rows showed, then the
                // ↻ pills popped in a moment later). The list read and the rewatch ask (started when
                // the panel was built) run side by side, and a first paint behind the skeleton waits
                // for both, so the rows are drawn once with their chips. Only when this story has
                // no numbers in hand at all, and never past 1.5 s: an ask that hangs (offline) must
                // not hold the list. A list already on screen never waits; its chips fade in.
                if !held { await PlusRewatch.settle(id, limit: 1.5) }
                let people = await fetched
                await MainActor.run {
                    guard let self else { return }
                    self.tasks[id] = nil
                    // A failed read with nothing held is NOT "No views yet": keep the spinner and
                    // ask again shortly, for as long as this story is one of the three on screen.
                    if people == nil, StoryViewerListCache.get(id) == nil {
                        // …but not as a skeleton FOREVER (owner 2026-10-24): after two misses the
                        // panel says it could not load, and the retries carry on behind that line.
                        let n = (self.failures[id] ?? 0) + 1
                        self.failures[id] = n
                        if n >= 2 { self.view?.setLoadFailed(for: id) }
                        self.retryLater(id)
                        return
                    }
                    if people != nil { self.failures[id] = nil }
                    self.view?.setLoading(false, for: id)
                    // ⚠️ A FAILED READ IS NEVER REMEMBERED, AND THAT IS HIS "No views yet" UNDER A
                    // CARD READING ONE VIEW.
                    //
                    // `fetchViewers` answers nil when the request itself failed. This used to take
                    // `[]` for that and write it into `cache[id]` — so one dropped request showed
                    // "nobody watched this" AND made sure the panel never asked again for the whole
                    // sitting, beside a count that had been fetched successfully a moment earlier.
                    guard let people else { return }
                    StoryViewerListCache.put(people, for: id)
                    self.view?.setViewers(people, for: id)
                }
            }
        }

        /// ⚠️ THE LIST FOLLOWS THE STORY WHILE THE SHEET IS OPEN — it used to be fetched once and
        /// never again, so somebody watching his story while he had the sheet up did not appear until
        /// he closed it and opened it again. Theirs updates in place.
        ///
        /// The signal is the host's live view-count listener (`observeViewCount`), which only fires
        /// when the server's counter actually moves — so this costs nothing until there is real news,
        /// and one re-ask per change is the whole of it. The panel keeps the list it is showing while
        /// the re-ask runs.
        func refresh(active: String, tick: Int) {
            guard tick != lastTick else { return }
            let first = lastTick == nil
            lastTick = tick
            // The first tick is the listener attaching, which tells us nothing we did not just fetch.
            // No held list is no reason to skip: a first read that failed is exactly when a moved
            // count should make it ask again.
            guard !first, !active.isEmpty else { return }
            scheduleRefresh(active)
        }

        /// A failed first read, asked again every 3 seconds while the story is still on screen.
        private func retryLater(_ id: String) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, self.view != nil,
                      [self.activeId, self.prevId, self.nextId].contains(id),
                      self.tasks[id] == nil, StoryViewerListCache.get(id) == nil else { return }
                self.fill(id)
            }
        }
        private var lastTick: Int?

        /// 2026-09-24 audit: ONE RE-ASK PER BURST, NOT ONE PER VIEW. A story being watched by a crowd
        /// moves its count several times a second, and each move re-read the whole list. Now a move
        /// waits a moment for the next one and the list is read once for the lot. A tick that lands
        /// while a read is still running used to be dropped (`fill` refuses a second task), which
        /// could leave the newest viewer off the list; it now waits for that read and asks again.
        private var refreshWork: DispatchWorkItem?
        private func scheduleRefresh(_ id: String) {
            refreshWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                if self.tasks[id] != nil { self.scheduleRefresh(id); return }
                self.fill(id, force: true)
            }
            refreshWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
        }
    }
}
