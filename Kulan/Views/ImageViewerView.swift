import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass
import Photos
import ImageIO
import AVFoundation

// Direction-locked pan gesture recognizer. Fariin-local copy so the
// app target can use it (the StoryUI package has its own). Only begins in the allowed direction.
final class DirectionalPanGestureRecognizer: UIPanGestureRecognizer {
    enum Dir { case up, down, left, right, vertical }   // .vertical = the dismiss config (up AND down engage)
    let dir: Dir
    /// Where this touch started, so the direction test can look at the WHOLE gesture so far.
    private var origin: CGPoint?
    /// How far the finger must travel before the direction is considered known. Below this the vector
    /// is noise — a fingertip rolls a point or two sideways at the start of any swipe.
    private let decisionDistance: CGFloat = 12

    init(direction: Dir, target: AnyObject, action: Selector) {
        self.dir = direction
        super.init(target: target, action: action)
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        origin = touches.first?.location(in: view)
        super.touchesBegan(touches, with: event)
    }

    override func reset() {
        origin = nil
        super.reset()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        if state == .possible {
            guard let touch = touches.first else { return }
            let start = origin ?? touch.previousLocation(in: view)
            let loc = touch.location(in: view)
            // CUMULATIVE from the touch's start, not the delta since the last sample. Per-sample was the
            // bug behind "when I swipe left and right it does scroll down": one noisy frame in the
            // middle of a horizontal swipe reads as vertical, and since `.vertical` deliberately never
            // self-cancels once begun, that single frame handed the whole swipe to the dismiss. Judging
            // the whole vector instead means a sideways swipe stays sideways however the finger wobbles.
            let dx = loc.x - start.x
            let dy = loc.y - start.y
            guard hypot(dx, dy) >= decisionDistance else { return }   // too early to tell — keep waiting
            let ok: Bool = {
                if abs(dy) > abs(dx) {
                    if dir == .vertical { return true }   // any predominantly-vertical move engages
                    if dir == .up, dy < 0 { return true }
                    if dir == .down, dy > 0 { return true }
                } else {
                    if dir == .left, dx < 0 { return true }
                    if dir == .right, dx > 0 { return true }
                }
                return false
            }()
            // FAIL, don't just wait. Staying `.possible` left the dismiss armed for the rest of the
            // touch, so a horizontal swipe that drifted downward halfway through still triggered it —
            // and while it stayed armed it was competing with the pager for the same finger, which is
            // why paging did not track cleanly. Failing releases the touch to the pager for good.
            guard ok else { state = .failed; return }
        }
        super.touchesMoved(touches, with: event)
        if state == .began {
            let v = velocity(in: view)
            switch dir {
            case .left, .right: if abs(v.y) > abs(v.x) { state = .cancelled }
            // NO self-cancel for a vertical dismiss drag. the reference app's DirectionalPanGestureRecognizer
            // takes `.vertical` as an OptionSet that matches neither their `.up/.down` nor
            // `.left/.right` case, so it falls through to `default: break` and never cancels. Ours
            // cancelled whenever |vx| > |vy| for one sample — and a cancelled recogniser is DEAD for
            // the rest of the touch, so any slightly diagonal drag did nothing at all. That
            // intermittent dead drag is the "not working very well".
            case .up, .down: if abs(v.x) > abs(v.y) { state = .cancelled }
            case .vertical: break
            }
        }
    }
}

// Full-screen photo viewer. Zoom/pan uses ZoomableMediaView (UIScrollView).
// Drag down at rest dismisses; when opened with a gallery, swipe horizontally to page between photos
// (like the native photo viewer). Chrome follows the current page.
struct ImageViewerView: View {
    let gallery: [Message]              // all images in this context (chat / media grid), oldest→newest
    let cid: String
    // REMOVED: a second source-rect open state, a SECOND open animation that lived alongside
    // MediaOpen.fly. Every call site passed nil, so it never ran — but it was a whole parallel
    // pipeline with a different spring (0.38 vs the reference app's 0.25), a hardcoded 16pt radius, and
    // `AppWindow.bounds` instead of the transition container. Exactly the duplicated-view and
    // frame-mismatch hazard the media transition is supposed to be free of. One pipeline now: the
    // UIKit animator pair in MediaDismiss.swift owns both directions.
    @State private var current: String  // id of the page being shown
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase   // re-warm `loaded` on return, see the overlay

    // Pen edit → full editor → SEND: wired by the conversation (nil in profile/gallery contexts, where
    // there's no send pipeline — the pen button hides there). (data, caption, viewOnce).
    var onSendEdited: ((Data, String, Bool) -> Void)? = nil
    // Delete-for-me (local hide) wired by the conversation — nil in profile/gallery contexts, where the
    // trash offers only Delete for Everyone (own media). When present, the viewer offers BOTH options
    // like the message bubble's delete.
    var onDeleteForMe: ((Message) -> Void)? = nil
    // Delete-for-everyone wired by the conversation: the bubble becomes a tombstone at once and the
    // server works behind it, so the viewer closes without waiting. nil keeps the awaited path.
    var onDeleteForEveryone: ((Message) -> Void)? = nil
    // The visible viewport of the screen the media came from (window coords) — the drag-close's landing
    // is clipped through it (the reference app's clippingAreaInsets). The conversation wires this to the message
    // list's live viewport; profile/gallery leave it nil (no clipping, same as before).
    var clipProvider: () -> CGRect? = { nil }
    // Which screen's tile registry this viewer lands on (chat bubble vs All Media tile vs profile
    // thumb). They share message ids, so the scope is what keeps them apart.
    var rectScope: MediaOpenRects.Scope = .chat
    /// Album pages are synthetic "<parentId>-<index>" messages that exist on no server, so Forward
    /// cannot send one. The screen that built the pages hands back the real album message by its id
    /// (the chat's repository), and Forward sends the WHOLE album, as the chat's own Forward does.
    /// nil, or no match: Forward is hidden on album pages (the system share stays).
    var albumMessage: ((String) -> Message?)? = nil
    /// The media of a quote sent with its text hidden (owner 2026-11-21): the pages are the quoted
    /// post's pictures, so the viewer names the channel on a "From" capsule that opens the post, and
    /// offers no Delete or Forward for pages that are not messages of their own. nil everywhere else.
    var quoteSource: QuoteViewerSource? = nil
    /// The chat opens this viewer as the photo starts flying (`ThreadView.openPhoto`), the way the
    /// video viewer opens: until the copy lands only the controls show, fading in over it; the black
    /// and the photo wait for the landing, and nothing takes a touch or a swipe before it. Everywhere
    /// else it opens landed.
    @ObservedObject private var arrival: EditorArrival
    private struct PenEditWrap: Identifiable { let id = UUID(); let image: UIImage }
    @State private var penEdit: PenEditWrap?

    // Single-image entry (existing call sites): a one-page gallery.
    init(message: Message, cid: String,
         onSendEdited: ((Data, String, Bool) -> Void)? = nil,
         onDeleteForMe: ((Message) -> Void)? = nil,
         onDeleteForEveryone: ((Message) -> Void)? = nil,
         clipProvider: @escaping () -> CGRect? = { nil },
         rectScope: MediaOpenRects.Scope = .chat,
         arrival: EditorArrival = EditorArrival(landed: true)) {
        self.gallery = [message]; self.cid = cid
        _arrival = ObservedObject(wrappedValue: arrival)
        self.onSendEdited = onSendEdited
        self.onDeleteForMe = onDeleteForMe
        self.onDeleteForEveryone = onDeleteForEveryone
        self.clipProvider = clipProvider
        self.rectScope = rectScope
        _current = State(initialValue: message.id)
    }
    // Gallery entry: swipe between all the images, starting at `message`.
    init(message: Message, in gallery: [Message], cid: String,
         onSendEdited: ((Data, String, Bool) -> Void)? = nil,
         onDeleteForMe: ((Message) -> Void)? = nil,
         onDeleteForEveryone: ((Message) -> Void)? = nil,
         clipProvider: @escaping () -> CGRect? = { nil },
         rectScope: MediaOpenRects.Scope = .chat,
         arrival: EditorArrival = EditorArrival(landed: true),
         albumMessage: ((String) -> Message?)? = nil,
         quoteSource: QuoteViewerSource? = nil) {
        _arrival = ObservedObject(wrappedValue: arrival)
        self.albumMessage = albumMessage
        self.quoteSource = quoteSource
        let list = gallery.isEmpty ? [message] : gallery
        self.gallery = list
        self.cid = cid
        self.onSendEdited = onSendEdited
        self.onDeleteForMe = onDeleteForMe
        self.onDeleteForEveryone = onDeleteForEveryone
        self.clipProvider = clipProvider
        self.rectScope = rectScope
        _current = State(initialValue: message.id)
        // Seeded so the FIRST frame renders the opened page, not a window centred on 0.
        _windowIndex = State(initialValue: list.firstIndex { $0.id == message.id } ?? 0)
    }

    @State private var chromeHidden = false     // single-tap toggles header + toolbar (Apple Photos)
    @State private var chromeEntered = false    // the open fade (0.15 s linear), see `chromeLayer`
    @State private var saved = false
    @State private var saveError = false
    @State private var confirmDelete = false
    @State private var deleteFailed = false     // the server refused — say so, like the bubble delete does
    /// 2026-11-26 (audit A25): a Delete for Everyone is on its way. The viewer stays open until it
    /// answers, and a second page deleted meanwhile raced the first one's album write.
    @State private var deletingForEveryone = false
    @State private var shareItems: [Any]?
    @State private var sharingToChats: ForwardShare?
    @State private var loaded: [String: UIImage] = [:]   // page id -> decrypted image (near pages only, see trimLoaded)
    @State private var stripThumbs: [String: UIImage] = [:]   // page id -> small filmstrip copy (audit H8)
    @State private var pageZoom: CGFloat = 1              // current page's zoom (1 == fit); gates drag-close
    /// Which page the ±1 render window is centred on. Deliberately BEHIND `current` — it catches up
    /// once a swipe has settled, so no page is built or torn down while a finger is still dragging.
    @State private var windowIndex = 0
    @State private var settleToken = 0                    // debounce: only the newest swipe settles
    @State private var zoomOutToken = 0                  // bump to ask the current page to return to fit
    @State private var closeToken = 0                    // bump → the button close flies home like the drag
    @State private var dismissing = false                 // dismiss in flight → live content hidden ONCE

    private var message: Message { gallery.first { $0.id == current } ?? gallery[0] }
    private var isMine: Bool { message.authorId == (AuthService.shared.uid ?? "") }
    /// Remote limit (flags 2026-11-13, deleteForEveryoneHours): the same window as the bubble's
    /// Delete for Everyone (ThreadView.canDeleteForEveryone). No window in a channel, nor for a group
    /// admin who may remove messages.
    private var mayDeleteForEveryone: Bool { isMine && ChatService.ownDeleteForEveryoneOpen(message, cid: cid) }
    /// ⛔ A group has no Delete for Me (owner 2026-10-26), as in the bubble's menu.
    private var inGroup: Bool { ChatService.deletesOnlyForEveryone(cid: cid) }
    /// Whether Delete leads anywhere: in a group only when it can go for everyone.
    /// A quoted post's page is no message of mine to delete (`quoteSource`).
    private var mayDelete: Bool { quoteSource == nil && (!inGroup || mayDeleteForEveryone) }

    // Header title: "You" for my own photo, else the other person's name.
    private var senderName: String {
        let me = AuthService.shared.uid ?? ""
        if message.authorId == me { return "You" }
        return ConversationsRepository.shared.conversations.first { $0.id == cid }?.displayName(me) ?? ""
    }
    private var dateLine: String { message.createdAt.formatted(date: .numeric, time: .shortened) }
    // NOT gated on `dismissing` any more: during a drag-close the chrome must stay in the tree so the
    // root-alpha scrub can fade it with the finger. Its 0.25s ease here would fight that scrub.
    //
    // ZOOM HIDES IT (owner, 2026-08-03: "if i start Zoom Image controls Make hide"), and then the TAP
    // OWNS IT AGAIN (his follow-up on 449: "after i zoom, tapping the image does not show the controls
    // again").
    //
    // The first version made zoom a second condition here, so while the photo was zoomed the chrome
    // was not hidden, it was OVERRULED — and a tap had nothing to flip that anyone could see. Zoom now
    // performs the SAME action a tap does, once, at the moment the pinch passes fit, and then gets out
    // of the way. One flag, one meaning, and every route in and out of it is a real toggle.
    //
    // The cost of the simpler rule, and it is the right one: returning to fit no longer brings the
    // buttons back by itself, and neither does paging to the next photo. That is Apple Photos' own
    // behaviour and it is what "each single tap toggles" asks for.
    private var chromeVisible: Bool { !chromeHidden }
    /// Anything at or under this ratio counts as "not zoomed". One number, three readers.
    private let zoomFitTolerance: CGFloat = 1.02

    private func closeViewer() {
        // ZOOM OUT FIRST, like the reference app — but the close must NEVER be hostage to the zoom-out. The old
        // version re-called itself until the zoom read ≤ 1.02, and with a STALE pageZoom (reported high
        // while the scroll view is actually at fit) zoomOutToFit no-ops, no zoom callback fires, and the
        // retry loop spun forever with the back arrow dead (user report: after a drag, the arrow stopped
        // working; screenshot showed the viewer stuck with chrome up). One zoom-out attempt, then close
        // regardless.
        if pageZoom > zoomFitTolerance {
            zoomOutToken += 1
            // Let the zoom settle so the closing state matches the screen — then close no matter what.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { closeToken += 1 }
        } else {
            // ONE exit for every way out (user report: the arrow cut away while the drag flew home).
            // The token routes the button close through MediaDismissHost's fly-home; its no-geometry
            // fallback calls onDismiss, so closing can never be blocked.
            closeToken += 1
        }
    }
    /// The drag-close's exit. The flying copy IS the animation, so the presentation itself must go
    /// without one — MediaDismissHost calls this with its copy still covering the same pixels.
    ///
    /// …which is what this now actually does. It used to be a bare `dismiss()`, so the cover ALSO
    /// played its own slide-out underneath the copy: invisible, because the copy covers those pixels,
    /// but it kept the presentation alive for the length of that animation — and SwiftUI drops a new
    /// cover requested while the old one is still leaving. That is why the photo was back in its bubble
    /// and still not tappable.
    private func instantDismiss() {
        imageCloseLog.info("viewer instantDismiss called for page \(current)")
        MediaPresentGate.noteDismissed()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { dismiss() }
    }

    var body: some View {
        // Split into pagerLayer/chromeLayer — the inline body blew the type-checker budget.
        ZStack {
            Color.black.ignoresSafeArea()
                .opacity(arrival.landed ? 1 : 0)   // the flight's own black is under the copy until then
            // ONLY the media hides when a drag-close begins — the flying copy replaces it 1:1. The
            // black background and the chrome stay LIVE: the coordinator fades the whole presented
            // root with the finger (the reference app's fromView.alpha scrub), so chrome melts into the chat
            // with the drag instead of vanishing on its first frame, and fades back if you cancel.
            pagerLayer
                .opacity(dismissing || !arrival.landed ? 0 : 1)
                .allowsHitTesting(arrival.landed)   // no pinch or swipe under the flying copy
            chromeLayer
        }
        .overlay {
            // The interactive drag-down close. Unconditional: the system .zoom transition this used to
            // be suppressed for is gone from every chat-media entry point.
            MediaDismissHost(
                canBegin: { arrival.landed && pageZoom <= zoomFitTolerance },
                media: {
                    // The SAME warm-cache chain the page itself renders from. `loaded` only fills from
                    // the async load, so a page drawn straight from the memory cache could report nil
                    // here — and a nil media means the drag NEVER BEGINS. That was "drag-to-close
                    // sometimes doesn't work" for photos, while video always worked (its closure never
                    // returns nil, it falls back to a snapshot).
                    let m = message
                    guard let img = loaded[current] ?? m.localImageData.flatMap(UIImage.init(data:))
                        ?? m.imageUrl.flatMap({ DiskImageCache.shared.memoryImage($0) }) else { return nil }
                    return (mediaFitRect(img.size, in: AppWindow.bounds), img)
                },
                onHideContent: { dismissing = $0 },
                // Land on the thumbnail this photo came from. Reported live by MediaRectReporter,
                // keyed by the CURRENT page's id, so paging to another photo and closing lands on
                // that one's tile rather than the one we opened with.
                targetRect: { MediaOpenRects.rect(MediaOpenRects.key(rectScope, current)) },
                targetId: { MediaOpenRects.key(rectScope, current) },
                clipRect: clipProvider,
                closeToken: closeToken,
                onDismiss: { instantDismiss() })
        }
        // BACK FROM THE BACKGROUND: re-warm the CURRENT page so the drag can still start.
        //
        // DiskImageCache drops its memory cache when the app backgrounds. The page already on screen
        // is NOT re-rendered on return, so the photo stays visible while `loaded` is empty and the
        // memory chain above now answers nil — and the media closure returning nil means the drag
        // never begins. That is "swipe down to close stops working after leaving the app".
        //
        // Deliberately does NOT touch the media closure or the gesture. It only refills `loaded`,
        // which the closure already prefers, so the drag path is byte-for-byte unchanged. `load` is
        // idempotent and checks memory then disk before any network, so this is a local read.
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active, loaded[current] == nil,
                  let m = gallery.first(where: { $0.id == current }) else { return }
            Task { await load(m) }
        }
        // Transparent presentation so the fading backdrop reveals the CONVERSATION behind.
        .presentationBackground(.clear)
        // The cover is gone for real — release a tap that arrived while it was leaving, instead of
        // making it wait out a fixed guess at how long that takes. See MediaPresentGate.
        .onDisappear {
            imageCloseLog.info("viewer cover gone (onDisappear), orphan sweep in 1s")
            MediaPresentGate.noteClosed()
            // A flying copy outlives this cover on purpose (it lands on the thumbnail after the
            // viewer is gone). If its landing never completes it is left in the window, drawn over
            // the conversation — see `sweepOrphanedFlights`.
            MediaDismissHost.scheduleOrphanSweep()
        }
        .alert("Couldn't save photo", isPresented: $saveError) {
            // The usual cause is Photos access being off: one tap to the switch.
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("OK", role: .cancel) {}
        } message: { Text("Check Photos permission and try again.") }
        .alert("Couldn't delete for everyone", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The server refused the delete. The photo is still there for both of you.")
        }
        .alert("Delete this photo?", isPresented: $confirmDelete) {
            // Same options as the message bubble's delete (user report: the photo delete offered only
            // one option). Own photo → Everyone + Me; Delete for Me hides locally via the conversation.
            if mayDeleteForEveryone {
                Button("Delete for Everyone", role: .destructive) {
                    // deleteMessage routes album pages (synthetic "<parentId>-<i>" ids) to a real
                    // album-item removal — the raw id used to target a nonexistent doc, which the
                    // server refused, so an album photo could never be deleted for everyone.
                    if let onDeleteForEveryone { onDeleteForEveryone(message); dismiss(); return }
                    guard !deletingForEveryone else { return }
                    deletingForEveryone = true
                    let m = message
                    Task {
                        // The page's own file link, so an album item is found by what it is (audit A25).
                        if await ChatService.deleteMessage(cid: cid, messageId: m.id, albumItemURL: m.videoUrl ?? m.imageUrl) {
                            await MainActor.run { dismiss() }
                        } else {
                            await MainActor.run { deletingForEveryone = false; deleteFailed = true }
                        }
                    }
                }
            }
            if inGroup {
                // No Delete for Me in a group (owner 2026-10-26).
            } else if let onDeleteForMe {
                Button("Delete for Me", role: .destructive) { onDeleteForMe(message); dismiss() }
            } else if !mayDeleteForEveryone {
                // Fallback (no repo wired): a received photo, or my own past the window, hides locally.
                Button("Delete for Me", role: .destructive) {
                    HiddenMessages.hide(message.id); dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems { ActivityView(items: items) }
        }
        // Owner 2026-11-15: the bottom-left button is Forward and opens OUR share sheet (chats, Save
        // to Photos, the round system-share button), the same sheet the video viewer opens.
        .sheet(item: $sharingToChats) { s in
            SendContactSheet(contactText: "", forwardMessages: [s.message], sourceCid: cid,
                             systemShareFile: savingLocked ? nil : s.file,
                             allowsSystemShare: !savingLocked && s.file != nil,
                             saveToPhotos: savingLocked ? nil : { save() })
        }
        // Pen flow (user spec): opens straight into DRAW mode; tapping Done there lands in the SAME full
        // image editor used for fresh photos (crop, pen, HD, filters, caption — no new flow), and Send
        // delivers the edited image with everything baked in. X backs out to this viewer.
        .fullScreenCover(item: $penEdit) { wrap in
            // selfDismissOnSend: false — the editor must NOT dismiss itself on Send: that revealed THIS
            // viewer for a few seconds ("a second image preview page") before it closed. dismiss() on the
            // viewer takes the whole stack (viewer + editor) down in one motion instead.
            ChatImageEditor(source: wrap.image,
                            onSend: { data, caption, _, viewOnce in
                                onSendEdited?(data, caption, viewOnce)
                                dismiss()   // back to the conversation, where the edited copy is sending
                            },
                            startDrawing: true,
                            selfDismissOnSend: false)
        }
        // ⛔ THIS SCREEN IS ALWAYS DARK — owner, 2026-09-02, screenshot of the share / draw / delete
        // row: "image and video controls make it always dark mode". The page is a full-bleed black
        // ground whatever the phone is set to, so in light mode the chrome came out light-on-light:
        // his pen glyph was near-black on a pale grey circle, floating on black.
        //
        // ⚠️ `\.colorScheme`, NOT `.preferredColorScheme` — the latter sets the WINDOW's style and
        // `KulanApp` already sets one outside `RootView`, where it wins. Five dead pins in the auth
        // flow are the record of that mistake. This is the subtree, which is all that is wanted.
        .environment(\.colorScheme, .dark)
    }

    // Horizontal paging between photos; each page zooms/dismisses independently. EVERY page is
    // pinned to the exact full screen size (GeometryReader) so a portrait (9:16) and a landscape
    // (16:9) photo page identically — mixed aspect ratios were paging with inconsistent geometry
    // (offset/jank at the page seam). The image aspect-fits + centers WITHIN each uniform page.
    private var pagerLayer: some View {
        GeometryReader { geo in
            // THE WINDOW LAGS THE SELECTION ON PURPOSE — see the note on `.onChange(of: current)`.
            let here = windowIndex
            TabView(selection: $current) {
                ForEach(Array(gallery.enumerated()), id: \.element.id) { pair in
                    pagerPage(pair.element, idx: pair.offset, currentIdx: here)
                        .frame(width: geo.size.width, height: geo.size.height)   // uniform page size
                        .tag(pair.element.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            // The TabView must ignore the safe area ITSELF, not just live inside a full-bleed
            // GeometryReader: a paging TabView offsets its pages down by the top safe area otherwise.
            // Every letterboxed photo hid that offset inside its own bars; a photo with the screen's
            // exact aspect (a screenshot) has no bars, so the offset showed as a black strip at the
            // top - "the image looks cut at the status bar" (user report).
            .ignoresSafeArea()
        }
        .ignoresSafeArea()
        // NOTHING HEAVY ON THE COMMIT FRAME. This is the "swipe only follows my finger halfway, then it
        // finishes by itself" report, and the cause is what used to run right here.
        //
        // A paging TabView flips `current` as you pass the midpoint, WHILE YOUR FINGER IS STILL DOWN.
        // Three things then fired on that single frame: a `pageZoom` state write that invalidated the
        // whole viewer, a prefetch, and — the expensive one — the ±1 page window shifting, which
        // destroys one ZoomImageView and builds another SYNCHRONOUSLY. A UIViewControllerRepresentable
        // being torn down and reconstructed mid-gesture is exactly what breaks an interactive
        // transition: the tracking stops and the system animates the remaining half. Hence "50%".
        //
        // So the work is moved off that frame. `windowIndex` — which decides which pages are real —
        // follows the selection only after the transition has settled, so no page is created or
        // destroyed while you are still dragging. The page you are swiping INTO is already inside the
        // old window, so it is live the whole way.
        .onChange(of: current) { _, _ in
            // Only when it actually differs: paging is gated on being at fit anyway (`canBegin`), so
            // this was almost always writing 1 over 1 and invalidating the body for nothing.
            if pageZoom != 1 { pageZoom = 1 }
            // PREFETCH IMMEDIATELY, and do NOT wait for the settle. It used to be inside the delay
            // below, which was a mistake of association: the delay exists because BUILDING A PAGE
            // mid-gesture breaks the interactive transition, and prefetching builds nothing. It
            // decrypts and decodes off the main thread. Waiting a third of a second before even
            // starting is why a fast swipe through a long gallery kept landing on a page with
            // nothing to draw (owner: All Media flashes on swipe, a chat does not — a chat opens a
            // single photo with no gallery at all, so there is nothing there to outrun).
            prefetchNeighbors()
            settleToken &+= 1
            let token = settleToken
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard token == settleToken else { return }   // superseded by a newer swipe
                windowIndex = currentIndex
                trimLoaded()   // after the settle, like the window: no state churn mid-swipe
            }
        }
        .task {
            windowIndex = currentIndex
            prefetchNeighbors()
        }
    }

    /// Position of every message id, built ONCE per gallery change instead of scanned per page.
    ///
    /// `currentIndex` and `pagerPage` both used to call `gallery.firstIndex { $0.id == ... }`, and a
    /// paging TabView evaluates every page on every body pass — so each pass cost O(pages × gallery)
    /// string comparisons, over the whole chat's photo set. That work landed squarely on the frame the
    /// swipe commits, which is where the stutter was visible.
    private var indexById: [String: Int] {
        var out: [String: Int] = [:]
        out.reserveCapacity(gallery.count)
        for (i, m) in gallery.enumerated() { out[m.id] = i }
        return out
    }
    private var currentIndex: Int { indexById[current] ?? 0 }

    @ViewBuilder private func pagerPage(_ m: Message, idx: Int, currentIdx: Int) -> some View {
        // A paging TabView materialises EVERY child up front. In a chat with dozens of photos that
        // meant dozens of ZoomImageViews — each with its own decrypt+decode task — all built before
        // the first frame could appear, which is the rest of the "opens late" delay. Only the current
        // page and its immediate neighbours get a real view; the far pages stay empty until you page
        // near them (they were never on screen anyway).
        // TWO pages either side, not one. The window deliberately LAGS the selection by 0.3s so no
        // page is built or destroyed while your finger is still down — do not undo that, it is the
        // "swipe only follows my finger halfway" fix. But with a window of ±1 the lag has a hole in
        // it: swipe once and you land on a live page, swipe again before the window has caught up and
        // the page you arrive at is still `Color.clear`. You land on nothing, and it fills in a third
        // of a second later. That is the flash, and it needs a gallery long enough to swipe through
        // quickly — which is why All Media shows it and a chat, where you usually open one photo,
        // does not (owner's report).
        //
        // Widening costs two more live pages, bounded to display size by the cache, and changes no
        // timing at all.
        //
        // AND BEYOND THE WINDOW, A STILL PICTURE RATHER THAN A BLANK. Widening was not enough on its
        // own: All Media hands this viewer the whole chat's photos, and a few quick flicks still
        // outrun a window that is deliberately a third of a second behind. What made that a FLASH
        // was `Color.clear` — landing on literally nothing. A far page now draws the same bitmap,
        // aspect-fit at the same frame, as a plain Image. It is pixel-identical to the live page, so
        // when the window catches up and the real zoom view replaces it there is nothing to see; it
        // just becomes zoomable. And it is only an Image: no scroll view, no view controller, so it
        // cannot bring back the mid-gesture teardown the lag exists to prevent.
        //
        // Bounded to a band rather than the whole gallery, because a paging TabView evaluates every
        // child on every pass and there is no point resolving a bitmap for page 30 of 33.
        let distance = abs(idx - currentIdx)
        // PIN THE PAGE TO THE WINDOW, by measurement instead of guesswork. The paging TabView has
        // been placing its page slots below the window origin (the "image is cut at the status
        // bar" and "image jumps down after opening" reports — the fly-open lands the copy centered
        // in the WINDOW, then the real page rendered lower and the photo visibly hopped). Container
        // and TabView both ignore the safe area already and the offset still survived, so stop
        // arguing with the slot: measure where this page actually sits and cancel it. On a
        // correctly placed page the measured offset is zero and this is a no-op.
        GeometryReader { pg in
            Group {
                if distance <= Self.liveWindow {
                    realPagerPage(m)
                } else if distance <= Self.stillWindow, let img = cachedImage(m) {
                    Image(uiImage: img).resizable().scaledToFit()
                } else {
                    Color.clear
                }
            }
            .frame(width: pg.size.width, height: pg.size.height)
            .offset(y: -pg.frame(in: .global).minY)
        }
    }

    /// Pages either side that get a real zoomable view.
    private static let liveWindow = 2
    /// …and how much further a still picture is drawn, so a fast swipe never lands on nothing.
    private static let stillWindow = 6

    /// The bitmap for this page WITHOUT starting any work: optimistic local bytes, then whatever the
    /// async loader has already produced, then the memory cache the grid behind this viewer filled
    /// when it drew the same photo as a tile. Same chain `realPagerPage` uses, so the still page and
    /// the live page can never disagree about which picture belongs here.
    private func cachedImage(_ m: Message) -> UIImage? {
        loaded[m.id]
            ?? m.localImageData.flatMap(UIImage.init(data:))
            ?? m.imageUrl.flatMap { DiskImageCache.shared.memoryImage($0) }
    }

    @ViewBuilder private func realPagerPage(_ m: Message) -> some View {
        // SYNCHRONOUS warm-cache fallback so the photo is on the FIRST frame. `loaded` starts empty, so
        // this used to render a spinner and only fill in after an async task — even though the bubble
        // you just tapped had already decoded the image into the memory cache. That one-frame-plus gap
        // is what read as "the image opens late".
        if let img = cachedImage(m), m.viewOnce {
            // ⛔ A ONE-TIME PHOTO IS DRAWN INSIDE THE CAPTURE SHIELD — owner, 2026-09-30: "user
            // can't take screenshot, can't record". It is left out of a screenshot and hidden
            // while the screen is recorded; what iOS does and does not promise about that is
            // written down in `CaptureProtected`. No pinch zoom here: the zoom view is a UIKit
            // scroll view of its own and a photo seen once does not need one.
            CaptureProtected {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(.easeInOut(duration: 0.25)) { chromeHidden.toggle() }
                    }
                    .ignoresSafeArea()
            }
        } else if let img = cachedImage(m) {
            // Disable Sharing › No Screenshots (owner, 2026-10-03): the same shield as a one-time
            // photo, around the zoom view so pinch still works.
            if ChatRestrictions.isOn(.noScreenshots, cid: cid) {
                // Both sides ignore the safe area: the shield hosts its content in a controller of
                // its own, which would otherwise inset the photo away from the edges.
                CaptureProtected { zoomPage(img, m).ignoresSafeArea() }.ignoresSafeArea()
            } else {
                zoomPage(img, m)
                    .transition(.opacity)
            }
        } else {
            // Not in memory yet: the same preview the bubble just showed (inline thumb, then
            // blurhash), fitted where the photo will land, with the spinner over it. `load` fades
            // the photo in over it. A one-time photo, or a chat with No Screenshots on, keeps the
            // bare spinner: the preview would sit outside the capture shield.
            ZStack {
                if !m.viewOnce, !ChatRestrictions.isOn(.noScreenshots, cid: cid),
                   let preview = m.previewImage {
                    Image(uiImage: preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ProgressView().tint(.white)
            }
            .transition(.opacity)
            .task { await load(m) }
        }
    }

    private func zoomPage(_ img: UIImage, _ m: Message) -> some View {
            // Inner UIKit dismiss-pan DISABLED here — the drag-to-close is driven at the CONTAINER level
            // so it can't fight the TabView pager (the 2-day bug). ZoomImageView keeps only pinch-zoom.
            ZoomImageView(image: img,
                          // A tap toggles the chrome at ANY zoom. The single-tap recogniser already
                          // fires while zoomed (it only waits on the double-tap to fail), so the guard
                          // that used to be here was the whole of "tapping does nothing after I zoom".
                          onSingleTap: {
                              withAnimation(.easeInOut(duration: 0.25)) { chromeHidden.toggle() }
                          },
                          onZoom: { z in
                              pageZoom = z
                              // Passing fit hides the buttons ONCE, exactly as if you had tapped them
                              // away. `!chromeHidden` is what makes it once: scrollViewDidZoom fires
                              // on every frame of a pinch, and without it every one of those frames
                              // would re-assert the hide and fight a tap you made mid-gesture.
                              if z > zoomFitTolerance && !chromeHidden {
                                  withAnimation(.easeInOut(duration: 0.25)) { chromeHidden = true }
                              }
                          },
                          zoomOutToken: zoomOutToken,
                          imageKey: m.id)   // reload on a new PHOTO, never on a new UIImage of the same one
    }

    /// One-time photo, or Disable Sharing › No Saving on this chat: no Share, no Save.
    private var savingLocked: Bool {
        message.viewOnce || ChatRestrictions.isOn(.noSaving, cid: cid)
    }

    private var chromeLayer: some View {
        VStack {
            header
            Spacer()
            // A quoted video that cannot be played here (the quote carries no clip): its poster,
            // and the way to the post, where it plays.
            if let q = quoteSource, q.posterOnly {
                openOriginalButton
                Spacer()
            }
            // Where a hidden-text quote's media came from, above the strip and the bar.
            if let q = quoteSource {
                QuoteSourceCapsule(source: q) { openQuotedPost() }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
            }
            // Album/group context: thumbnails of EVERY image in the group, current highlighted —
            // tap to jump (reference: centered strip just above the bottom bar).
            if gallery.count > 1 { thumbStrip }
            bottomBar
        }
        .opacity(chromeVisible && chromeEntered ? 1 : 0)
        .allowsHitTesting(chromeVisible && arrival.landed)   // touches from the landing on
        .animation(.easeInOut(duration: 0.25), value: chromeVisible)
        // ⛔ THE BUTTONS FADE IN, THEY DO NOT POP — owner, 2026-10-08: "the reference app's buttons
        // appear smooth, mine pop". Read from its gallery (`GalleryControllerNode.animateIn`): header
        // and footer start at alpha 0 and fade to 1 over 0.15 s, linear, as the photo opens. Ours were
        // drawn at full opacity on the first frame, and the glass buttons played their own appear
        // bounce on top of it.
        .onAppear {
            // Create Sticker is one tap away in "...": its cutout model loads now, not on that tap.
            StickerCreatorDoor.warmUp()
            guard !chromeEntered else { return }
            withAnimation(.linear(duration: 0.15)) { chromeEntered = true }
        }
    }

    // Floating Liquid Glass header: back · You/name + date · "…" menu (Go to Chat / Save Image / Delete).
    private var header: some View {
        HStack(alignment: .center) {
            glassButton("chevron.left") { closeViewer() }
            Spacer()
            VStack(spacing: 1) {
                HStack(spacing: 4) {
                    Text(senderName).font(.subheadline.weight(.semibold))
                    // Not in a channel (2026-10-29): the post is the channel's, not the admin's.
                    if !Conversation.Right.isChannel(cid) { VerifiedMark(uid: message.authorId, size: 12) }
                }
                Text(dateLine).font(.caption2)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16).padding(.vertical, 7)
            .liquidGlass(Capsule(), interactive: false)
            Spacer()
            Menu {
                // ⛔ A ONE-TIME PHOTO CANNOT BE SAVED, SHARED OR EDITED — owner, 2026-09-30: "once
                // view photo has download button ... this is big mistake". Every door out of this
                // viewer (this item, and Share, the pen and Save in `bottomBar`) is absent for one,
                // and `save()` and `share()` refuse it themselves.
                if !savingLocked {
                    if albumSiblings.count > 1 {
                        Button { saveAll() } label: {
                            Label("Save All (\(albumSiblings.count))", systemImage: "square.and.arrow.down.on.square")
                        }
                        Button { save() } label: { Label("Save This", systemImage: "square.and.arrow.down") }
                    } else {
                        Button { save() } label: { Label("Save Image", systemImage: "square.and.arrow.down") }
                    }
                    // CREATE STICKER (owner 2026-12-01, SPEC 17.7): right under Save Image, the sticker
                    // maker with this photo already loaded. Never for view-once or no-saving chats and
                    // channels (both make `savingLocked` true, so this block is not drawn).
                    if !message.viewOnce, currentImage != nil, StickerFeatures.createPhoto {
                        Button { makeSticker() } label: {
                            Label { Text("Create Sticker") } icon: { Image("ic_sticker").renderingMode(.template) }
                        }
                    }
                }
                if mayDelete {
                    Button(role: .destructive) { if !deletingForEveryone { confirmDelete = true } } label: { Label("Delete", systemImage: "trash") }
                }
            } label: {
                Image(systemName: "ellipsis").font(.title3.weight(.semibold)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44).liquidGlass(Circle(), interactive: true)
            }
        }
        .padding(.horizontal, 12).padding(.top, 4)
    }

    // Thumbnail strip (group context): small rounded thumbs of every image, the current one framed —
    // tap any to jump to it. Centered above the bottom bar (reference screenshot).
    // Split into small pieces (thumbCell / thumbImage) — the inline version blew the type-checker budget.
    private var thumbStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                // LAZY, and with no strip-wide animation — both for the swipe's sake. This was an eager
                // HStack over every photo in the chat, each thumb drawing a full-size UIImage through a
                // clipShape + strokeBorder (an offscreen pass apiece), and the `.animation(value: current)`
                // meant all of them ran a 200ms layout animation on the exact frame the page committed.
                // The per-cell animation below still animates the one thumb whose size actually changes.
                LazyHStack(spacing: 5) {
                    ForEach(gallery) { m in thumbCell(m).id(m.id) }
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)   // few thumbs → centered; many → scrolls
            }
            // THE STRIP FOLLOWS THE PAGE (owner 2026-09-30: swiping did not move the strip, and the
            // framed thumb sat half off the right edge). Centre the current thumb on open and on
            // every page change, the way the reference viewer's filmstrip tracks the swipe.
            .onAppear { proxy.scrollTo(current, anchor: .center) }
            .onChange(of: current) { _, id in
                withAnimation(.easeInOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
        }
        .frame(height: 44)
        .padding(.bottom, 8)
    }

    private func thumbCell(_ m: Message) -> some View {
        let isCurrent: Bool = m.id == current
        let side: CGFloat = isCurrent ? 38 : 32
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) { current = m.id }
        } label: {
            thumbImage(m)
                .frame(width: side, height: side)
                .clipShape(shape)
                .overlay { if isCurrent { shape.strokeBorder(Color.white, lineWidth: 1.5) } }
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.2), value: isCurrent)   // only the two thumbs that change
    }

    @ViewBuilder private func thumbImage(_ m: Message) -> some View {
        // Audit H8: the strip draws a SMALL copy of each photo, kept in `stripThumbs`. It used to
        // load every thumb's full picture into `loaded` and keep it there, so paging through a chat
        // with hundreds of photos grew memory until iOS killed the app.
        if let small = stripThumbs[m.id] {
            Image(uiImage: small).resizable().scaledToFill()
                .transition(.opacity)   // fades in over the slot's placeholder (see `loadThumb`)
        } else {
            Group {
                // Same warm-cache fallback as the pages, so the filmstrip isn't a row of grey boxes
                // on open; the small copy replaces it a moment later.
                if let img = loaded[m.id] ?? m.imageUrl.flatMap({ DiskImageCache.shared.memoryImage($0) }) {
                    Image(uiImage: img).resizable().scaledToFill()
                } else if let preview = m.previewImage {
                    // Nothing decoded yet: the message's own preview (inline thumb, then blurhash),
                    // so the slot already shows the photo's colours rather than a pale box.
                    Image(uiImage: preview).resizable().scaledToFill()
                } else {
                    Color.white.opacity(0.15)
                }
            }
            .task { await loadThumb(m) }   // strip thumbs load lazily like pages
        }
    }

    /// The filmstrip's small copy of one photo. The full picture is read from wherever it already is
    /// (or fetched by the page loader, as before) and cut down; the full one is then kept only if
    /// its page is near the one on screen.
    private func loadThumb(_ m: Message) async {
        guard stripThumbs[m.id] == nil else { return }
        var source = cachedImage(m)
        if source == nil, let u = m.imageUrl, !u.isEmpty { source = await DiskImageCache.shared.image(for: u) }
        if source == nil {
            await load(m)
            source = loaded[m.id]
        }
        guard let source, let small = await Self.stripThumb(source) else { return }
        withAnimation(.easeOut(duration: 0.15)) { stripThumbs[m.id] = small }
        if !isNearCurrent(m.id), !m.viewOnce { loaded[m.id] = nil }
    }

    /// About 3x the strip's 38pt tile on its shortest side, off the main thread.
    private static func stripThumb(_ image: UIImage) async -> UIImage? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w > 0, h > 0 else { return nil }
        let f: CGFloat = 120 / min(w, h)
        guard f < 1 else { return image }
        return await image.byPreparingThumbnail(ofSize: CGSize(width: max(1, floor(w * f)), height: max(1, floor(h * f))))
    }

    /// How far from the current page `loaded` keeps a full picture: the still window and a page of
    /// margin, so nothing the pager may draw is ever dropped.
    private static let keepWindow = stillWindow + 2

    private func isNearCurrent(_ id: String) -> Bool {
        let map = indexById
        guard let i = map[id], let c = map[current] else { return false }
        return abs(i - c) <= Self.keepWindow
    }

    /// Audit H8: `loaded` held a full decoded photo for every page ever visited and never let go.
    /// Run once a swipe has settled: pages far from the current one give theirs back (the memory
    /// cache or the disk serves them again if they come back into reach), and the strip keeps its
    /// small copies only for a stretch around it.
    private func trimLoaded() {
        let map = indexById
        guard let c = map[current] else { return }
        // A one-time photo is never let go: it cannot be fetched a second time.
        let farLoaded = loaded.keys.filter { id in
            guard let i = map[id] else { return true }
            return abs(i - c) > Self.keepWindow && !gallery[i].viewOnce
        }
        for id in farLoaded { loaded[id] = nil }
        let farThumbs = stripThumbs.keys.filter { id in map[id].map { abs($0 - c) > 60 } ?? true }
        for id in farThumbs { stripThumbs[id] = nil }
    }

    // Bottom toolbar: 48px real Liquid Glass circle buttons — Share · Pen (draw on it + re-send) ·
    // (Delete own / Save received).
    private var bottomBar: some View {
        HStack {
            // A one-time photo keeps Delete only — see the note in `header`.
            if canForward {
                barButton("arrowshape.turn.up.right") { openForward() }
            } else if !savingLocked {
                barButton("ic_link_share") { share() }   // No Forwarding on: the system sheet only
            }
            Spacer()
            // PEN (replaces Reply, user spec): opens the pen editor on THIS image; Done lands in the
            // FULL image editor (crop/pen/HD/…) — the same editor as a fresh photo — and Send delivers
            // the edited copy with every modification baked in. Hidden where no send pipeline exists.
            if onSendEdited != nil, !message.viewOnce {
                barButton("scribble.variable") {
                    // currentImage, not loaded[current] — see the note on currentImage.
                    if let img = currentImage { penEdit = PenEditWrap(image: img) }
                }
            }
            Spacer()
            if isMine && mayDelete {
                barButton("trash", tint: .red) { if !deletingForEveryone { confirmDelete = true } }
            } else if !savingLocked {
                if albumSiblings.count > 1 {
                    // ⛔ AN ALBUM ASKS WHICH (owner, 2026-10-12: "a group of images can only be saved one
                    // by one; on the down button or the dot menu show Save All / Save This"). Same
                    // glass circle as the plain button; a tap opens the two choices.
                    Menu {
                        Button { saveAll() } label: {
                            Label("Save All (\(albumSiblings.count))", systemImage: "square.and.arrow.down.on.square")
                        }
                        Button { save() } label: { Label("Save This", systemImage: "square.and.arrow.down") }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 48, height: 48)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                } else {
                    barButton("square.and.arrow.down") { save() }   // received photo → Save instead of Delete
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    // NATIVE glyph contrast (user spec): .primary adapts to the glass — black glyphs when the material
    // renders light, white when it renders dark (the hardcoded .white vanished on light glass).
    private func barButton(_ icon: String, tint: Color = .primary, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(glyph: icon)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 48, height: 48)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    /// A quoted video's poster with no clip to play: "Open original" opens the post in its channel.
    private var openOriginalButton: some View {
        Button { openQuotedPost() } label: {
            Label("Open original", systemImage: "play.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .liquidGlass(Capsule(), interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// The quoted post, from the "From" capsule or "Open original": the viewer closes (flying home
    /// as the back button does) and the chat opens the post once the close is under way.
    private func openQuotedPost() {
        guard let q = quoteSource else { return }
        closeViewer()
        q.open()
    }

    private func glassButton(_ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.title3.weight(.semibold)).foregroundStyle(.primary)
                .frame(width: 44, height: 44).liquidGlass(Circle(), interactive: true)
        }
    }

    // Pre-load the pages either side of the current one (idempotent — load() no-ops on cache hits).
    //
    // TWO either side, matching the live window. One was enough in a chat, where the photos you are
    // paging past were decoded into memory by their own bubbles moments earlier. All Media pages
    // through the whole history, most of which this device has never decoded, so a neighbour has to
    // be downloaded and decrypted — and one page of lead time is not enough to finish that before you
    // arrive, which lands you on the spinner.
    private func prefetchNeighbors() {
        guard let idx = gallery.firstIndex(where: { $0.id == current }) else { return }
        for off in [-2, -1, 1, 2] {
            let i = idx + off
            guard gallery.indices.contains(i) else { continue }
            let m = gallery[i]
            if loaded[m.id] == nil { Task { await load(m) } }
        }
    }

    // Load order: optimistic local bytes → cached decrypted → decrypt-on-demand (per page).
    private func load(_ m: Message) async {
        defer { if m.viewOnce, loaded[m.id] != nil { ViewedOnce.noteShown(m.id) } }
        if let data = m.localImageData, let ui = UIImage(data: data) { loaded[m.id] = ui; return }
        guard let u = m.imageUrl else { return }
        if let mem = DiskImageCache.shared.memoryImage(u) { loaded[m.id] = mem; return }
        // The two async arrivals fade in over the preview page (see `realPagerPage`). The memory
        // hits above are already drawn on the first frame by `cachedImage`, so they stay instant.
        if let cached = await DiskImageCache.shared.image(for: u) {
            withAnimation(.easeOut(duration: 0.2)) { loaded[m.id] = cached }
            return
        }
        // A hidden-text quote's picture (2026-11-21, `quoteSource`): the channel's own file, an https
        // link or its R2 file, stored in the clear (the quote never carries a sealed one). Fetched
        // as it is, through the server's short link for R2, and kept in the image cache.
        if quoteSource != nil, m.enc == nil {
            guard let url = try? await R2Media.fetchable(u),
                  let (data, _) = try? await MediaSession.shared.data(from: url) else { return }
            let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = UIImage(data: data) else { return nil }
                let bounded = raw.boundedForDisplay()
                return (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
            }.value
            guard let img, !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { loaded[m.id] = img }
            DiskImageCache.shared.store(img, data: data, for: u)
            return
        }
        // Not cached yet → download the ciphertext + decrypt (same path SecureImageView uses).
        // L-28: an "r2:" group or channel photo goes through a signed link first.
        if let meta = m.enc,
           let cipher = try? await MediaSession.fieldData(u, via: (cid: cid, mid: m.id)),
           let dec = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) {
            // Audit H8: decoded off the main thread and bounded to display size, like every cache
            // read, instead of a full-size bitmap per page. And kept in the image cache (never a
            // one-time photo), so a page that `trimLoaded` let go reads from disk when it comes
            // back instead of downloading again.
            let img = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = UIImage(data: dec) else { return nil }
                let bounded = raw.boundedForDisplay()
                return (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
            }.value
            withAnimation(.easeOut(duration: 0.2)) { loaded[m.id] = img }
            if let img, !m.viewOnce { DiskImageCache.shared.store(img, data: dec, for: u) }
            // A view-once photo from someone else is spent on the server now, with the picture
            // already in hand, not when this viewer closes.
            if m.viewOnce, m.authorId != AuthService.shared.uid, !Task.isCancelled {
                ViewedOnce.burnImage(cid: cid, messageId: m.id)
            }
        }
    }

    /// The photo currently on screen, resolved EXACTLY the way `realPagerPage` resolves it.
    ///
    /// `loaded` is filled only by the async `load(_:)` path, and that path runs only when the page
    /// has nothing to draw. A photo already in the memory cache — the normal case, because the
    /// bubble you just tapped decoded it — renders straight from that cache and never lands in
    /// `loaded`. So Share, Pen and Save all read nil on a photo that is plainly on screen and did
    /// nothing at all (owner report; Delete kept working because it needs no image).
    private var currentImage: UIImage? {
        guard let m = gallery.first(where: { $0.id == current }) else { return loaded[current] }
        return cachedImage(m)   // one chain, so "on screen" and "what Share gets" cannot drift apart
    }

    private func share() {
        guard !savingLocked, let image = currentImage else { return }
        shareItems = [image]
    }

    /// The photo on screen into the sticker maker's editor (origin "chat"); the viewer stays under it.
    private func makeSticker() {
        guard !savingLocked, !currentMessage.viewOnce, let image = currentImage else { return }
        StickerCreatorDoor.makeFromPhoto(image)
    }

    /// The page on screen, for Forward (an album page carries its own picture and key).
    private var currentMessage: Message { gallery.first(where: { $0.id == current }) ?? message }

    /// What Forward sends for the page on screen: the page itself, or for an album page the real
    /// album message it came from (nil when that cannot be found: a synthetic page id is not on the
    /// server, and forwarding it failed with "Couldn't forward some messages").
    private var forwardTarget: Message? {
        let m = currentMessage
        guard let parent = Self.albumParent(m.id) else { return m }
        return albumMessage?(parent)
    }

    /// Forward rules, as the video viewer: sent, not deleted, not one-time, No Forwarding off.
    private var canForward: Bool {
        // A quoted post's page is no message to forward (`quoteSource`): the system share only.
        guard quoteSource == nil, let m = forwardTarget else { return false }
        return m.sendState == nil && !m.deleted && !m.viewOnce && !message.viewOnce
            && !ChatRestrictions.isOn(.noForwarding, cid: cid)
    }

    /// Opens the share sheet; the picture goes to a temp JPEG so the round system-share button has
    /// a file to hand over (nil while the photo is still loading: the chats grid still works).
    private func openForward() {
        var file: URL?
        if !savingLocked, let img = currentImage, let jpg = img.jpegData(compressionQuality: 0.95) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Fariin-\(UUID().uuidString.prefix(8)).jpg")
            if (try? jpg.write(to: url, options: .atomic)) != nil { file = url }
        }
        guard let target = forwardTarget else { return }
        sharingToChats = ForwardShare(message: target, file: file)
    }

    /// The album a page belongs to: album pages carry synthetic "<parentId>-<index>" ids, parsed the
    /// way `ChatService.deleteMessage` parses them (a pending UUID's tail is never all digits).
    private static func albumParent(_ id: String) -> String? {
        guard let dash = id.firstIndex(of: "-"), Int(id[id.index(after: dash)...]) != nil else { return nil }
        return String(id[..<dash])
    }

    /// Every page of the album the shown photo came from, in order. Empty when it is not an album.
    private var albumSiblings: [Message] {
        guard let parent = Self.albumParent(current) else { return [] }
        return gallery.filter { Self.albumParent($0.id) == parent }
    }

    /// Save every photo of the album in one go, one Photos change for all of them.
    private func saveAll() {
        guard !savingLocked else { return }
        let pages = albumSiblings
        Task {
            // Audit L23: each photo's original bytes where this phone has them, the picture on
            // screen otherwise (the old behaviour).
            // In album order: each entry is the original bytes or, failing that, the picture.
            var items: [(original: Data?, image: UIImage?)] = []
            for m in pages {
                if let d = await Self.originalBytes(m) { items.append((d, nil)); continue }
                if let img = await MainActor.run(body: { loaded[m.id] ?? cachedImage(m) }) {
                    items.append((nil, img)); continue
                }
                await load(m)
                if let img = await MainActor.run(body: { loaded[m.id] }) { items.append((nil, img)) }
            }
            let found = items.count
            guard found > 0 else { await MainActor.run { saveError = true }; return }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { await MainActor.run { saveError = true }; return }
            do {
                let toSave = items
                try await PHPhotoLibrary.shared().performChanges {
                    for item in toSave {
                        if let d = item.original {
                            PHAssetCreationRequest.forAsset().addResource(with: .photo, data: d, options: nil)
                        } else if let img = item.image {
                            PHAssetChangeRequest.creationRequestForAsset(from: img)
                        }
                    }
                }
                await MainActor.run {
                    // A page that could not be decrypted is reported, not skipped silently.
                    if found < pages.count { saveError = true } else { withAnimation { saved = true } }
                    UINotificationFeedbackGenerator().notificationOccurred(found < pages.count ? .warning : .success)
                }
            } catch { await MainActor.run { saveError = true } }
        }
    }

    /// Audit L23: the photo exactly as it arrived (the sender's file, decrypted), for Save to
    /// Photos. The bytes kept at send for my own photo, else the image cache's stored copy, which
    /// holds the original file rather than the display-bounded picture. nil when neither is on this
    /// phone, or the bytes are not an image Photos can take.
    private static func originalBytes(_ m: Message) async -> Data? {
        if let d = m.localImageData, isImageData(d) { return d }
        guard let u = m.imageUrl, !u.isEmpty, let d = await DiskImageCache.shared.rawData(for: u),
              isImageData(d) else { return nil }
        return d
    }

    private static func isImageData(_ d: Data) -> Bool {
        guard !d.isEmpty, let src = CGImageSourceCreateWithData(d as CFData, nil) else { return false }
        return CGImageSourceGetType(src) != nil && CGImageSourceGetCount(src) > 0
    }

    private func save() {
        guard !savingLocked else { return }
        Task {
            let shown = gallery.first(where: { $0.id == current })
            // Audit L23: the photo as it arrived, not the display copy (bounded to 2048 px and
            // re-encoded by Photos). nil falls back to the picture on screen, as before.
            var found: Data?
            if let shown { found = await Self.originalBytes(shown) }
            let original = found
            var resolved = currentImage
            // Last resort: a page still decrypting has neither, so fetch it before giving up rather
            // than reporting a failure the user can see is wrong.
            if original == nil, resolved == nil, let m = shown {
                await load(m)
                resolved = loaded[current]
            }
            guard original != nil || resolved != nil else { await MainActor.run { saveError = true }; return }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { await MainActor.run { saveError = true }; return }
            do {
                let image = resolved
                try await PHPhotoLibrary.shared().performChanges {
                    if let original {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, data: original, options: nil)
                    } else if let image {
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }
                }
                await MainActor.run {
                    withAnimation { saved = true }
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } catch { await MainActor.run { saveError = true } }
        }
    }
}

// Host VC that drives ZoomableMediaView (pinch/double-tap zoom for one page).
// DELETED HERE: the per-page drag-down-to-dismiss pan (`allowsDismissPan` + `handleDismiss`, a
// YBImageBrowser-derived interaction with its own thresholds and spring). Every caller disabled it —
// the drag-to-close is driven at the CONTAINER level by MediaDismissHost so it can never fight the
// TabView pager — so it was a third, unreachable dismiss implementation with different numbers.
struct ZoomImageView: UIViewControllerRepresentable {
    let image: UIImage
    var onSingleTap: () -> Void = {}
    var onZoom: (CGFloat) -> Void = { _ in }   // reports live zoom scale so the container can gate drag-dismiss
    var cornerRadius: CGFloat = 0       // >0 rounds the IMAGE itself (tall media), scaled to stay visually constant
    // false in the single-image EDITOR: the zoomed photo may overflow its letterboxed canvas and cover
    // the full screen (the chrome floats over it) — the same unclipped growth as the video editor's
    // scaleEffect zoom, so at full zoom there are no top/bottom borders. Viewers keep the default clip.
    var clipsZoomOverflow: Bool = true
    // Bumped by the container to ask this page to zoom back to fit. the reference app zooms out BEFORE it starts a
    // dismiss, with the comment "Swapping mediaView for presentationView will be perceptible if we're not
    // zoomed out all the way" - closing a zoomed photo otherwise swaps a zoomed view for an unzoomed
    // transition and the swap is visible as a jump. A counter rather than a Bool so repeated requests
    // still fire, and so the value can never get stuck on.
    var zoomOutToken: Int = 0
    /// Identity of the PHOTO, not of the UIImage object. Given one, a reload happens only when this
    /// changes — see updateUIViewController for why that matters.
    var imageKey: String? = nil
    /// Lets the owner ask where the photo is on screen right now, zoom included (attach editor's X).
    var probe: ZoomRectProbe? = nil

    func makeUIViewController(context: Context) -> ZoomImageController {
        let vc = ZoomImageController()
        probe?.controller = vc
        vc.image = image
        vc.onSingleTap = onSingleTap
        vc.onZoom = onZoom
        vc.mediaCornerRadius = cornerRadius
        vc.clipsZoomOverflow = clipsZoomOverflow
        context.coordinator.lastZoomOutToken = zoomOutToken
        return vc
    }

    final class Coordinator {
        var lastZoomOutToken = 0
        var lastImageKey: String?
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func updateUIViewController(_ uiViewController: ZoomImageController, context: Context) {
        if zoomOutToken != context.coordinator.lastZoomOutToken {
            context.coordinator.lastZoomOutToken = zoomOutToken
            uiViewController.zoomOutToFit(animated: true)
        }
        // RELOAD ON A NEW PHOTO, NOT ON A NEW OBJECT — this is the flash when arriving at the next
        // image (user 2026-07-29). The test used to be `!==`, pure object identity, and the same photo
        // arrives as a DIFFERENT UIImage all the time: a page rendered from `localImageData` builds one
        // on every body pass, and the settled prefetch drops its own copy into `loaded` a moment after
        // a swipe lands. Each of those looked like a change, so the controller tore the image view down
        // and rebuilt it — on the page you had just swiped to, which is exactly when you see it.
        //
        // The key is the photo's id plus its pixel size, so re-resolving the same picture is free while
        // a genuinely better decode still reloads.
        let key = imageKey.map { "\($0)|\(Int(image.size.width))x\(Int(image.size.height))" }
        let changed = key.map { $0 != context.coordinator.lastImageKey } ?? (uiViewController.image !== image)
        if changed {
            context.coordinator.lastImageKey = key
            uiViewController.image = image
            uiViewController.reloadImage()
        }
        uiViewController.setCornerRadius(cornerRadius)
    }
}

/// A handle on a `ZoomImageView`'s controller, held by its owner (see `ZoomImageView.probe`).
final class ZoomRectProbe {
    weak var controller: ZoomImageController?
    /// Set by the attach editor's X: this close may start zoomed in, from `imageWindowRect`.
    var buttonClose = false
    func imageWindowRect() -> CGRect? { controller?.imageWindowRect() }
}

final class ZoomImageController: UIViewController, UIScrollViewDelegate {
    var image: UIImage!
    var onSingleTap: (() -> Void)?
    var onZoom: ((CGFloat) -> Void)?
    var clipsZoomOverflow = true   // editor sets false → zoom grows past the canvas like the video editor

    private var scrollView: ZoomableMediaView!
    private var imageView: UIImageView!
    var mediaCornerRadius: CGFloat = 0
    /// Last ratio handed to `onZoom`, so a layout pass that changed nothing writes no SwiftUI state.
    private var lastReportedZoom: CGFloat = 1

    func setCornerRadius(_ r: CGFloat) {
        guard r != mediaCornerRadius else { return }
        mediaCornerRadius = r
        scrollView?.mediaCornerRadius = r
        scrollView?.updateZoomScaleForLayout()
    }

    // Editor swaps the image (filter/crop applied) — refresh in place, keeping the zoom view.
    /// Return this page to fit. the reference app zooms out BEFORE dismissing - swapping a zoomed live view for an
    /// unzoomed transition copy is visible as a jump, which their own source calls "perceptible".
    /// The photo's frame in window coordinates as drawn now: zoomed and panned, it is bigger than
    /// the screen and offset, which is exactly where a close copy has to lift off from.
    func imageWindowRect() -> CGRect? {
        guard let imageView, imageView.window != nil else { return nil }
        return imageView.convert(imageView.bounds, to: nil)
    }

    func zoomOutToFit(animated: Bool) {
        guard let sv = scrollView, sv.zoomScale != sv.minimumZoomScale else { return }
        sv.setZoomScale(sv.minimumZoomScale, animated: animated)
    }

    func reloadImage() {
        guard let imageView else { return }
        imageView.image = image
        imageView.sizeToFit()
        scrollView?.updateZoomScaleForLayout()
        // A swapped image starts at FIT. The zoom RANGE is recomputed above, but the old absolute
        // zoomScale survived the swap — when a pen bake had changed the image's pixel size, the stale
        // scale no longer meant "fit", so finishing a crop landed visibly zoomed in (user report).
        // setZoomScale fires scrollViewDidZoom → re-centers + reports onZoom, same as a manual zoom-out.
        if let sv = scrollView, sv.zoomScale != sv.minimumZoomScale {
            sv.setZoomScale(sv.minimumZoomScale, animated: false)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        imageView.clipsToBounds = true
        imageView.layer.allowsEdgeAntialiasing = true
        imageView.layer.minificationFilter = .trilinear
        imageView.layer.magnificationFilter = .trilinear

        scrollView = ZoomableMediaView(mediaView: imageView, onSingleTap: { [weak self] in self?.onSingleTap?() })
        scrollView.mediaCornerRadius = mediaCornerRadius
        scrollView.clipsToBounds = clipsZoomOverflow   // editor: overflow the canvas while zooming (video parity)
        scrollView.delegate = self
        view.addSubview(scrollView)
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]

    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scrollView.frame = view.bounds
        scrollView.updateZoomScaleForLayout()
        // HEAL STALE ZOOM REPORTS. scrollViewDidZoom only fires on CHANGES, so a ratio computed against
        // a not-yet-final minimumZoomScale can stick — the container then believes the page is zoomed
        // while the screen shows it at fit, which silently blocked BOTH the drag-to-close (canBegin)
        // and the back arrow (its zoom-out-first loop waited for a callback that could never come).
        // Re-report the true ratio after every layout; async so the SwiftUI state write never lands
        // mid-layout.
        //
        // ONLY WHEN IT CHANGED. A same-value write is NOT free: `onZoom` sets SwiftUI @State, and this
        // runs on every layout pass of every live page, so an unconditional write re-invalidated the
        // viewer's body over and over during a swipe — which rebuilt the pager, which laid out again.
        // That loop is what turned the paging animation's one busy frame into sustained stutter.
        let ratio = scrollView.zoomScale / max(scrollView.minimumZoomScale, 0.0001)
        guard abs(ratio - lastReportedZoom) > 0.001 else { return }
        lastReportedZoom = ratio
        DispatchQueue.main.async { [weak self] in self?.onZoom?(ratio) }
    }

    // MARK: UIScrollViewDelegate
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        (scrollView as? ZoomableMediaView)?.updateZoomScaleForLayout()
        view.layoutIfNeeded()
        lastReportedZoom = scrollView.zoomScale / scrollView.minimumZoomScale
        onZoom?(lastReportedZoom)   // 1.0 == fit (not zoomed)
    }

}

// Zoomable media view backed by a UIScrollView. min zoom = fit, max = fit*8, double-tap to 2x at the
// tap point, constraint-based centering, safe-area change resets zoom.
final class ZoomableMediaView: UIScrollView {
    private let mediaView: UIView
    private let singleTapBlock: () -> Void
    private var topC: NSLayoutConstraint!
    private var bottomC: NSLayoutConstraint!
    private var leadingC: NSLayoutConstraint!
    private var trailingC: NSLayoutConstraint!
    private var lastSafeAreaSize: CGSize = .zero
    var mediaCornerRadius: CGFloat = 0   // rounds the mediaView; kept visually constant (divided by minScale)

    init(mediaView: UIView, onSingleTap: @escaping () -> Void = {}) {
        self.mediaView = mediaView
        self.singleTapBlock = onSingleTap
        super.init(frame: .zero)
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear

        addSubview(mediaView)
        mediaView.translatesAutoresizingMaskIntoConstraints = false
        leadingC = mediaView.leadingAnchor.constraint(equalTo: leadingAnchor)
        topC = mediaView.topAnchor.constraint(equalTo: topAnchor)
        trailingC = mediaView.trailingAnchor.constraint(equalTo: trailingAnchor)
        bottomC = mediaView.bottomAnchor.constraint(equalTo: bottomAnchor)
        NSLayoutConstraint.activate([leadingC, topC, trailingC, bottomC])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.require(toFail: doubleTap)
        addGestureRecognizer(singleTap)
    }
    required init?(coder: NSCoder) { fatalError("Not implemented") }

    @objc private func handleDoubleTap(_ g: UIGestureRecognizer) {
        guard zoomScale == minimumZoomScale else { zoomOut(animated: true); return }
        let doubleTapZoomScale: CGFloat = 2
        let zoomWidth = bounds.width / doubleTapZoomScale
        let zoomHeight = bounds.height / doubleTapZoomScale
        let tap = g.location(in: self)
        let zoomX = max(0, tap.x - zoomWidth / doubleTapZoomScale)
        let zoomY = max(0, tap.y - zoomHeight / doubleTapZoomScale)
        let rect = CGRect(x: zoomX, y: zoomY, width: zoomWidth, height: zoomHeight)
        zoom(to: mediaView.convert(rect, from: self), animated: true)
    }
    @objc private func handleSingleTap() { singleTapBlock() }

    func updateZoomScaleForLayout() {
        let svSize = bounds.size
        let mediaSize: CGSize
        let intrinsic = mediaView.intrinsicContentSize
        if intrinsic.width > 0, intrinsic.height > 0 {
            mediaSize = intrinsic
        } else if let iv = mediaView as? UIImageView, let img = iv.image, img.size.width > 0, img.size.height > 0 {
            mediaSize = img.size
        } else {
            mediaSize = svSize
        }

        let mvSize = mediaView.frame.size
        let yOffset = max(0, (bounds.height - mvSize.height) / 2)
        let xOffset = max(0, (bounds.width - mvSize.width) / 2)
        topC.constant = yOffset
        bottomC.constant = yOffset
        leadingC.constant = xOffset
        trailingC.constant = -xOffset

        let scaleWidth = svSize.width / mediaSize.width
        let scaleHeight = svSize.height / mediaSize.height
        let minScale = min(scaleWidth, scaleHeight)
        let maxScale = minScale * 8
        minimumZoomScale = minScale
        maximumZoomScale = maxScale
        // Round the media itself. The mediaView is at its FULL pixel size (the scroll view scales it by
        // zoomScale), so to show a constant ~cornerRadius pt at the fitted (min) zoom, the layer radius
        // must be divided by minScale. Corners grow when zoomed in — but they're off-screen by then.
        if mediaCornerRadius > 0, minScale > 0 {
            mediaView.layer.cornerRadius = mediaCornerRadius / minScale
            mediaView.layer.masksToBounds = true
        } else {
            mediaView.layer.cornerRadius = 0
        }
        if zoomScale < minScale { zoomScale = minScale }
        else if zoomScale > maxScale { zoomScale = maxScale }

        let safe = safeAreaLayoutGuide.layoutFrame.size
        if abs(safe.width - lastSafeAreaSize.width) > 0.001 || abs(safe.height - lastSafeAreaSize.height) > 0.001 {
            zoomScale = minimumZoomScale
        }
        lastSafeAreaSize = safe
    }

    func zoomOut(animated: Bool) {
        guard zoomScale != minimumZoomScale else { return }
        setZoomScale(minimumZoomScale, animated: animated)
    }
}

// MARK: - View-once photo page

/// ⛔ A VIEW-ONCE PHOTO HAS ITS OWN SCREEN, NOT THE GALLERY VIEWER, owner, 2026-11-07, with the
/// reference app beside ours. The gallery viewer brought its drag-down close (whose flying copy of
/// the photo is drawn OUTSIDE the capture shield), a header, a "..." menu and a bottom bar. Here:
/// black, the photo, and an X. Inside, the person may do anything except capture it: pinch to zoom,
/// pan, double tap (owner, same day). It stays until X; there is no swipe close and no timer.
/// Leaving the app closes it too, and every way out spends it (ThreadView's cover marks it on
/// dismiss; the server burn runs here, the moment the picture is in hand).
///
/// The photo is the ONLY thing inside `CaptureProtected`; the X and the recording notice sit
/// outside it on purpose, because the shield hides its whole content while a recording runs and
/// the way out must not be hidden with it.
struct ViewOncePhotoPage: View {
    let message: Message
    let cid: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var image: UIImage?
    @State private var failed = false
    /// True while the screen is being recorded or mirrored (the shield hides the photo then).
    @State private var capturing = UIScreen.main.isCaptured
    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CaptureProtected { photo }.ignoresSafeArea()
            if image == nil && !failed && !capturing {
                ProgressView().tint(.white)
            }
            if failed {
                Text("Could not load this photo.")
                    .font(.system(size: 15)).foregroundStyle(.white.opacity(0.75))
            }
            if capturing {
                VStack(spacing: 10) {
                    Image(systemName: "record.circle")
                        .font(.system(size: 40, weight: .light)).foregroundStyle(.white.opacity(0.9))
                    Text("Screen recording is on")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    Text("Stop recording or sharing your screen to see this photo.")
                        .font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 40)
            }
            VStack(spacing: 0) {
                HStack {
                    Button { close() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.12), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close")
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.top, 4)
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            capturing = UIScreen.main.isCaptured
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { close() } }
        .task { await load() }
        .onDisappear {
            image = nil
            MediaPresentGate.noteClosed()
        }
    }

    @ViewBuilder private var photo: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .scaleEffect(scale)
                .offset(offset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(SimultaneousGesture(magnify, pan))
                .onTapGesture(count: 2) {
                    withAnimation(.easeInOut(duration: 0.25)) {
                        if scale > 1.01 { resetZoom() } else { scale = 2.5; baseScale = 2.5 }
                    }
                }
                .ignoresSafeArea()
        } else {
            Color.clear
        }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { v in scale = min(5, max(1, baseScale * v.magnification)) }
            .onEnded { _ in
                baseScale = scale
                if scale <= 1.01 { withAnimation(.easeInOut(duration: 0.2)) { resetZoom() } }
            }
    }

    private var pan: some Gesture {
        DragGesture()
            .onChanged { v in
                guard scale > 1.01 else { return }   // at fit there is nothing to pan, and no close
                offset = CGSize(width: baseOffset.width + v.translation.width,
                                height: baseOffset.height + v.translation.height)
            }
            .onEnded { _ in baseOffset = offset }
    }

    private func resetZoom() {
        scale = 1; baseScale = 1; offset = .zero; baseOffset = .zero
    }

    private func close() {
        MediaPresentGate.noteDismissed()
        dismiss()
    }

    /// Local bytes (my own, still sending), then the caches, then download and decrypt: the same
    /// chain the gallery viewer's `load` walks. `noteShown` is what tells the cover's dismiss that
    /// the photo really was seen; a page closed before this point spends nothing.
    private func load() async {
        let m = message
        var img = m.localImageData.flatMap(UIImage.init(data:))
        if img == nil, let u = m.imageUrl {
            img = DiskImageCache.shared.memoryImage(u)
            if img == nil { img = await DiskImageCache.shared.image(for: u) }
            // L-22: a group view-once photo on R2 goes through a signed link first.
            if img == nil, let meta = m.enc,
               let cipher = try? await MediaSession.fieldData(u, via: (cid: cid, mid: m.id)),
               let dec = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) {
                img = UIImage(data: dec)
            }
        }
        guard let img, !Task.isCancelled else {
            if !Task.isCancelled { failed = true }
            return
        }
        image = img
        ViewedOnce.noteShown(m.id)
        // The server burn as the picture lands (owner, 2026-09-30), not when the page closes. The
        // function refuses the author and groups.
        if m.authorId != AuthService.shared.uid {
            ViewedOnce.burnImage(cid: cid, messageId: m.id)
        }
    }
}

// MARK: - View-once video page

/// ⛔ A VIEW-ONCE VIDEO GETS THE VIEW-ONCE PHOTO'S SCREEN (owner 2026-11-29): black, the clip, an X.
/// No gallery, no menu, no save, no picture in picture, no swipe close. The clip plays inside
/// `CaptureProtected` (recording hides it, as for the photo); a tap pauses or plays, and it may be
/// watched again while the page is up. Every way out spends it: ThreadView's cover marks it on
/// dismiss and drops the clear copy from `VideoCache`. A page closed before the clip was ready
/// spends nothing (`ViewedOnce.noteShown` is only called once the player has the file).
struct ViewOnceVideoPage: View {
    let message: Message
    let cid: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase

    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var paused = false
    @State private var progress: Double = 0
    @State private var capturing = UIScreen.main.isCaptured
    @State private var endToken: NSObjectProtocol?
    /// The url this page started downloading (nil = the clip was already here, or my own send).
    @State private var fetching: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CaptureProtected {
                ViewOncePlayerLayer(player: player)
                    .contentShape(Rectangle())
                    .onTapGesture { togglePlay() }
            }
            .ignoresSafeArea()
            if player == nil && !failed && !capturing {
                VStack(spacing: 10) {
                    ProgressView().tint(.white)
                    if progress > 0 {
                        Text("\(Int(progress * 100))%")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }
            if paused && player != nil && !capturing {
                Image(systemName: "play.fill")
                    .font(.system(size: 26, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 64, height: 64)
                    .background(.black.opacity(0.45), in: Circle())
                    .allowsHitTesting(false)
            }
            if failed {
                Text("Could not load this video.")
                    .font(.system(size: 15)).foregroundStyle(.white.opacity(0.75))
            }
            if capturing {
                VStack(spacing: 10) {
                    Image(systemName: "record.circle")
                        .font(.system(size: 40, weight: .light)).foregroundStyle(.white.opacity(0.9))
                    Text("Screen recording is on")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                    Text("Stop recording or sharing your screen to see this video.")
                        .font(.system(size: 14)).foregroundStyle(.white.opacity(0.7))
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 40)
            }
            VStack(spacing: 0) {
                HStack {
                    Button { close() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white)
                            .frame(width: 36, height: 36)
                            .background(.white.opacity(0.12), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close")
                    Spacer()
                }
                .padding(.horizontal, 12).padding(.top, 4)
                Spacer()
            }
        }
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
        .onReceive(NotificationCenter.default.publisher(for: UIScreen.capturedDidChangeNotification)) { _ in
            capturing = UIScreen.main.isCaptured
            if capturing { player?.pause(); paused = true }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { close() } }
        .task { await load() }
        .onDisappear {
            player?.pause()
            if let endToken { NotificationCenter.default.removeObserver(endToken) }
            endToken = nil
            player = nil
            // Closed before the clip loaded: stop this page's download and drop any clear copy it
            // left (the load below also drops one that lands after the close).
            if let s = fetching, !ViewedOnce.wasShown(message.id) {
                MediaDownloads.shared.cancel(s)
                VideoCache.remove(message.id)
            }
            fetching = nil
            MediaPresentGate.noteClosed()
        }
    }

    private func togglePlay() {
        guard let player, !capturing else { return }
        if paused {
            // At the end: from the start again (watching again is allowed while the page is up).
            if let item = player.currentItem, item.duration.isNumeric,
               player.currentTime() >= item.duration - CMTime(seconds: 0.1, preferredTimescale: 600) {
                player.seek(to: .zero)
            }
            player.play()
        } else {
            player.pause()
        }
        paused.toggle()
    }

    private func close() {
        player?.pause()
        MediaPresentGate.noteDismissed()
        dismiss()
    }

    /// My own clip still sending, the clear copy already here, or the shared download (the same job
    /// the bubble and the player use), then the player on the local file. A sealed clip needs every
    /// byte before it opens (one MAC over the whole file), so nothing streams here.
    @MainActor private func load() async {
        let m = message
        // Through bindings: the callbacks outlive this call (the rule SecureImageView follows).
        let prog = $progress, pausedNow = $paused
        var local: URL? = m.localMediaURL.flatMap {
            FileManager.default.fileExists(atPath: $0) ? URL(fileURLWithPath: $0) : nil
        }
        if local == nil { local = VideoCache.url(for: m.id) }
        if local == nil, let s = m.videoUrl, !s.isEmpty, m.enc != nil, !DeadMedia.contains(m.id) {
            let watch = MediaDownloads.shared.observe(s) { state in
                if let f = state.fraction { prog.wrappedValue = f }
            }
            fetching = s
            _ = await MediaDownloads.shared.download(
                s, priority: .user,
                finish: MediaFetch.videoFinisher(url: s, enc: m.enc, cid: cid,
                                                 messageId: m.id, authorId: m.authorId))
            MediaDownloads.shared.stopObserving(s, watch)
            // The page closed while the bytes came: a clear copy nobody will watch stays off disk.
            if Task.isCancelled { VideoCache.remove(m.id); return }
            local = VideoCache.url(for: m.id)
        }
        guard let local, !Task.isCancelled else {
            if !Task.isCancelled { failed = true }
            return
        }
        let p = AVPlayer(url: local)
        p.actionAtItemEnd = .pause
        endToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: p.currentItem, queue: .main) { _ in
            Task { @MainActor in pausedNow.wrappedValue = true }
        }
        player = p
        ViewedOnce.noteShown(m.id)
        // Spent now, not only on close: an app killed with the page up still counts it viewed,
        // and the launch sweep (`ViewedOnce.sweepClearCopies`) clears its copy.
        if m.authorId != AuthService.shared.uid { ViewedOnce.mark(m.id) }
        // The server burn as the clip opens, as for the photo. Today's server function burns only
        // view-once IMAGES and answers a video with ok: false (harmless); its video branch is a
        // server change (fariin-plans/to-android/2026-11-29-view-once-video.md).
        if m.authorId != AuthService.shared.uid {
            ViewedOnce.burnImage(cid: cid, messageId: m.id)
        }
        // One thing plays at a time, and with sound: the voice note on the floating bar stops, and
        // the session goes to .playback (off the main thread, as VideoPlayerScreen does) so the
        // silent switch or a session left at .ambient does not mute the one viewing this clip gets.
        // This runs before the recording check: a page opened while recording is on starts paused,
        // and the tap that plays it after recording stops needs the same session.
        if capturing { paused = true }
        VoiceNotePlayer.shared.pause()
        await Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback { try? session.setCategory(.playback) }
            try? session.setActive(true)
        }.value
        // Still open, still this clip, and nobody paused it or started recording meanwhile.
        guard !Task.isCancelled, player === p, !paused, !capturing else { return }
        p.play()
    }
}

/// An AVPlayerLayer as a view, aspect-fit, for the view-once page (inside the capture shield).
private struct ViewOncePlayerLayer: UIViewRepresentable {
    let player: AVPlayer?
    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }
    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.backgroundColor = .clear
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
    }
}

/// Where a hidden-text quote's media came from (owner 2026-11-21): the channel the photo viewer and
/// the video player name on their "From" capsule. `open` takes the reader to the post; the viewer
/// starts its own close first, and the chat waits for it before opening anything.
struct QuoteViewerSource {
    var name: String
    var photoUrl: String?
    var verified: Bool
    /// A quoted video with no clip in the quote: its poster shows, with "Open original".
    var posterOnly = false
    var open: () -> Void
}

/// "From <Channel>" with the channel's squircle photo and its seal, in a glass capsule, above the
/// viewer's thumbnails and bottom bar. A tap opens the quoted post.
struct QuoteSourceCapsule: View {
    let source: QuoteViewerSource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                AvatarView(name: source.name, photoUrl: source.photoUrl, size: 24)
                    .avatarSquircle(true)
                Text("From")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(source.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                if source.verified {
                    Image(uiImage: VerifiedMark.badge(size: 14 * VerifiedMark.scale, blue: VerifiedMark.blue,
                                                      weight: VerifiedMark.weight))
                        .frame(width: 14, height: 14)
                }
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 6)
            .padding(.trailing, 14)
            .frame(height: 36)
            .liquidGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("From \(source.name). Open the post")
    }
}

/// What the photo viewer's Forward sheet carries: the page's message and, when the picture is on
/// this phone, a temp JPEG for the system share button.
private struct ForwardShare: Identifiable {
    let id = UUID()
    let message: Message
    let file: URL?
}
