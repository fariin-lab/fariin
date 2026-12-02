import SwiftUI
import AVFoundation
import AVKit   // Picture in Picture (owner 2026-11-28)
import FirebaseStorage
import Photos   // 2026-09-24 decision D16: Save to Photos

// Full-screen player for an E2EE video message — the delivery half of the mailman model:
// play from the device copy if we have one; otherwise download the ciphertext, decrypt,
// KEEP it on this device (VideoCache), and then delete the server object (1:1 chats) so
// our storage never holds delivered videos. Groups skip the delete (other members still
// need it) — the 30-day storage sweep collects those.
//
// The player itself is a custom media-viewer style (not AVKit): a plain AVPlayer layer with the
// reference app's chrome (2026-09-26, its source read with his screenshot beside it): a glass title
// capsule between two round glass buttons at the top; at the bottom a 44pt glass capsule holding
// the elapsed time, a knobless track and the remaining time, and under it three 44pt round glass
// buttons, share / play-pause / forward. A tap on the video shows or hides all of it; nothing hides
// on a timer. A 92pt round play button sits mid-screen only while the clip is paused with the
// chrome away, so there is always a way back to playing.
struct VideoPlayerScreen: View {
    let message: Message
    let cid: String
    // The visible viewport of the screen the video came from (window coords) — the drag-close's landing
    // is clipped through it, same as the image viewer. Nil = no clipping (gallery/profile).
    var clipProvider: () -> CGRect? = { nil }
    // Which screen's tile registry to land on — ids are shared across screens, scopes are not.
    var rectScope: MediaOpenRects.Scope = .chat
    // 2026-09-24 decision D16: Share / Save / Forward / Delete, like the photo viewer. Delete-for-me
    // is wired by the conversation (same meaning as ImageViewerView.onDeleteForMe); nil elsewhere,
    // where a received video falls back to the plain local hide, exactly as the photo viewer does.
    var onDeleteForMe: ((Message) -> Void)? = nil
    /// A hidden-text quote's video (owner 2026-11-21): the clip is the quoted post's, so the channel
    /// is named on a "From" capsule that opens the post, and there is no Delete or Forward (the page
    /// is no message of its own). `cid` is then the channel's, whose clear file this plays.
    var quoteSource: QuoteViewerSource? = nil
    /// The chat opens this viewer as its poster starts flying (`ThreadView.openVideo`): until the
    /// poster lands only the controls show (fading in over it, as the reference gallery's bars do);
    /// the black, the picture and the sound wait for the landing. Everywhere else it opens landed.
    @ObservedObject var arrival = EditorArrival(landed: true)
    /// The PiP close's UIKit fallback (`closeForPiP`) took the screen down behind SwiftUI's back:
    /// the presenter sets its cover item to nil here, or the same clip could not open again.
    var onForcedClose: (() -> Void)? = nil
    @State private var shareItems: [Any]?
    @State private var saveError = false
    /// Save was pressed before the clip was on this phone: the alert says so, not "permission".
    @State private var saveStillArriving = false
    private var saveAlertTitle: String { saveStillArriving ? "Video not saved" : "Couldn't save video" }
    private var saveAlertMessage: String {
        saveStillArriving ? "The video is still downloading. Save it once it has finished."
                          : "Check Photos permission and try again."
    }
    @State private var confirmDelete = false
    @State private var deleteFailed = false
    @State private var forwarding: Message?
    /// The Share button's sheet: the app's own Share with grid (chats, the system share circle,
    /// Save to Photos), forwarding this clip (owner 2026-11-14).
    @State private var sharingToChats = false
    /// Hold on the left or right of the picture: 2x while the finger stays down (owner 2026-11-14).
    @State private var boosting = false
    /// The clip was paused when the hold began, so the release pauses it again.
    @State private var boostResumePaused = false
    /// When the last hold ended: the lift of a long hold is not also a tap on the chrome.
    @State private var boostEndedAt = Date.distantPast
    /// The pending hold: 0.4 s after the finger lands it turns into 2x unless cancelled.
    @State private var holdTask: Task<Void, Never>?
    /// The playing surface's width, to tell which side a hold is on.
    @State private var surfaceWidth: CGFloat = 0
    /// Full Screen: the screen turned to landscape for this clip (owner 2026-11-14).
    @State private var fullScreen = false
    /// The screen really is wider than tall right now (rotation finished).
    @State private var isLandscape = false
    /// Full Screen was turned off by hand while the screen was sideways: portrait is held until the
    /// phone has been upright once (see `holdPortraitUntilUpright`).
    @State private var portraitHold = false
    @State private var uprightObserver: NSObjectProtocol?
    /// Close was pressed while sideways: the flight home waits for the screen to be upright.
    @State private var closeAfterRotation = false
    /// This clip's file on this phone (see `localVideoURL`); nil while it is still arriving.
    @State private var localURL: URL?
    private var isMine: Bool { message.authorId == AuthService.shared.uid }
    // (A second, SwiftUI open/close animation used to live here alongside the UIKit one. It is gone —
    // see the note in ImageViewerView. One pipeline owns both directions for photo and video alike.)

    @Environment(\.dismiss) private var dismiss
    @State private var player: AVPlayer?
    /// Playback speed (owner 2026-11-13: "add speed"). `defaultRate` makes every later play() keep it.
    @State private var speed: Float = 1
    @State private var unavailable = false
    @State private var loadFailed = false   // transient (no network / server hiccup), retryable
    @State private var loadAttempt = 0
    /// The shared download's byte fraction while the clip is still arriving (nil = length unknown).
    @State private var dlFraction: Double?
    @State private var isPlaying = true
    @State private var progress: Double = 0        // 0…1 (bound to the scrubber)
    @State private var current: Double = 0         // seconds
    @State private var duration: Double = 0
    @State private var scrubbing = false
    @State private var showChrome = true
    @State private var chromeEntered = false   // the open fade (0.15 s linear)
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    @State private var interruptObserver: NSObjectProtocol?
    /// Headphones out and leaving the app (see `startPlayer`).
    @State private var pauseObservers: [NSObjectProtocol] = []
    /// The player layer has drawn its first picture. Until then the poster is what is on screen.
    @State private var firstFrameShown = false
    /// The player layer says it has a picture right now (owner 2026-11-28, "when I click a video it
    /// is flashing"). The poster only goes while this is true AND the viewer is really showing its
    /// content (landed), and it comes straight back if a new layer starts empty.
    @State private var layerReady = false
    /// The poster, taken once at open (owner 2026-11-28): read from the memory cache on every
    /// redraw it could be evicted mid-open, which left nothing but black under an empty layer.
    @State private var heldPoster: UIImage?
    /// Picture in Picture (owner 2026-11-28): the shared window keeper, and a start in flight.
    @ObservedObject private var pip = VideoPiP.shared
    @State private var pipStarting = false
    /// The viewer is already closing for the floating window (one dismiss only).
    @State private var pipClosing = false
    /// The spinner waits a beat: a clip on this phone has its player well inside it, and a spinner
    /// that flashes for a tenth of a second reads as loading when nothing was.
    @State private var spinnerDue = false
    @State private var lifetime = Lifetime()
    /// Whether this viewer has closed. A reference, so the audio setup that finishes off the main
    /// thread can still ask after the view's own storage is gone.
    private final class Lifetime {
        var closed = false
        /// When the viewer was built, which is the tap (for the VSTREAM# tap-to-first-frame line).
        let openedAt = Date()
        var firstFrameLogged = false
        /// How this clip is being played, for that line: local, stream, full or fallback.
        var mode = "local"
        /// The streaming asset (`ChatVideoStream`), released on close or on fallback.
        var stream: AVURLAsset?
        var streamHeld: Int64 = 0
        /// The stream failed or stalled: this viewer downloads the whole clip instead.
        var noStream = false
        var itemStatus: NSKeyValueObservation?
        /// The streamed item's stall notices, counted for the VSTREAM# stall line (speed plan
        /// 2026-12-02). Removed on close and on fallback.
        var stallObserver: NSObjectProtocol?
        var stalls = 0
        /// This stream started without the player's own "enough buffered" wait (speed plan item 16,
        /// remote switch `videoFastStart`, off unless the admin panel turns it on). The first frame
        /// or the first stall hands the wait back to the player.
        var fastStart = false
        /// The audio session is up, so `play()` may run (see `startPlayer`).
        var audioReady = false
        /// The controller presenting this viewer, for the PiP close's UIKit fallback (`closeForPiP`).
        weak var host: UIViewController?
    }
    /// A plain clip is playing through `ChatVideoStream` and has not drawn its first frame yet.
    @State private var streaming = false
    @State private var dismissing = false          // dismiss in flight → live content hidden ONCE
    @State private var closeToken = 0              // bump → the button close flies home like the drag
    // Pinch-zoom + pan (video hosted in the same zoomable view as photos).
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var panDrag: CGSize = .zero
    /// Scrubbing pauses the clip and puts it back afterwards if it was playing (theirs).
    @State private var wasPlayingBeforeScrub = false

    private var zoomed: Bool { max(1, zoom * pinch) > 1.01 }

    /// The clip's length for the controls: the player's once it reports, the message's own before.
    private var knownDuration: Double { duration > 0 ? duration : max(0, message.duration ?? 0) }

    /// ⛔ A ZOOMED VIDEO PANS INSIDE ITS OWN EDGES (owner 2026-11-08: zoomed in, a drag down took the
    /// video off the bottom of the screen). The pan had no limit. Now, like a scroll view and the
    /// reference app's gallery: the clip's edge stops at the screen's edge, a drag past it stretches
    /// (rubber band) and springs back on release.
    private func panLimit(_ scale: CGFloat) -> CGSize {
        let bounds = AppWindow.bounds
        var size = bounds.size
        if let w = message.width, let h = message.height, w > 0, h > 0 { size = CGSize(width: w, height: h) }
        let fit = mediaFitRect(size, in: bounds).size
        return CGSize(width: max(0, (fit.width * scale - bounds.width) / 2),
                      height: max(0, (fit.height * scale - bounds.height) / 2))
    }

    private static func clamp(_ v: CGSize, _ lim: CGSize) -> CGSize {
        CGSize(width: min(lim.width, max(-lim.width, v.width)),
               height: min(lim.height, max(-lim.height, v.height)))
    }

    /// Past the edge the content follows the finger less and less (UIScrollView's 0.55 constant).
    private static func rubber(_ v: CGSize, _ lim: CGSize) -> CGSize {
        func one(_ x: CGFloat, _ l: CGFloat) -> CGFloat {
            let over = abs(x) - l
            guard over > 0 else { return x }
            let d: CGFloat = 400
            let r = (1 - 1 / (over * 0.55 / d + 1)) * d
            return x < 0 ? -(l + r) : (l + r)
        }
        return CGSize(width: one(v.width, lim.width), height: one(v.height, lim.height))
    }

    /// Where the clip is drawn: the settled pan plus the live drag, stretched past the edges.
    private var shownPan: CGSize {
        let raw = CGSize(width: pan.width + panDrag.width, height: pan.height + panDrag.height)
        return Self.rubber(raw, panLimit(max(1, zoom * pinch)))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
                .opacity(arrival.landed ? 1 : 0)   // the flight's own black is under the copy until then
            // ONLY the player content hides when a drag-close begins — the flying poster copy replaces
            // it. Background and chrome stay live so the coordinator's root-alpha scrub (the reference app's
            // fromView.alpha) can melt them into the chat with the finger, and back on cancel.
            playerContent
                .modifier(RestrictedCapture(cid: cid))
                .opacity(dismissing || !arrival.landed ? 0 : 1)
        }
        // The bottom panel measures from the screen's bottom EDGE, as theirs does on every phone;
        // the top bar keeps the top safe area.
        .ignoresSafeArea(edges: .bottom)
        // ⛔ FADE IN ON OPEN, NO POP — owner, 2026-10-08. The reference gallery's `animateIn`: both
        // bars start at alpha 0 and fade to 1 over 0.15 s, linear, as the media opens. Ours drew the
        // top bar at full opacity on the first frame and dropped the bottom panel in, unanimated,
        // the moment the player was ready.
        .overlay(alignment: .top) {
            if showChrome { topBar.opacity(chromeEntered ? 1 : 0).allowsHitTesting(arrival.landed) }
        }
        .overlay(alignment: .top) {
            if boosting { boostPill.padding(.top, 64).transition(.opacity.combined(with: .scale(scale: 0.9))) }
        }
        .animation(.easeOut(duration: 0.15), value: boosting)
        // Full Screen ends when the phone is turned back upright, the same as tapping the button.
        // ROTATE TO WATCH (owner 2026-11-14): with the phone's rotation lock off, turning the phone
        // sideways turns the video too (landscape is allowed for as long as this viewer is open,
        // see onAppear) and that counts as Full Screen: the controls step away until a tap.
        .onGeometryChange(for: Bool.self, of: { $0.size.width > $0.size.height }) { wide in
            let wasWide = isLandscape
            isLandscape = wide
            if fullScreen, wasWide, !wide { setFullScreen(false) }
            // Not while an explicit exit holds portrait (`holdPortraitUntilUpright`).
            if !fullScreen, !wasWide, wide, !portraitHold { fullScreen = true; showChrome = false }
            if !wide { releasePortraitHoldIfUpright() }
            // A close pressed while sideways flies home once the turn upright has finished (the
            // size flips as the rotation starts; it runs about 0.3-0.4 s).
            if !wide, closeAfterRotation {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { flyHomeAfterRotation() }
            }
        }
        // ⛔ THE CONTROLS DO NOT WAIT FOR THE PLAYER (owner 2026-11-15: "the top bar and the bottom
        // controls appear late"). The panel was built only once `player` existed, which is after the
        // load task (a whole download for a clip not on this phone yet), so it came in after the top
        // bar, or not at all while the clip arrived. It is up with the top bar now, on the same open
        // fade; the times read 00:00 and the message's own length until the player reports.
        .overlay(alignment: .bottom) {
            if showChrome, !unavailable, !loadFailed {
                bottomPanel.opacity(chromeEntered ? 1 : 0).allowsHitTesting(arrival.landed).transition(.opacity)
            }
        }
        .animation(.linear(duration: 0.15), value: player != nil)
        // ⛔ THE WINDOW IS UP, THE VIEWER GOES (owner 2026-11-28, screenshot: tapped the PiP button,
        // the floating window came up but the viewer stayed behind it showing "This video is playing
        // in picture in picture"). The start's reply could miss (its 2 s guard answered first on a
        // slow start); the window being up is the real signal, so the viewer closes on it, whichever
        // way PiP started (button, back, leaving the app and coming back).
        .onChange(of: pip.active) { _, up in
            if up {
                DiagLog.add("VPIP# up owns=\(pip.owns(player)) dismissing=\(dismissing) closed=\(lifetime.closed) closing=\(pipClosing)")
            }
            // ⛔ 2026-11-29 (owner, build 1273: the viewer still stayed behind the window). `owns`
            // is no longer required: a window that came up while this viewer is open is this
            // viewer's clip (`viewerAppeared` ends any older one), and a player swapped by a stream
            // fallback made `owns` false and kept the viewer open.
            guard up, !dismissing, !lifetime.closed, !pipClosing else { return }
            pipClosing = true
            pipStarting = false
            // Sideways (Full Screen, or the phone turned): upright first, then go, so the chat under
            // it is never left mid-turn.
            if fullScreen || isLandscape {
                if fullScreen { setFullScreen(false) } else { holdPortraitUntilUpright() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    if !lifetime.closed { closeForPiP() }
                }
                return
            }
            closeForPiP()
        }
        .background(HostFinder { lifetime.host = $0 })
        // Landed: the sound starts with the picture (held while the poster was in the air).
        .onChange(of: arrival.landed) { _, landed in
            // A layer that got its picture while the content was still hidden under the flying
            // copy keeps the poster until now (owner 2026-11-28, the flash on open).
            if landed { schedulePosterHide() }
            guard landed, lifetime.audioReady, !lifetime.closed, isPlaying, !scrubbing, !dismissing,
                  let player else { return }
            player.play()
        }
        .onAppear {
            OrientationLock.allowLandscape(true)   // rotate to watch (owner 2026-11-14)
            if heldPoster == nil { heldPoster = message.thumbUrl.flatMap { DiskImageCache.shared.memoryImage($0) } }
            loadPosterIfMissing()
            pip.viewerAppeared()   // a clip still floating from the last viewer stops: one plays at a time
            pip.reopenTarget = (message, cid)   // the window's full-screen button reopens this clip
            guard !chromeEntered else { return }
            withAnimation(.linear(duration: 0.15)) { chromeEntered = true }
        }
        // Both bars together, 0.3s ease-in-out — theirs.
        .animation(.easeInOut(duration: 0.3), value: showChrome)
        .animation(.easeInOut(duration: 0.2), value: isPlaying)
        // Back from a Picture in Picture window that floated while this viewer stayed open (the app
        // was left while playing): its own play/pause may have changed the clip (owner 2026-11-28).
        .onChange(of: pip.active) { _, on in
            guard !on, !lifetime.closed, let player else { return }
            isPlaying = player.rate > 0
        }
        // Zoomed-in pan (the dismiss drag is now the shared pan below, images + videos identical).
        .simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .updating($panDrag) { v, s, _ in if zoomed { s = v.translation } }
                .onEnded { g in
                    guard zoomed else { return }
                    let raw = CGSize(width: pan.width + g.translation.width, height: pan.height + g.translation.height)
                    pan = Self.rubber(raw, panLimit(zoom))   // where it was drawn, so no jump
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                        pan = Self.clamp(raw, panLimit(zoom))
                    }
                }
        )
        // The interactive dismiss — the SAME code path as the image viewer
        // (MediaDismiss.swift): one UIKit vertical pan, lightweight poster copy locked 1:1 to
        // the finger, constant 0.8 scale, root-alpha scrub, 0.25s spring.
        .overlay {
            // Unconditional: the system .zoom this used to be suppressed for is gone from chat media.
            MediaDismissHost(
                canBegin: { arrival.landed && !zoomed && !scrubbing && !boosting && !fullScreen },
                media: {
                    // The video's fitted rect from its stored dimensions (fallback: full screen).
                    let bounds = AppWindow.bounds
                    var size = bounds.size
                    if let w = message.width, let h = message.height, w > 0, h > 0 {
                        size = CGSize(width: w, height: h)
                    }
                    // Fly the POSTER, not a live-region snapshot. Passing nil took the
                    // resizableSnapshotView branch, which captures whatever chrome has not finished
                    // hiding yet - the reference app always flies a still frame for video, never a layer or a
                    // snapshot of the screen.
                    return (mediaFitRect(size, in: bounds), poster)
                },
                onHideContent: { hidden in
                    if hidden { player?.pause() }   // freeze playback the moment the copy takes over
                    dismissing = hidden
                },
                // Land on the thumbnail this video came from. Without this the default { nil } was used,
                // so video drifted and faded in mid-air while photos flew home to their tile - the single
                // most visible difference between the two media types.
                targetRect: { MediaOpenRects.rect(MediaOpenRects.key(rectScope, message.id)) },
                targetId: { MediaOpenRects.key(rectScope, message.id) },
                clipRect: clipProvider,
                closeToken: closeToken,
                onDismiss: { instantDismiss() },
                // ⛔ A DRAG THAT SPRINGS BACK PLAYS ON — owner, 2026-09-28: "when I scroll down on a
                // video and back up, the video is frozen". The drag pauses the clip the moment it
                // begins (above), and nothing ever started it again, so it sat on one frame with the
                // pause button still showing. `isPlaying` is still the viewer's own word on whether
                // it was playing, so a clip he had paused himself stays paused.
                onCancel: {
                    guard isPlaying, !lifetime.closed else { return }
                    player?.play()
                })
        }
        .presentationBackground(.clear)   // the fading backdrop reveals the conversation behind
        // Always dark, for the same reason as the photo viewer beside it and in the same breath as
        // his report — see the note in `ImageViewerView`. The two screens share a chrome vocabulary
        // and would look like different apps in light mode if only one were pinned.
        .environment(\.colorScheme, .dark)
        .statusBarHidden(true)
        .task(id: loadAttempt) { await load() }   // Try Again bumps the id; closing still cancels it
        .task { refreshLocalURL(); await watchForLocalFile() }
        // noteClosed: the cover is gone for real, so a tap that arrived while it was leaving can run
        // now instead of waiting out a fixed guess. See MediaPresentGate.
        // A flying copy outlives this cover on purpose (it lands on the thumbnail after the viewer
        // is gone). If its landing never completes it is left in the window, drawn over the
        // conversation — see `sweepOrphanedFlights`.
        .onDisappear {
            fullScreen = false
            endPortraitHold()
            OrientationLock.allowLandscape(false)   // the rest of the app stays portrait (ends any hold)
            cleanup(); MediaPresentGate.noteClosed(); MediaDismissHost.scheduleOrphanSweep()
        }
        // 2026-09-24 decision D16: the photo viewer's alerts and sheets, video wording.
        .alert(saveAlertTitle, isPresented: $saveError) {
            // The usual cause is Photos access being off: one tap to the switch.
            if !saveStillArriving {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveAlertMessage)
        }
        .alert("Couldn't delete for everyone", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The server refused the delete. The video is still there for both of you.")
        }
        .alert("Delete this video?", isPresented: $confirmDelete) {
            // Remote limit deleteForEveryoneHours: the bubble's window (ChatService.ownDeleteForEveryoneOpen).
            if isMine && ChatService.ownDeleteForEveryoneOpen(message, cid: cid) {
                Button("Delete for Everyone", role: .destructive) {
                    Task {
                        // The clip's own file link, so an album clip is found by what it is (audit A25, 2026-11-26).
                        if await ChatService.deleteMessage(cid: cid, messageId: message.id, albumItemURL: message.videoUrl ?? message.imageUrl) {
                            await MainActor.run { dismiss() }
                        } else {
                            await MainActor.run { deleteFailed = true }
                        }
                    }
                }
            }
            if ChatService.deletesOnlyForEveryone(cid: cid) {
                // No Delete for Me in a group (owner 2026-10-26).
            } else if let onDeleteForMe {
                Button("Delete for Me", role: .destructive) { onDeleteForMe(message); dismiss() }
            } else if !(isMine && ChatService.ownDeleteForEveryoneOpen(message, cid: cid)) {
                Button("Delete for Me", role: .destructive) { HiddenMessages.hide(message.id); dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { shareItems != nil }, set: { if !$0 { shareItems = nil } })) {
            if let items = shareItems { ActivityView(items: items) }
        }
        .sheet(item: $forwarding) { m in ForwardPicker(message: m, sourceCid: cid) }
        .sheet(isPresented: $sharingToChats) {
            SendContactSheet(contactText: "", forwardMessages: [message], sourceCid: cid,
                             systemShareFile: savingLocked ? nil : localVideoURL,
                             allowsSystemShare: !savingLocked && localVideoURL != nil,
                             saveToPhotos: savingLocked ? nil : { save() })
        }
    }

    /// Forward rules for this clip: on this phone, sent, not deleted, not view-once, No Forwarding off.
    private var canForward: Bool {
        // A quoted post's clip is no message to forward (`quoteSource`): the system share only.
        quoteSource == nil && localVideoURL != nil && message.sendState == nil && !message.deleted && !message.viewOnce && !forwardingLocked
    }

    /// Share: the Share with grid when the clip may be forwarded; with No Forwarding on, only the
    /// system sheet (the grid would send it into a chat).
    private func openShare() {
        if canForward { sharingToChats = true } else { share() }
    }

    // 2026-09-24 decision D16: the decrypted clip on this device (VideoCache, or the sender's own
    // not-yet-uploaded file). Nil while it is still downloading; Share then does nothing and Save
    // says it could not, the same as the photo viewer on a photo that has not loaded.
    //
    // ⛔ READ FROM STATE, NOT THE DISK ON EVERY REDRAW. This was a computed property calling
    // `VideoCache.url` (file checks, and the forward-origin lookup) from the Share button, the
    // forward rule and the share sheet, so about 20 times a second while the clock ticked. It is
    // looked up at open, when a player starts, at the first frame and at the end, and once a second
    // while the clip is not here yet (`watchForLocalFile`).
    private var localVideoURL: URL? { localURL }

    private func refreshLocalURL() {
        let u = VideoCache.url(for: message.id) ?? message.localMediaURL.map { URL(fileURLWithPath: $0) }
        if u != localURL { localURL = u }
    }

    /// A clip still arriving (a download or a stream) reaches the disk later: look once a second
    /// until it is there, instead of on every redraw.
    private func watchForLocalFile() async {
        while localURL == nil, !unavailable, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            refreshLocalURL()
        }
    }

    /// Disable Sharing (owner, 2026-10-03): No Saving takes Save and Share, No Forwarding takes Forward.
    private var savingLocked: Bool { ChatRestrictions.isOn(.noSaving, cid: cid) }
    private var forwardingLocked: Bool { ChatRestrictions.isOn(.noForwarding, cid: cid) }

    private func share() {
        guard !savingLocked, let url = localVideoURL else { return }
        shareItems = [url]
    }

    private func save() {
        guard !savingLocked else { return }
        // Not downloaded yet: the old alert blamed Photos permission. Looked up fresh, so a clip that
        // landed a moment ago saves at once.
        refreshLocalURL()
        guard let url = localVideoURL else { saveStillArriving = true; saveError = true; return }
        saveStillArriving = false
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { await MainActor.run { saveError = true }; return }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    _ = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                }
                await MainActor.run { UINotificationFeedbackGenerator().notificationOccurred(.success) }
            } catch { await MainActor.run { saveError = true } }
        }
    }

    /// ⛔ NEVER A BLACK SCREEN UNDER THE SPINNER (owner 2026-11-29 screenshot: black + spinner while a
    /// clip loads). The poster in memory is often gone when the viewer opens (evicted, or opened from
    /// a notification), and then nothing was drawn. Fall back at once to the message's own preview
    /// (its inline thumbnail or blurhash), and read the full poster from the disk cache off the main
    /// thread to replace it.
    private func loadPosterIfMissing() {
        guard heldPoster == nil else { return }
        if let preview = message.previewImage { heldPoster = preview }
        guard let url = message.thumbUrl, !url.isEmpty else { return }
        let hadPreview = heldPoster != nil
        Task {
            let img: UIImage? = await Task.detached(priority: .userInitiated) {
                DiskImageCache.shared.bytesSync(url).flatMap { UIImage(data: $0) }
            }.value
            guard let img, !lifetime.closed else { return }
            if heldPoster == nil || hadPreview { heldPoster = img }
        }
    }

    /// The still the transition flies. the reference app flies a poster frame for video too — never a player
    /// layer, never a snapshot of the live region — which is what makes video and photo behave alike.
    private var poster: UIImage? { heldPoster ?? message.thumbUrl.flatMap { DiskImageCache.shared.memoryImage($0) } }

    /// ⛔ THE POSTER GOES ONLY WHEN THE PICTURE IS SEEN (owner 2026-11-28: "when I click a video it
    /// is flashing"). The poster used to go 0.25 s after `isReadyForDisplay`, whatever else was
    /// happening. A clip already on this phone is ready long before the poster has finished flying
    /// in, so the poster was gone while this content was still hidden (opacity 0 under the copy) and
    /// the landing revealed a player layer that had been invisible the whole time: a frame or two of
    /// black before it drew. Now both must hold, the layer ready and the content landed, and the
    /// quarter second runs from the later of the two. A layer that reports "not ready" again (a new
    /// one after the stream falls back, or a rebuilt one) brings the poster back at once.
    ///
    /// ⛔ AND ONLY ONCE A PLAYING CLIP IS MOVING (owner 2026-11-28, screen recording 5-31-42: the
    /// picture landed, went black for about 0.2 s, then played). Playback starts on the landing, and
    /// a layer that said "ready" while paused draws nothing for a moment while play begins. A clip
    /// meant to play keeps its poster until the player is really playing and its time has moved on
    /// (a frame past the start is on screen); a paused clip keeps the quarter-second rule. Capped at
    /// about two seconds so a stalled clip never hides behind its poster for good.
    private func schedulePosterHide(attempt: Int = 0, from start: Double? = nil) {
        guard layerReady, arrival.landed, !firstFrameShown else { return }
        let delay: Double = zoomed ? 0 : (attempt == 0 ? 0.25 : 0.05)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard layerReady, arrival.landed, !lifetime.closed, !firstFrameShown else { return }
            if !zoomed, isPlaying, let p = player, attempt < 36 {
                let now = p.currentTime().seconds
                let base = start ?? now
                if p.timeControlStatus != .playing || !now.isFinite || now - base < 0.1 {
                    schedulePosterHide(attempt: attempt + 1, from: base.isFinite ? base : 0)
                    return
                }
            }
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { firstFrameShown = true }
        }
    }

    /// The layer's word on whether it has a picture (see `schedulePosterHide`).
    private func layerReadyChanged(_ ready: Bool) {
        layerReady = ready
        if ready {
            noteFirstFrame()
            schedulePosterHide()
        } else if firstFrameShown {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { firstFrameShown = false }
        }
    }

    // The playing surface + its overlays, split out of `body` so the drag-close can hide EXACTLY this
    // (the copy's pixels) while background and chrome ride the root-alpha scrub.
    // ⛔ THE REFERENCE APP'S VIDEO VIEWER, ITS SOURCE READ AGAINST HIS SCREENSHOT — owner,
    // 2026-09-26: "the video controls still do not look like theirs; make it exactly this UI".
    // Yesterday's port took its behaviour from the OTHER messenger he compares against (precision
    // scrubbing with a frame preview, hold for 2×, double-tap skips, loops, a 4s auto-hide); all of
    // that is gone. What is here now, from their source:
    //   · a TAP shows or hides the chrome; both bars go together, 0.3s; no timer hides them
    //   · the bottom panel: a 44pt glass capsule with "00:00", a knobless track and "-00:07", then
    //     24pt below it three 44pt round glass buttons: share, play/pause, forward
    //   · scrubbing seeks live under the finger, pauses the clip and resumes it on release
    //   · the clip stops on its last frame at the end; nothing loops
    //   · a 92pt round play button mid-screen while paused with the chrome away
    @ViewBuilder private var playerContent: some View {
        // ⛔ THE POSTER STAYS UNTIL THE FIRST FRAME — owner, 2026-09-28: "a loading spinner and the
        // screen completely black for a few seconds, every time, even reopening the same video".
        // The still that flew in from the bubble was thrown away the moment the viewer was up, and
        // what replaced it was a black background and a player layer with nothing drawn yet. The
        // reference app keeps its still frame on screen until the player has a picture; so does
        // this now. Hidden once the first frame is drawn, so it never shows behind a zoomed or
        // panned video.
        if !firstFrameShown, !unavailable, !loadFailed, let poster {
            Image(uiImage: poster)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
                .allowsHitTesting(false)
                // ⛔ NO FADE (owner 2026-11-13, his recording IMG_1982: "when I open a video it is
                // flashing"). The poster left with a fade while the player layer had only just said
                // it was ready, so for a frame or two both were half transparent over black: a dark
                // flash. It now goes in one step, after the layer has really drawn (see below).
                .transition(.identity)
        }
        if let player {
            // isReadyForDisplay can arrive a frame before the picture is composited, so the poster
            // stays a quarter second longer under the (clear-backed, same aspect-fit) player, then
            // goes with animations off (`schedulePosterHide`). While zoomed it goes at once.
            PlayerLayerView(player: player,
                            onReadyChange: { layerReadyChanged($0) },
                            onLayer: { layer in
                                // Picture in Picture rides this layer (owner 2026-11-28); leaving the
                                // app while it plays floats it on its own.
                                guard !lifetime.closed else { return }
                                pip.attach(layer, autoStart: pipAllowed)
                            })
                // ⛔ NO FADE-IN EITHER (owner 2026-11-28). The screen-wide `player != nil` animation
                // faded this layer in over 0.15 s; with the poster leaving underneath that is the
                // same half-transparent-over-black flash as the 11-13 one. It appears in one step
                // (the `.transition(.identity)` at the end of this chain).
                .scaleEffect(max(1, zoom * pinch))
                .offset(x: shownPan.width, y: shownPan.height)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .gesture(
                    MagnificationGesture()
                        .updating($pinch) { v, s, _ in s = v }
                        .onEnded { v in
                            zoom = min(4, max(1, zoom * v))
                            // Zooming out pulls the clip back inside its new, smaller edges.
                            withAnimation(.spring(response: 0.35, dampingFraction: 0.9)) {
                                pan = zoom <= 1 ? .zero : Self.clamp(pan, panLimit(zoom))
                            }
                        }
                )
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { surfaceWidth = $0 }
                .onTapGesture { toggleChrome() }
                // Hold on the left or right side = 2x while held. Simultaneous, so the tap and the
                // pinch keep working; it only starts unzoomed (see beginBoost).
                // A touch-down drag gives the finger's place at once (a long press has none); the hold
                // counts only while the finger stays within 12pt, so a swipe stays a swipe.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in
                            if holdTask == nil, !boosting {
                                let x = v.startLocation.x
                                holdTask = Task { @MainActor in
                                    try? await Task.sleep(nanoseconds: 400_000_000)
                                    guard !Task.isCancelled else { return }
                                    beginBoost(atX: x)
                                }
                            } else if !boosting, hypot(v.translation.width, v.translation.height) > 12 {
                                holdTask?.cancel()
                            }
                        }
                        .onEnded { _ in
                            holdTask?.cancel(); holdTask = nil
                            endBoost()
                        }
                )
                .transition(.identity)
            // His screenshot: chrome up and the clip paused, and nothing mid-screen — the row's own
            // play button is the control. The big one covers the state with no chrome to press.
            if !isPlaying && !showChrome && !zoomed {
                centerPlayButton.transition(.opacity)
            }
            // A streaming clip waits on its first bytes over the poster: say so.
            if streaming && !firstFrameShown {
                ZStack {
                    Circle().fill(.black.opacity(0.5))
                    ProgressView().tint(.white)
                }
                .frame(width: 50, height: 50)
                .allowsHitTesting(false)
            }
        } else if unavailable {
            VStack(spacing: 10) {
                Image(systemName: "video.slash").font(.system(size: 34))
                // Owner 2026-10-23 ("what happened, server?"): the old line said "delivered and removed
                // from the server" for every case, but only a delivered 1:1 clip is removed. A group
                // clip whose key was sealed for the members of the day, without me, was never removed;
                // it cannot be opened here. Each case now says what is true.
                Text(unavailableWords.title).font(.system(size: 15, weight: .medium))
                Text(unavailableWords.detail)
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.7))
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                // A quoted post's clip that cannot be fetched here: the post itself may still play.
                if quoteSource != nil {
                    Button("Open original") { openQuotedPost() }
                        .font(.system(size: 15, weight: .semibold))
                        .padding(.top, 4)
                }
            }
            .foregroundStyle(.white)
        } else if loadFailed {
            VStack(spacing: 10) {
                Image(systemName: "wifi.slash").font(.system(size: 34))
                Text("Could not load").font(.system(size: 15, weight: .medium))
                Button("Try Again") { loadFailed = false; loadAttempt += 1 }
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.white)
        } else {
            // Theirs: a 50pt translucent black disc with the ring turning inside it — filled by the
            // real bytes once the download knows its length.
            ZStack {
                Circle().fill(.black.opacity(0.5))
                if let f = dlFraction {
                    Circle().stroke(.white.opacity(0.25), lineWidth: 2.5).padding(8)
                    Circle().trim(from: 0, to: max(0.03, f))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90)).padding(8)
                        .animation(.linear(duration: 0.15), value: f)
                } else {
                    ProgressView().tint(.white)
                }
            }
            .frame(width: 50, height: 50)
            // A real download (it knows its length) shows at once; anything else waits a beat.
            .opacity(dlFraction != nil || spinnerDue ? 1 : 0)
            .task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                spinnerDue = true
            }
        }
    }

    // Video closes exactly like a photo: one pipeline, the UIKit animator pair. The button close
    // flies the poster home through MediaDismissHost, same as the drag (its no-geometry fallback
    // dismisses plainly, so closing is never blocked).
    /// The quoted post, from the "From" capsule or "Open original": the viewer closes and the chat
    /// opens the post once the close is under way.
    private func openQuotedPost() {
        guard let q = quoteSource else { return }
        closeNormally()   // going to the post is not "back": no Picture in Picture (owner 2026-11-28)
        q.open()
    }

    private func closeViewer() {
        // owner 2026-11-28: "when the user taps back, it becomes PiP". A clip that is playing floats
        // on in Picture in Picture; a paused one (or no PiP) closes as before.
        // ⛔ NOT FROM SIDEWAYS (owner 2026-11-28, screenshot: back from Full Screen left the whole app
        // half-turned). The PiP close dismisses at once, skipping the turn upright that
        // `closeNormally` waits for. Sideways or in Full Screen, back closes the normal way.
        if isPlaying, !scrubbing, !fullScreen, !isLandscape, startPiP(orClose: true) { return }
        guard !pipStarting else { return }   // a PiP start is already deciding how this closes
        closeNormally()
    }

    /// The close without Picture in Picture: the poster flies home.
    private func closeNormally() {
        // Upright first: the flight home lands on a portrait chat.
        if fullScreen { setFullScreen(false) } else if isLandscape { holdPortraitUntilUpright() }
        guard isLandscape else { closeToken += 1; return }
        // ⛔ TURN UPRIGHT, THEN FLY. Closed while sideways, the flight home used to start in the same
        // turn as the rotation to portrait, so the poster flew through a screen that was still
        // turning, toward a chat laid out for the other orientation. It now waits for the rotation
        // (see the geometry handler); a rotation that never comes cannot keep the viewer open.
        guard !closeAfterRotation else { return }
        closeAfterRotation = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { flyHomeAfterRotation() }
    }

    private func flyHomeAfterRotation() {
        guard closeAfterRotation, !lifetime.closed else { return }
        closeAfterRotation = false
        closeToken += 1
    }
    /// The drag-close's exit: the flying poster IS the animation, so the presentation goes without one.
    /// The transaction is what makes that true — a bare `dismiss()` still ran the cover's own slide-out
    /// under the copy, which held the presentation open and blocked an immediate re-tap.
    private func instantDismiss() {
        MediaPresentGate.noteDismissed()
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { dismiss() }
    }

    /// The close for a floating window. ⛔ Owner, builds 1272 + 1273: the window came up and the
    /// viewer stayed behind it, though both builds already called `instantDismiss` here. If the
    /// SwiftUI close has not taken a moment later, the presenting controller closes it directly.
    private func closeForPiP() {
        instantDismiss()
        let life = lifetime
        let forced = onForcedClose
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            guard !life.closed else { return }
            let host = life.host
            DiagLog.add("VPIP# dismiss ignored, host=\(host != nil)")
            host?.dismiss(animated: false)
            forced?()
        }
    }

    // MARK: - The mid-screen play button

    /// Why a clip cannot be played, in true words (owner 2026-10-23). 1:1 ids are "uidA_uidB".
    private var unavailableWords: (title: String, detail: String) {
        if MediaFetch.sealedWithoutMe(message.enc) {
            return ("Video can't be opened", "It was sent before you joined this group.")
        }
        if message.videoUrl?.isEmpty ?? true || message.enc == nil {
            return ("Video no longer available", "This video's file is missing.")
        }
        if cid.contains("_") {
            return ("Video no longer available", "It was delivered and removed from the server.")
        }
        return ("Video no longer available", "Its file was removed from the server.")
    }

    private var centerPlayButton: some View {
        Button { togglePlay() } label: {
            Image(systemName: "play.fill")
                .font(.system(size: 38, weight: .regular))
                .foregroundStyle(.white)
                .frame(width: 92, height: 92)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Play")
    }

    // MARK: - Header: back · name and date · menu

    private var senderName: String {
        let me = AuthService.shared.uid ?? ""
        if message.authorId == me { return "You" }
        return ConversationsRepository.shared.conversations.first { $0.id == cid }?.displayName(me) ?? ""
    }

    private var topBar: some View {
        HStack(alignment: .center) {
            Button { closeViewer() } label: {
                Image(systemName: "chevron.left").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle(), interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            Spacer(minLength: 8)
            // Theirs: a glass capsule at least 44 tall, 24 in from each side and 4 above and below;
            // the name in subheadline semibold over the date in caption, both in the label colour,
            // the date in the short date and time style ("9/26/26, 7:28 PM").
            VStack(spacing: 2) {
                Text(senderName).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                Text(message.createdAt.formatted(date: .numeric, time: .shortened))
                    .font(.caption).foregroundStyle(.primary)
            }
            .lineLimit(1)
            .padding(.horizontal, 24).padding(.vertical, 4)
            .frame(minHeight: 44)
            .liquidGlass(Capsule(), interactive: true)
            Spacer(minLength: 8)
            // Theirs: Save and Delete live in the menu; Share and Forward are the bottom row's buttons.
            // ⛔ ITS OWN EQUATABLE VIEW (owner 2026-11-13, build 1187: "Speed button is not working").
            // The playback clock writes `current`/`progress` about 20 times a second, which re-ran this
            // whole body; an inline Menu was rebuilt on every tick and iOS closed the Speed submenu
            // before a speed could be picked. Built from plain values only, it redraws only when one
            // of them changes.
            PlayerMoreMenu(
                speed: speed,
                canSave: !savingLocked,
                // In a group Delete leads somewhere only when it can go for everyone (no Delete for Me).
                canDelete: quoteSource == nil && (!ChatService.deletesOnlyForEveryone(cid: cid)
                    || (isMine && ChatService.ownDeleteForEveryoneOpen(message, cid: cid))),
                // CREATE STICKER (owner 2026-12-01, SPEC 17.7): a clip on this phone, not view-once and
                // not in a no-saving chat or channel, opens the maker on Trim with this clip.
                canMakeSticker: !savingLocked && !message.viewOnce && StickerFeatures.createVideo
                    && localVideoURL != nil,
                actions: PlayerMoreMenu.Actions(setSpeed: { setSpeed($0) }, save: { save() },
                                                delete: { confirmDelete = true },
                                                makeSticker: {
                                                    if let u = localVideoURL {
                                                        StickerCreatorDoor.makeFromVideo(u, origin: .chat, viewer: true)
                                                    }
                                                })
            )
            .equatable()
        }
        .padding(.horizontal, 12).padding(.top, 4)
        .transition(.opacity)
    }

    // MARK: - The bottom panel: scrubber capsule, then share · play/pause · forward

    /// Owner 2026-11-14 layout: the speed circle at the right above a 44pt glass scrubber capsule,
    /// then one row: Share (left), back 10 / play / forward 10 in one capsule (centre), Full Screen
    /// (right). The row sits a fixed distance from the screen's bottom edge.
    private var bottomPanel: some View {
        VStack(spacing: 12) {
            // Where a hidden-text quote's clip came from (owner 2026-11-21), above the controls.
            if let q = quoteSource {
                QuoteSourceCapsule(source: q) { openQuotedPost() }
            }
            HStack {
                // Picture in Picture (owner 2026-11-28): a round glass button at the left, across
                // from the speed circle, over the Share button. Greyed until the window can start.
                if pipAllowed {
                    panelButton("ic_pip", label: "Picture in Picture", enabled: pip.possible && !pipStarting) {
                        startPiP(orClose: false)
                    }
                }
                Spacer()
                PlayerSpeedMenu(speed: speed, setSpeed: SpeedSetter(run: { setSpeed($0) }))
                    .equatable()
            }
            scrubberCapsule
            HStack {
                panelButton("arrowshape.turn.up.right", label: "Share",
                            enabled: canForward || (localVideoURL != nil && !savingLocked)) { openShare() }
                Spacer()
                // 10s back / forward beside play in ONE capsule (owner 2026-10-21, with the
                // reference's picture), only on a clip of 20s or more: on a short one a 10s jump
                // is half the video.
                if knownDuration >= 20 {
                    HStack(spacing: 18) {
                        skipButton(-10)
                        playButton
                        skipButton(10)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 44)
                    .liquidGlass(Capsule(), interactive: true)
                } else {
                    playButton
                        .liquidGlass(Circle(), interactive: true)
                }
                Spacer()
                // Owner 2026-11-15: his own four-corner icon (asset ic_fullscreen) for Full Screen.
                panelButton(fullScreen ? "arrow.down.right.and.arrow.up.left" : "ic_fullscreen",
                            label: fullScreen ? "Exit Full Screen" : "Full Screen", enabled: true) {
                    setFullScreen(!fullScreen)
                }
            }
            .padding(.top, 12)
            .padding(.horizontal, 4)   // the buttons' centres 46 from each edge in his screenshot
        }
        .padding(.horizontal, 20)
        .padding(.bottom, isLandscape ? 16 : 24)
        .transition(.opacity)
    }

    /// The small glass "2x" pill shown at the top while a hold plays fast.
    private var boostPill: some View {
        HStack(spacing: 4) {
            Text("2x").font(.system(size: 15, weight: .semibold).monospacedDigit())
            Image(systemName: "forward.fill").font(.system(size: 12, weight: .semibold))
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .frame(height: 32)
        .liquidGlass(Capsule())
        .allowsHitTesting(false)
        .accessibilityLabel("Playing at double speed")
    }

    private func beginBoost(atX x: CGFloat) {
        guard let player, !lifetime.closed, !zoomed, pinch == 1, !scrubbing, !dismissing, surfaceWidth > 0 else { return }
        // The left or right part of the picture; the middle stays a plain tap.
        let f = x / surfaceWidth
        guard f < 0.4 || f > 0.6 else { return }
        boosting = true
        boostResumePaused = !isPlaying
        player.rate = 2   // rate, not defaultRate: the chosen speed is untouched
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func endBoost() {
        guard boosting else { return }
        boosting = false
        boostEndedAt = Date()
        guard let player else { return }
        if boostResumePaused { player.pause() } else { player.rate = speed }
    }

    /// Full Screen turns the screen to landscape for this viewer only (OrientationLock gives
    /// landscape to the top controller, which is this cover) and puts the controls away; a tap
    /// brings them back. Off, or the phone turned upright, returns to portrait.
    private func setFullScreen(_ on: Bool) {
        guard on != fullScreen else { return }
        fullScreen = on
        // Landscape stays allowed the whole time the viewer is open (rotate to watch); the button
        // turns the screen itself, whichever way the phone is held.
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }
        if on {
            // The button asks for landscape again: any portrait hold from an earlier exit ends.
            if portraitHold { endPortraitHold(); OrientationLock.holdPortrait(false) }
            // ⛔ THE BUTTON MUST TURN THE SCREEN (owner 2026-11-28: "full screen is not working when I
            // click that button"). Landscape is re-granted to this viewer first (its owner may have
            // gone stale behind an alert or sheet since it opened) and every controller re-reads the
            // mask (Apple's order: setNeedsUpdate first), then the scene is asked to turn, even while
            // the phone is still held upright.
            OrientationLock.allowLandscape(true)
            OrientationLock.turn(to: .landscapeRight)
            _ = scene
            showChrome = false
        } else {
            showChrome = true
            if isLandscape { holdPortraitUntilUpright() }   // the button pressed while sideways
        }
    }

    /// ⛔ AN EXPLICIT EXIT WINS OVER THE HAND. With rotation unlocked and the phone sideways, a bare
    /// portrait request turned the screen upright and the system turned it straight back (the mask
    /// still allowed landscape), and the rotation handler then switched Full Screen on again. Now the
    /// mask itself is held to portrait (`OrientationLock.holdPortrait`: every controller re-reads it,
    /// then the scene is asked for portrait) and the auto Full Screen is off, until the phone has
    /// been held upright once; then rotate-to-watch works again as before.
    private func holdPortraitUntilUpright() {
        portraitHold = true
        OrientationLock.holdPortrait(true)
        guard uprightObserver == nil else { return }
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        uprightObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { releasePortraitHoldIfUpright() }
        }
    }

    /// The screen is upright and so is the phone (Full Screen may have been turned on with the phone
    /// upright, so no orientation change may ever come): give landscape back.
    private func releasePortraitHoldIfUpright() {
        guard portraitHold, !isLandscape, UIDevice.current.orientation.isPortrait else { return }
        endPortraitHold()
        if !lifetime.closed { OrientationLock.holdPortrait(false) }
    }

    private func endPortraitHold() {
        portraitHold = false
        guard let o = uprightObserver else { return }
        NotificationCenter.default.removeObserver(o)
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        uprightObserver = nil
    }

    private var playButton: some View {
        Button { togglePlay() } label: {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 22, weight: .regular))
                .foregroundStyle(.primary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }

    private func skipButton(_ seconds: Double) -> some View {
        Button { skip(by: seconds) } label: {
            Image(systemName: seconds < 0 ? "gobackward.10" : "goforward.10")
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(seconds < 0 ? "Back 10 seconds" : "Forward 10 seconds")
    }

    private func skip(by seconds: Double) {
        guard player != nil, duration > 0 else { return }
        let t = min(max(current + seconds, 0), duration)
        current = t
        progress = t / duration
        seek(to: t / duration)
    }

    /// One of the row's round glass buttons: a 24pt-class icon in a 44pt circle, greyed while the
    /// clip is not on this phone yet (theirs disable share and forward until it is).
    private func panelButton(_ symbol: String, label: String, enabled: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(glyph: symbol)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(label)
    }

    /// Elapsed on the left, the remaining time on the right behind a minus, 13pt monospaced digits;
    /// between them a track with no knob, filled in the label colour over the quaternary one.
    private var scrubberCapsule: some View {
        HStack(spacing: 12) {
            Text(clock(current))
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(.quaternary)
                    Capsule().fill(.primary)
                        .frame(width: max(0, min(1, progress)) * g.size.width)
                }
                .frame(height: 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())   // the capsule's whole height takes the finger
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { v in scrubChanged(v, width: g.size.width) }
                        .onEnded { _ in scrubEnded() }
                )
            }
            Text("-" + clock(max(0, knownDuration - current)))
        }
        .font(.system(size: 13).monospacedDigit())
        .foregroundStyle(.primary)
        .padding(.horizontal, 16)
        .frame(height: 44)
        .liquidGlass(Capsule(), interactive: true)
    }

    /// Theirs: the finger's position IS the time (a slider), the seek lands on every move, and the
    /// clip is paused for the drag and put back on release if it was playing.
    private func scrubChanged(_ v: DragGesture.Value, width: CGFloat) {
        // Nothing to seek yet (the clip is still arriving): the bar stays at the start.
        guard player != nil else { return }
        if !scrubbing {
            scrubbing = true
            wasPlayingBeforeScrub = isPlaying
            player?.pause()
        }
        progress = max(0, min(1, Double(v.location.x / max(1, width))))
        current = progress * duration
        guard let player, duration > 0 else { return }
        player.seek(to: CMTime(seconds: current, preferredTimescale: 600))
    }

    private func scrubEnded() {
        guard scrubbing else { return }
        seek(to: progress)
        scrubbing = false
        if wasPlayingBeforeScrub { player?.play(); isPlaying = true }
        wasPlayingBeforeScrub = false
    }

    /// "00:00" — the minutes padded too, as their formatter pads every unit.
    private func clock(_ s: Double) -> String {
        guard s.isFinite, s >= 0 else { return "00:00" }
        let t = Int(s.rounded(.down)); return String(format: "%02d:%02d", t / 60, t % 60)
    }

    // MARK: - Playback control

    static func speedLabel(_ s: Float) -> String {
        s == 1 ? "Normal" : (s == s.rounded() ? "\(Int(s))×" : "\(s)×")
    }

    /// The new speed now if playing, and for every later play().
    private func setSpeed(_ s: Float) {
        speed = s
        player?.defaultRate = s
        if isPlaying { player?.rate = s }
    }

    private func togglePlay() {
        // ⛔ A TAP BEFORE THE PLAYER EXISTS IS AN INTENT (the clip is still downloading): the
        // button showed pause and did nothing. `isPlaying` is that intent until there is a player,
        // so the icon flips with the tap, and `startPlayer` / the audio task honour it.
        guard let player else { isPlaying.toggle(); return }
        if isPlaying { player.pause(); isPlaying = false }
        else {
            if current >= duration - 0.05 { player.seek(to: .zero); current = 0; progress = 0 }   // replay from end
            player.play(); isPlaying = true
        }
    }

    private func seek(to p: Double) {
        guard let player, duration > 0 else { return }
        player.seek(to: CMTime(seconds: p * duration, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    /// Theirs: the tap is the only thing that shows or hides the chrome; no timer does.
    private func toggleChrome() {
        // The lift of a 2x hold is not a tap.
        guard !boosting, Date().timeIntervalSince(boostEndedAt) > 0.3 else { return }
        showChrome.toggle()
    }

    // MARK: - Load (mailman: local → download+decrypt+cache → clear server)

    private func load() async {
        if let local = VideoCache.url(for: message.id) {
            await MainActor.run { startPlayer(local) }; return
        }
        // ⛔ MY OWN VIDEO PLAYS FROM THE FILE I SENT — owner, 2026-09-26: tapping a video sat on the
        // spinner. The clip I just sent is on this phone at `localMediaURL` (Share already used it,
        // line ~170), but loading skipped it and went to the network: a long wait for a file that
        // was right here, and nothing at all while the upload had not produced a URL yet.
        if let path = message.localMediaURL, FileManager.default.fileExists(atPath: path) {
            await MainActor.run { startPlayer(URL(fileURLWithPath: path)) }
            return
        }
        // Known-gone (mailman: delivered 1:1 videos are deleted server-side; a 404 is PERMANENT).
        // Terminal state — show unavailable instantly, never re-fetch (the unrecoverable-attachment state).
        if DeadMedia.contains(message.id) { await MainActor.run { unavailable = true }; return }
        guard let s = message.videoUrl, !s.isEmpty, message.enc != nil else {
            await MainActor.run { unavailable = true }; return
        }
        // ⛔ A PLAIN CLIP PLAYS WHILE IT ARRIVES (owner approved 2026-11-11). Channels and groups
        // created since 2026-10-19 store the mp4 itself, so the player reads it through
        // `ChatVideoStream` (range fetches into one partial file) instead of waiting for the whole
        // download. Sealed clips (1:1, old encrypted groups) never stream: one seal covers the whole
        // file. A stream that fails or shows no frame in 8 s falls back to the full download below.
        //
        // A format newer than this build: say so, never try to open it.
        if message.enc?.isUnknownFormat == true { await MainActor.run { unavailable = true }; return }
        // ⛔ A SEALED encV 2 CLIP PLAYS WHILE IT ARRIVES TOO (owner 2026-11-29). Each 128 KiB chunk
        // verifies on its own, so `EncVideoStream` opens the chunks the player asks for as they land.
        // The key is opened first; no key, or a stream that fails, is the full download below.
        let noStream: Bool = await MainActor.run { lifetime.noStream }
        if !noStream, let enc = message.enc, enc.isChunked, EncVideoStream.canStream(enc: enc, url: s),
           let key = await Crypto.shared.openFileKey(enc, cid: cid).map(StreamKey.init) {
            let streamed: Bool = await MainActor.run { startStream(s, encKey: key.bytes) }
            // The stream keeps a copy of its own; this one is cleared now, whatever happened.
            key.zero()
            if streamed { return }
        }
        let streamed: Bool = await MainActor.run {
            guard !lifetime.noStream, ChatVideoStream.canStream(enc: message.enc, cid: cid, url: s) else { return false }
            return startStream(s)
        }
        if streamed { return }
        await MainActor.run { lifetime.mode = lifetime.noStream ? "fallback" : "full" }
        // ⛔ THE SHARED JOB, NOT A SECOND DOWNLOAD — 2026-09-26 media pass. This screen used to fetch
        // the whole clip itself, beside whatever the bubble or the chat-open sweep was already
        // fetching, and lost everything it had when it was closed. It joins that one job now: the
        // bytes keep coming after a close, a retry continues from where it stopped, and the mailman
        // delete runs in the job's finisher once the local copy is really on this phone.
        // Through the binding: the observer outlives this call, and a captured copy of the view
        // struct is not a handle on its live storage (the same rule SecureImageView follows).
        let fraction = $dlFraction
        let ok: Bool = await MainActor.run { () -> Task<Bool, Never> in
            let watch = MediaDownloads.shared.observe(s) { state in fraction.wrappedValue = state.fraction }
            return Task { @MainActor in
                defer { MediaDownloads.shared.stopObserving(s, watch) }
                return await MediaDownloads.shared.download(
                    s, priority: .user,
                    finish: MediaFetch.videoFinisher(url: s, enc: message.enc, cid: cid,
                                                     messageId: message.id, authorId: message.authorId))
            }
        }.value
        if Task.isCancelled { return }
        if let local = VideoCache.url(for: message.id) {
            await MainActor.run { startPlayer(local) }
            return
        }
        _ = ok
        let permanent = await MainActor.run { MediaDownloads.shared.state(for: s) == .failed(permanent: true) }
        if permanent { DeadMedia.mark(message.id) }   // object deleted → permanent, never re-fetch
        await MainActor.run { if permanent { unavailable = true } else { loadFailed = true } }
    }

    /// The opened file key for a sealed stream, in a buffer only this holds, so `zero` clears the
    /// one copy (a plain array would share its storage with the copies made from it).
    private final class StreamKey: @unchecked Sendable {
        var bytes: [UInt8]
        init(_ b: [UInt8]) { bytes = b }
        func zero() {
            let n = bytes.count
            bytes.withUnsafeMutableBytes { p in if let a = p.baseAddress { _ = memset_s(a, n, 0, n) } }
            bytes = []
        }
    }

    /// Start the clip through `ChatVideoStream`. False: download it whole instead.
    @MainActor private func startStream(_ s: String, encKey: [UInt8]? = nil) -> Bool {
        let state = MediaDownloads.shared.state(for: s)
        // A full download a few seconds from its end finishes sooner than a fresh stream would
        // start. Counted in bytes left, not in a share (owner 2026-11-29: a 37 MB clip at 33 MB
        // waited on the download; at 60% of a big clip tens of MB were still to come).
        if case .downloading(let received, let total?) = state, total > 0, total - received <= 3 << 20 {
            return false
        }
        let made: (asset: AVURLAsset, held: Int64)?
        if let encKey, let enc = message.enc {
            // A download he started keeps going beside the stream (below), so the stream fetches
            // only what the player waits for, not the whole clip a second time.
            let userDownload = state.isActive && MediaDownloads.shared.isUserRequested(s)
            made = EncVideoStream.asset(itemId: message.id, url: s, enc: enc, key: encKey,
                                        via: (cid: cid, mid: message.id), fillAll: !userDownload)
        } else {
            // The length, when the bubble already asked for it or a download learnt it: the first
            // pieces then go out together (speed plan item 13).
            var hint = MediaDownloads.shared.knownSize(for: s)
            if hint == nil, case .downloading(_, let total?) = state { hint = total }
            made = ChatVideoStream.asset(itemId: message.id, url: s, sizeHint: hint)
        }
        guard let made else { return false }
        // One transfer for these bytes: the stream takes over from an AUTOMATIC full download still
        // early on. A download he started from the bubble's pill keeps going beside the stream.
        if state.isActive, !MediaDownloads.shared.isUserRequested(s) { MediaDownloads.shared.cancel(s) }
        let asset = made.asset
        let life = lifetime
        life.stream = asset
        life.streamHeld = made.held
        life.mode = "stream"
        streaming = true
        let mid = message.id
        life.fastStart = Self.fastStartEnabled
        ChatVideoStream.diag("open id=\(mid) held=\(made.held) fast=\(life.fastStart) ms=\(Int(Date().timeIntervalSince(life.openedAt) * 1000))")
        let item = AVPlayerItem(asset: asset)
        life.itemStatus = item.observe(\.status, options: [.new]) { item, _ in
            if item.status == .readyToPlay {
                ChatVideoStream.diag("ready id=\(mid) ms=\(Int(Date().timeIntervalSince(life.openedAt) * 1000))")
                return
            }
            guard item.status == .failed else { return }
            Task { @MainActor in streamFallback("item failed") }
        }
        Self.removeStallObserver(life)
        life.stallObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { _ in
            life.stalls += 1
            ChatVideoStream.diag("stall id=\(mid) n=\(life.stalls) ms=\(Int(Date().timeIntervalSince(life.openedAt) * 1000))")
            // Fast start: from the first stall on the player waits for enough data by itself again,
            // and carries on playing once it has it (a stall with the wait off can leave it stopped).
            guard life.fastStart, let p = player, p.currentItem === item,
                  !p.automaticallyWaitsToMinimizeStalling else { return }
            p.automaticallyWaitsToMinimizeStalling = true
            if isPlaying, life.audioReady, !life.closed, !scrubbing, !dismissing { p.play() }
        }
        startPlayer(item: item, fastStart: life.fastStart)
        // The watchdog: a stream that shows nothing in 8 s is not going to beat a plain download.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard !life.closed, !life.firstFrameLogged, life.stream === asset else { return }
            streamFallback("no first frame in 8s")
        }
        return true
    }

    /// Remote switch for plan item 16: a streamed clip starts playing as soon as it can, instead of
    /// waiting for the player's estimate that it will not stall. Off by default; keep it only if
    /// the VSTREAM# stall lines do not rise.
    private static var fastStartEnabled: Bool { RemoteFeatures.value("videoFastStart", default: false) }

    private static func removeStallObserver(_ life: Lifetime) {
        if let o = life.stallObserver { NotificationCenter.default.removeObserver(o) }
        life.stallObserver = nil
    }

    /// Lets go of a streaming asset, whichever stream made it (each ignores the other's assets).
    private static func releaseStream(_ a: AVAsset) {
        ChatVideoStream.release(a)
        EncVideoStream.release(a)
    }

    /// Give up on the stream and load again as a full download. What arrived stays in the partial.
    @MainActor private func streamFallback(_ why: String) {
        let life = lifetime
        guard !life.closed, let asset = life.stream else { return }
        let ms = Int(Date().timeIntervalSince(life.openedAt) * 1000)
        ChatVideoStream.diag("fallback id=\(message.id) why=\(why) ms=\(ms)")
        life.itemStatus = nil
        Self.removeStallObserver(life)
        life.stream = nil
        life.noStream = true
        life.firstFrameLogged = false
        life.mode = "fallback"
        streaming = false
        if let o = timeObserver { player?.removeTimeObserver(o) }
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        if let i = interruptObserver { NotificationCenter.default.removeObserver(i) }
        pauseObservers.forEach { NotificationCenter.default.removeObserver($0) }
        timeObserver = nil; endObserver = nil; interruptObserver = nil; pauseObservers = []
        player?.pause()
        // A stream that never drew is not a window worth keeping (owner 2026-11-28).
        pip.detach(playerOf: player)
        player = nil
        firstFrameShown = false
        layerReady = false
        Self.releaseStream(asset)
        loadAttempt += 1   // `load` runs again, and this time downloads the whole clip
    }

    /// The first picture is on screen: one VSTREAM# line with the time since the tap.
    private func noteFirstFrame() {
        let life = lifetime
        guard !life.firstFrameLogged else { return }
        life.firstFrameLogged = true
        streaming = false
        // Fast start (item 16): playing now, so later stalls wait and resume the player's own way.
        if life.fastStart, let p = player, !p.automaticallyWaitsToMinimizeStalling {
            p.automaticallyWaitsToMinimizeStalling = true
        }
        refreshLocalURL()
        let ms = Int(Date().timeIntervalSince(life.openedAt) * 1000)
        ChatVideoStream.diag("firstframe id=\(message.id) mode=\(life.mode) ms=\(ms) preloaded=\(life.streamHeld)")
    }

    @MainActor private func startPlayer(_ url: URL) {
        startPlayer(item: AVPlayerItem(url: url))
    }

    @MainActor private func startPlayer(item: AVPlayerItem, fastStart: Bool = false) {
        // ⛔ ONE THING PLAYS AT A TIME. This screen sets the category and activates the session
        // directly, with no call check and no handover — and only ONE place in the whole app ever
        // pauses the voice player, which is not this one. So a note playing on the floating bar kept
        // playing underneath a video, both audible at once, and opening a video during a call took
        // the category out from under the call service.
        //
        // The broadcast that used to prevent this was removed on the reasoning that there is only one
        // player now. There are three: this, the gallery and the story player.
        VoiceNotePlayer.shared.pause()
        // ⛔ THE PLAYER FIRST, THE AUDIO SESSION OFF THE MAIN THREAD — 2026-09-28. The category and
        // `setActive(true)` ran here, on main, BEFORE the player existed: `setActive` renegotiates
        // the audio hardware (100-300ms, the voice player's own note measured it) and nothing could
        // be drawn meanwhile, which is the spinner he photographed. The player is built and on
        // screen at once now, so its first frame decodes while the session comes up, and `play()`
        // waits for the session exactly as the voice player's does.
        let p = AVPlayer(playerItem: item)
        p.defaultRate = speed   // a reload keeps the chosen speed
        // Speed plan item 16 (remote switch, off by default): start as soon as frames can play.
        if fastStart { p.automaticallyWaitsToMinimizeStalling = false }
        // Reopened from the floating window: carry on where it was (owner 2026-11-28).
        if let t = pip.takeResume(for: message.id) {
            p.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player = p
        refreshLocalURL()   // a downloaded clip is on disk by now
        let life = lifetime
        Task.detached(priority: .userInitiated) {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback { try? session.setCategory(.playback) }
            try? session.setActive(true)
            await MainActor.run {
                life.audioReady = true
                // Still open, still this viewer's clip, and nobody paused, started a scrub or began
                // dragging it closed (which pauses it) meanwhile. A poster still flying in waits:
                // the landing plays it (`arrival`).
                guard !life.closed, player === p, isPlaying, !scrubbing, !dismissing, arrival.landed else { return }
                p.play()
            }
        }
        duration = message.duration ?? 0
        // Smooth scrubber (a high-frequency observer); don't fight the user while scrubbing.
        timeObserver = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { time in
            if duration <= 0, let d = p.currentItem?.duration.seconds, d.isFinite { duration = d }
            guard !scrubbing else { return }
            // Perf audit 2026-11-11 M9: with the controls hidden nothing shows the time, and each
            // write re-ran this whole screen's body 20 times a second. Hidden, it keeps within a
            // second (so the bar is right the moment the controls come back, and the next tick
            // makes it exact); shown, every tick as before.
            guard showChrome || abs(time.seconds - current) >= 1 else { return }
            current = time.seconds
            progress = duration > 0 ? min(1, current / duration) : 0
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                             object: p.currentItem, queue: .main) { _ in
            // Theirs: the clip stops at its end, on its last frame; nothing loops.
            isPlaying = false
            refreshLocalURL()   // a streamed clip is whole on disk once it has played through
            // The hidden-controls ticks may be up to a second behind: the end is the end, so the
            // play button's replay-from-start check sees it.
            if duration > 0 { current = duration; progress = 1 }
        }
        // A call or another app's audio pauses AVPlayer by itself, but the screen kept showing it as
        // playing with the chrome hidden and no play button (2026-09-24 audit). Show it paused.
        interruptObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification,
                                                                   object: nil, queue: .main) { note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            isPlaying = false; showChrome = true
        }
        // The same for the other two ways the clip stops by itself: headphones taken out (AVPlayer
        // pauses when the route it played on goes away) and leaving the app (the system pauses a
        // video in a player layer). The screen kept the pause button up and the controls hidden,
        // with no play button, so the first tap on it only "paused" a clip already stopped.
        pauseObservers.forEach { NotificationCenter.default.removeObserver($0) }
        pauseObservers = [
            NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification,
                                                   object: nil, queue: .main) { note in
                guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                      AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable,
                      isPlaying else { return }
                player?.pause(); isPlaying = false; showChrome = true
            },
            NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                   object: nil, queue: .main) { _ in
                // Floating in Picture in Picture it plays on (owner 2026-11-28).
                guard isPlaying, !VideoPiP.shared.engaged else { return }
                player?.pause(); isPlaying = false; showChrome = true
            },
        ]
        // `isPlaying` is NOT forced on here any more: it opens true (autoplay), and a tap on the
        // play button while the clip was still arriving set it to what he wants. The audio task
        // above plays only when it is still true.
    }

    private func cleanup() {
        lifetime.closed = true
        holdTask?.cancel(); holdTask = nil
        lifetime.itemStatus = nil
        Self.removeStallObserver(lifetime)
        // Picture in Picture took this clip (owner 2026-11-28): the window keeps the player playing
        // and the stream's bytes coming; the keeper lets both go when its window closes.
        let floating = VideoPiP.shared.owns(player)
        if let a = lifetime.stream {
            if !lifetime.firstFrameLogged {
                let ms = Int(Date().timeIntervalSince(lifetime.openedAt) * 1000)
                ChatVideoStream.diag("closed before first frame id=\(message.id) ms=\(ms)")
            }
            lifetime.stream = nil
            if floating { VideoPiP.shared.onEnd = { Self.releaseStream(a) } } else { Self.releaseStream(a) }
        }
        if let o = timeObserver { player?.removeTimeObserver(o) }
        if let e = endObserver { NotificationCenter.default.removeObserver(e) }
        if let i = interruptObserver { NotificationCenter.default.removeObserver(i) }
        pauseObservers.forEach { NotificationCenter.default.removeObserver($0) }
        if !floating { player?.pause() }
        VideoPiP.shared.viewerClosed()
    }

    // MARK: - Picture in Picture (owner 2026-11-28)

    /// PiP for this clip: the device has it, no call holds the PiP window (a call's own window and
    /// audio come first), and the chat does not protect its media from capture. A view-once clip
    /// never floats.
    private var pipAllowed: Bool {
        VideoPiP.supported && !message.viewOnce
            && !ChatRestrictions.isOn(.noScreenshots, cid: cid)
            && !CallService.shared.isLive && GroupCallService.shared.activeCid == nil
            && !CallPiPController.shared.isSystemPiPActive
    }

    /// Float the clip in Picture in Picture and close the viewer once the window is up.
    /// owner 2026-11-28: "when the user taps back, it becomes PiP". The viewer stays until the
    /// window has started (the layer must be on screen for the start), then goes without its flight.
    /// - Parameter orClose: the back button's call: if PiP cannot start, close the usual way.
    /// - Returns: false when PiP is not possible now (nothing was done).
    @discardableResult
    private func startPiP(orClose: Bool) -> Bool {
        guard pipAllowed, pip.possible, !pipStarting, !dismissing, !lifetime.closed, player != nil else { return false }
        pipStarting = true
        // No turn upright first: a rotation under a starting window can stop it. Closing ends Full
        // Screen and the landscape allowance anyway (`onDisappear`).
        pip.start { ok in
            pipStarting = false
            guard !lifetime.closed else { return }
            // The window being up closes the viewer (`onChange(of: pip.active)`, which also turns
            // upright first when sideways); here only when that has not already run (review 2026-11-28).
            DiagLog.add("VPIP# reply ok=\(ok) closing=\(pipClosing)")
            if ok { if !pipClosing && !fullScreen && !isLandscape { pipClosing = true; closeForPiP() } }
            else if orClose { closeNormally() }
        }
        return true
    }
}

/// Hands back the controller that presents the screen it sits in (the PiP close's fallback).
private struct HostFinder: UIViewRepresentable {
    let found: (UIViewController) -> Void
    func makeUIView(context: Context) -> Probe { Probe(found: found) }
    func updateUIView(_ uiView: Probe, context: Context) {}

    final class Probe: UIView {
        let found: (UIViewController) -> Void
        init(found: @escaping (UIViewController) -> Void) {
            self.found = found
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }
        required init?(coder: NSCoder) { fatalError() }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            // The nearest controller up the chain that was presented (the cover's host).
            var r: UIResponder? = self
            while let next = r?.next {
                if let vc = next as? UIViewController, vc.presentingViewController != nil {
                    found(vc)
                    return
                }
                r = next
            }
        }
    }
}

// Plain AVPlayer layer (aspect-fit), no AVKit transport controls — a custom media-viewer surface.
private struct PlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    /// The layer has a picture (true: the poster underneath may go) or has none (false: keep it).
    var onReadyChange: (Bool) -> Void = { _ in }
    /// The layer itself, once, for Picture in Picture (owner 2026-11-28).
    var onLayer: (AVPlayerLayer) -> Void = { _ in }
    func makeUIView(context: Context) -> PlayerLayerUIView {
        let v = PlayerLayerUIView(player: player, onReadyChange: onReadyChange)
        let layer = v.avLayer
        // Next turn: not inside SwiftUI's view update (the keeper publishes state).
        DispatchQueue.main.async { onLayer(layer) }
        return v
    }
    func updateUIView(_ v: PlayerLayerUIView, context: Context) { v.setPlayer(player) }
}

private final class PlayerLayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    var avLayer: AVPlayerLayer { playerLayer }
    private var frameObservation: NSKeyValueObservation?
    init(player: AVPlayer, onReadyChange: @escaping (Bool) -> Void) {
        super.init(frame: .zero)
        // CLEAR, not black (2026-09-28): the poster under this view is what shows until the first
        // frame, and a black backing covered it with exactly the black screen he reported. The
        // viewer's own background is still black around the picture.
        backgroundColor = .clear
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        // When the first picture is really on screen, the poster underneath goes. "Not ready" is
        // reported too (owner 2026-11-28): a fresh layer starts empty, and the poster must be there.
        frameObservation = playerLayer.observe(\.isReadyForDisplay, options: [.initial, .new]) { layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in onReadyChange(ready) }
        }
    }
    required init?(coder: NSCoder) { fatalError("not implemented") }
    func setPlayer(_ p: AVPlayer) { if playerLayer.player !== p { playerLayer.player = p } }
}

/// The player's ••• menu (Speed, Save Video, Delete). Equatable on its plain values, so the playback
/// clock re-running the screen's body does not rebuild it: an open Speed submenu stays open until a
/// speed is picked (owner 2026-11-13, build 1187).
private struct PlayerMoreMenu: View, Equatable {
    static let showSpeed = false
    let speed: Float
    let canSave: Bool
    let canDelete: Bool
    var canMakeSticker = false
    let actions: Actions

    /// Closures are not compared: they always do the same thing for one open player.
    struct Actions {
        let setSpeed: (Float) -> Void
        let save: () -> Void
        let delete: () -> Void
        var makeSticker: () -> Void = {}
    }

    static func == (a: PlayerMoreMenu, b: PlayerMoreMenu) -> Bool {
        a.speed == b.speed && a.canSave == b.canSave && a.canDelete == b.canDelete
            && a.canMakeSticker == b.canMakeSticker
    }

    var body: some View {
        Menu {
            // A Picker in .menu style is the system's own submenu with a checkmark on the current
            // choice; it hands the pick straight to the player.
            // HIDDEN (owner 2026-11-14): Speed has its own button above the scrubber now.
            if Self.showSpeed {
                Picker(selection: Binding(get: { speed }, set: { actions.setSpeed($0) })) {
                    ForEach([Float(0.5), 1, 1.25, 1.5, 2], id: \.self) { s in
                        Text(VideoPlayerScreen.speedLabel(s)).tag(s)
                    }
                } label: {
                    Label("Speed  \(VideoPlayerScreen.speedLabel(speed))", systemImage: "gauge.with.dots.needle.67percent")
                }
                .pickerStyle(.menu)
            }
            if canSave {
                Button { actions.save() } label: { Label("Save Video", systemImage: "square.and.arrow.down") }
            }
            if canMakeSticker {
                // Right under Save Video, with our own sticker drawing.
                Button { actions.makeSticker() } label: {
                    Label { Text("Create Sticker") } icon: { Image("ic_sticker").renderingMode(.template) }
                }
            }
            if canDelete {
                Button(role: .destructive) { actions.delete() } label: { Label("Delete", systemImage: "trash") }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
    }
}

/// The speed closure, not compared: it always sets this player's speed.
private struct SpeedSetter { let run: (Float) -> Void }

/// The round speed button above the scrubber (owner 2026-11-14): a system Menu titled "Playback
/// Speed" with a check on the current one. Equatable for the same reason as `PlayerMoreMenu`: the
/// playback clock re-runs the screen's body many times a second, and a rebuilt Menu closes itself.
private struct PlayerSpeedMenu: View, Equatable {
    let speed: Float
    let setSpeed: SpeedSetter

    static func == (a: PlayerSpeedMenu, b: PlayerSpeedMenu) -> Bool { a.speed == b.speed }

    var body: some View {
        Menu {
            Section("Playback Speed") {
                // Inline, its own label empty: the section above is the one title.
                Picker(selection: Binding(get: { speed }, set: { setSpeed.run($0) })) {
                    ForEach([Float(0.5), 1, 1.5, 2], id: \.self) { s in
                        Text(VideoPlayerScreen.speedLabel(s)).tag(s)
                    }
                } label: { EmptyView() }
                .pickerStyle(.inline)
            }
        } label: {
            Image(systemName: "speedometer")
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.primary)
                .frame(width: 44, height: 44)
                .liquidGlass(Circle(), interactive: true)
                .contentShape(Circle())
        }
        .accessibilityLabel("Playback Speed")
    }
}

// MARK: - Picture in Picture for the video viewer

/// ⛔ PICTURE IN PICTURE (owner 2026-11-28: a PiP button, and "when the user taps back, it becomes
/// PiP"). One keeper for the whole app, because the window outlives the viewer that started it: the
/// viewer closes once the window is up, and the player and its layer live on here until the window
/// closes. A plain class, like `CallPiPController`, whose window it never takes (the viewer offers
/// PiP only with no call up, see `VideoPlayerScreen.pipAllowed`).
///
/// The audio session is the viewer's own `.playback` (set in `startPlayer` while it plays) and the
/// app already declares the `audio` background mode, which PiP needs. Nothing here changes the
/// session, so voice notes, calls and the music player set theirs as before.
///
/// Restore: with the viewer still open (the app was left while it played) the window hands back to
/// it. With the viewer gone there is nothing to hand back to, so the window just closes and the
/// clip stops.
final class VideoPiP: NSObject, ObservableObject {
    static let shared = VideoPiP()

    static var supported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// The window can start now (the layer has a picture and is on screen).
    @Published private(set) var possible = false
    /// The window is up (in any state, stashed at the edge too).
    @Published private(set) var active = false

    private var controller: AVPictureInPictureController?
    /// Held strongly: with the viewer gone, nothing else keeps the layer (and its player) alive.
    private var layer: AVPlayerLayer?
    private var possibleWatch: NSKeyValueObservation?
    private var startReply: ((Bool) -> Void)?
    private var starting = false
    /// The viewer that owns the layer is on screen.
    var viewerOpen = false
    /// Run once when the window has closed for good (the viewer's stream release).
    var onEnd: (() -> Void)?
    /// The clip the window shows, so its full-screen button can open the viewer again (owner
    /// 2026-11-28), and where to carry on from once it does.
    var reopenTarget: (message: Message, cid: String)?
    private var resume: (id: String, time: CMTime)?
    func takeResume(for id: String) -> CMTime? {
        guard let r = resume, r.id == id else { return nil }
        resume = nil
        return r.time
    }

    /// Starting or up: the viewer must not pause the clip for leaving the app.
    var engaged: Bool { active || starting || controller?.isPictureInPictureActive == true }

    /// This player is the one floating (or about to).
    func owns(_ player: AVPlayer?) -> Bool {
        guard let player, layer?.player === player else { return false }
        return engaged || startReply != nil
    }

    /// The viewer's layer is on screen. A different clip's window closes first.
    func attach(_ newLayer: AVPlayerLayer, autoStart: Bool) {
        guard Self.supported else { return }
        if layer === newLayer { controller?.canStartPictureInPictureAutomaticallyFromInline = autoStart; return }
        // The same clip rebuilt its layer while its window is up: keep the window.
        if engaged, layer?.player === newLayer.player { return }
        end(pausing: layer?.player !== newLayer.player)
        let c = AVPictureInPictureController(contentSource: AVPictureInPictureController.ContentSource(playerLayer: newLayer))
        c.delegate = self
        // Leaving the app while it plays floats it too (the system's own inline rule).
        c.canStartPictureInPictureAutomaticallyFromInline = autoStart
        controller = c
        layer = newLayer
        possibleWatch = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let v = c.isPictureInPicturePossible
            DispatchQueue.main.async {
                guard let self, self.controller === c else { return }
                self.possible = v
            }
        }
    }

    /// A stream that fell back drops its player; its controller goes with it (a new one comes with
    /// the next layer).
    func detach(playerOf player: AVPlayer?) {
        guard let player, layer?.player === player, !engaged else { return }
        end(pausing: false)
    }

    /// Start the window. `reply(true)` once it is up, `reply(false)` if it cannot start.
    func start(reply: @escaping (Bool) -> Void) {
        guard let c = controller, c.isPictureInPicturePossible, !c.isPictureInPictureActive else { reply(false); return }
        answerStart(false)   // never two waiting
        startReply = reply
        starting = true
        c.startPictureInPicture()
        // A start that never answers must not hold the close forever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.startReply != nil else { return }
            self.starting = self.controller?.isPictureInPictureActive == true
            self.answerStart(false)
        }
    }

    private func answerStart(_ ok: Bool) {
        let r = startReply
        startReply = nil
        r?(ok)
    }

    /// A viewer opened. A clip floating from a viewer that has closed stops first (one thing plays
    /// at a time, as `VideoPlayerScreen.startPlayer` says for voice notes).
    func viewerAppeared() {
        if !viewerOpen, controller != nil { end(pausing: true) }
        viewerOpen = true
    }

    /// Something else takes the sound (a voice note starts) or the account signs out: a clip still
    /// floating from a closed viewer stops (review 2026-11-28: it played on under a voice note and
    /// survived sign-out). A clip whose viewer is open is left to that viewer.
    func stopFloating() {
        guard !viewerOpen, controller != nil else { return }
        end(pausing: true)
    }

    /// The viewer closed. With no window up, everything goes now; with one up, at its close.
    func viewerClosed() {
        viewerOpen = false
        if !engaged && startReply == nil { end(pausing: false) }
    }

    /// Lets the window, the layer and the player go.
    private func end(pausing: Bool) {
        possibleWatch = nil
        if pausing { layer?.player?.pause() }
        if let c = controller {
            c.delegate = nil
            if c.isPictureInPictureActive { c.stopPictureInPicture() }
        }
        controller = nil
        layer = nil
        starting = false
        possible = false
        active = false
        answerStart(false)
        let done = onEnd
        onEnd = nil
        done?()
    }
}

extension VideoPiP: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { return }
        starting = true
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { controller.stopPictureInPicture(); return }
        starting = false
        active = true
        answerStart(true)
    }

    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        let ns = error as NSError
        DiagLog.add("VPIP# failed \(ns.domain) \(ns.code)")
        guard controller === self.controller else { return }
        starting = false
        active = false
        answerStart(false)
    }

    /// The window's restore button. The completion must be called exactly once: true only when the
    /// viewer is still there to take the clip back.
    func pictureInPictureController(_ controller: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler
                                    completionHandler: @escaping (Bool) -> Void) {
        guard controller === self.controller else { completionHandler(false); return }
        if viewerOpen { completionHandler(true); return }
        // ⛔ THE WINDOW'S FULL-SCREEN BUTTON OPENS THE VIDEO AGAIN (owner 2026-11-28, screenshot:
        // "when I click that button it is not going full"). The viewer that floated it is gone, so a
        // new one opens over whatever is on screen, at the same moment of the clip, and the window
        // closes into it. Nothing to reopen: the window just closes, as before.
        guard let target = reopenTarget else { completionHandler(false); return }
        if let t = layer?.player?.currentTime(), t.isValid { resume = (target.message.id, t) }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { Self.presentViewer(message: target.message, cid: target.cid) }
            completionHandler(true)
        }
    }

    /// Opens the video viewer over the top screen (the floating window's way back in).
    @MainActor private static func presentViewer(message: Message, cid: String) {
        guard let top = WebLink.topViewController() else { return }
        // The app root's look (KulanApp): a window opened outside the chat gets none of it, and its
        // buttons came up iOS blue (owner 2026-11-28, screenshot after the window's full-screen tap).
        let host = UIHostingController(rootView: VideoPlayerScreen(message: message, cid: cid)
            .toggleStyle(SystemGreenSwitch())
            .tint(.primary)
            .progressViewStyle(FariinSpinnerStyle()))
        host.modalPresentationStyle = .overFullScreen
        host.view.backgroundColor = .black
        top.present(host, animated: false)
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        guard controller === self.controller else { return }
        starting = false
        active = false
        // Viewer gone: the clip stops and everything goes (a turn later, out of AVKit's callback).
        guard !viewerOpen else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.controller === controller, !self.viewerOpen else { return }
            self.end(pausing: true)
        }
    }
}
