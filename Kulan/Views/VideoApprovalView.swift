import SwiftUI
import AVFoundation
import UIKit

// One clip in the (multi-)video editor: local url + poster thumb + duration (both straight from the picker).
struct ApprovalClip: Identifiable {
    let id = UUID()
    /// The photo library id this clip came from, so removing it here can untick it in the picker.
    /// nil for anything that was not picked from the library.
    var assetId: String? = nil
    let url: URL
    var thumb: UIImage?
    var duration: Double
}

// Pre-send video editor (parity with the image editor): plays the picked video (looping within the
// trimmed range, tap to play/pause) with a Photos-style TRIM filmstrip (drag the two handles to cut the
// start/end), a caption field, and Send. On Send it exports just the trimmed range (or sends the original
// untouched if nothing was trimmed).
//
// MULTI-VIDEO MODE (user spec, reference screenshot): the SAME page — identical zoom, HD button, trim
// strip, caption, spacing — plus a horizontal THUMBNAIL RAIL at the canvas's bottom-right showing every
// selected video (duration badge, blue border on the current one, X to remove it). Tapping a thumb
// switches the editor to that clip; each clip keeps its own trim. Send exports every clip.
struct VideoApprovalView: View {
    // Per-clip trim state, stashed when switching clips so every video keeps its own cut.
    private struct ClipTrim {
        var duration: Double
        var trimStart: Double
        var trimEnd: Double
        var videoSize: CGSize
        var thumbnails: [UIImage]
    }

    @State private var clipList: [ApprovalClip]
    /// Removed here → deselect there (see MediaApprovalView.onRemove).
    var onRemove: (String) -> Void = { _ in }
    @State private var current = 0
    @State private var stash: [UUID: ClipTrim] = [:]
    let onSend: (_ finalURL: URL, _ caption: String, _ hd: Bool) -> Void
    let onSendMulti: ((_ finalURLs: [URL], _ caption: String, _ hd: Bool) -> Void)?
    /// Set: the caption bar offers the view-once toggle (owner 2026-11-29, photos had it, videos
    /// did not). A view-once clip carries no caption, as a view-once photo. Single clip only.
    private(set) var onSendViewOnce: ((_ finalURL: URL, _ hd: Bool) -> Void)? = nil
    @State private var viewOnce = false

    /// Offers view-once on this page; `send` gets the clip when the toggle is on.
    func viewOnceSend(_ send: @escaping (_ finalURL: URL, _ hd: Bool) -> Void) -> Self {
        var copy = self
        copy.onSendViewOnce = send
        return copy
    }
    /// Remote flag `viewOnceVideo` (default off): no toggle, and so never a view-once clip, until
    /// Android plays a view-once video as view-once.
    private var offersViewOnce: Bool {
        onSendViewOnce != nil && onSendMulti == nil && ConfigClient.bool(ConfigClient.K.viewOnceVideo) && AppFeature.on(.viewOnce)
    }
    // false when presented OVER the media sheet: the caller closes the sheet (whole stack, one motion);
    // self-dismissing first flashed the sheet for a beat before it closed.
    let selfDismissOnSend: Bool
    @Environment(\.dismiss) private var dismiss

    // ⛔ OUT OF THE TILE AND BACK — owner 2026-10-14: "when I tap a video it is the old design,
    // coming from the bottom". Same as the photo editor: opened from an attach tile, a still of the
    // video flies out of the tile onto `restRect`, the tools fade in during the flight (`arrival`),
    // and X / a drag down fly it back through `MediaDismissHost`. Nil keeps the plain cover.
    private let singleKey: String?
    private let singlePoster: UIImage?
    /// Several clips opened out of an attach tile: the fly-home follows whichever clip is showing.
    private let clipsFromAttach: Bool
    private var sourceKey: String? {
        guard clipsFromAttach else { return singleKey }
        return clipList.indices.contains(current) ? clipList[current].assetId.map { MediaOpenRects.key(.attach, $0) } : nil
    }
    private var poster: UIImage? {
        guard clipsFromAttach else { return arrival.image ?? singlePoster }   // the sharper one, when it came
        return clipList.indices.contains(current) ? clipList[current].thumb : nil
    }
    @ObservedObject private var arrival: EditorArrival
    private var arrived: Bool { arrival.landed }
    @State private var dismissing = false   // a close is flying: the live video hidden, the copy shows it
    @State private var closeToken = 0       // bump: MediaDismissHost runs the X as a fly-home
    @State private var chromeShown = false

    // Single video (the existing call sites, unchanged).
    init(url: URL, onSend: @escaping (_ finalURL: URL, _ caption: String, _ hd: Bool) -> Void,
         selfDismissOnSend: Bool = true,
         sourceKey: String? = nil, poster: UIImage? = nil,
         arrival: EditorArrival = EditorArrival(landed: true)) {
        _clipList = State(initialValue: [ApprovalClip(url: url, thumb: nil, duration: 0)])
        self.onSend = onSend
        self.onSendMulti = nil
        self.selfDismissOnSend = selfDismissOnSend
        self.singleKey = poster == nil ? nil : sourceKey   // nothing to fly without a still
        self.singlePoster = poster
        self.clipsFromAttach = false
        self.pendingLoad = nil
        _arrival = ObservedObject(wrappedValue: arrival)
    }

    /// Opened out of an attach tile before its file is here (owner 2026-10-14, the same recipe as the
    /// photo: the reference picker flies the poster and builds no player until it is needed). The
    /// poster stands in on the page; the player is built the moment `load` says the library's file
    /// can be played; our copy, when it is made, is what Send uses.
    init(pending load: AttachVideoLoad,
         onSend: @escaping (_ finalURL: URL, _ caption: String, _ hd: Bool) -> Void,
         selfDismissOnSend: Bool = true,
         sourceKey: String? = nil, poster: UIImage? = nil,
         arrival: EditorArrival = EditorArrival(landed: true)) {
        _clipList = State(initialValue: [ApprovalClip(url: Self.placeholderURL, thumb: poster, duration: 0)])
        _clipReady = State(initialValue: false)
        self.onSend = onSend
        self.onSendMulti = nil
        self.selfDismissOnSend = selfDismissOnSend
        self.singleKey = poster == nil ? nil : sourceKey
        self.singlePoster = poster
        self.clipsFromAttach = false
        self.pendingLoad = load
        _arrival = ObservedObject(wrappedValue: arrival)
    }

    // Multiple videos → the same editor with the thumbnail rail.
    init(clips: [ApprovalClip], onSendMulti: @escaping (_ finalURLs: [URL], _ caption: String, _ hd: Bool) -> Void,
         selfDismissOnSend: Bool = true, onRemove: @escaping (String) -> Void = { _ in },
         start: Int = 0, arrival: EditorArrival? = nil) {
        _clipList = State(initialValue: clips)
        // Opened on the tapped clip (owner 2026-10-14), not always the first.
        _current = State(initialValue: clips.indices.contains(start) ? start : 0)
        self.onSend = { _, _, _ in }
        self.onSendMulti = onSendMulti
        self.selfDismissOnSend = selfDismissOnSend
        self.onRemove = onRemove
        self.singleKey = nil
        self.singlePoster = nil
        self.clipsFromAttach = arrival != nil
        self.pendingLoad = nil
        _arrival = ObservedObject(wrappedValue: arrival ?? EditorArrival(landed: true))
    }

    /// The file still arriving, for an editor opened on its poster (see `init(pending:)`).
    private let pendingLoad: AttachVideoLoad?
    /// False while the clip's url is `placeholderURL`: no player is built, the poster stands in.
    @State private var clipReady = true
    /// Our own copy of a pending file, preferred by Send over the library's url.
    @State private var sendFile: URL?
    /// What a pending clip carries until its file is known. Never opened: `clipReady` gates it.
    static let placeholderURL = URL(fileURLWithPath: "/dev/null")
    private var sendURL: URL { sendFile ?? activeURL }
    private func isTall(_ s: CGSize) -> Bool { s.width > 0 && s.height >= s.width * (16.0 / 9.0) - 1 }

    /// The last measured height of the bottom controls, so the open can land before this screen
    /// exists to measure them. Kept across launches (per text size), as the photo editor's is: an
    /// in-memory guess made the first open of every run land off and jump.
    /// Fallback = the block's own arithmetic: 10 above the strip + strip 40 + 16 + caption bar 40.
    private static var lastControlsH: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: controlsKey)
            return v > 0 ? v : 10 + 40 + 16 + 40
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: controlsKey) }
    }
    private static var controlsKey: String {
        "videoEditor.controlsH.v2.\(UIApplication.shared.preferredContentSizeCategory.rawValue)"
    }

    /// ⛔ THE PHOTO EDITOR'S SIZES — owner 2026-10-15: "the image editor looks good now; the video one
    /// too, same sizes". The same numbers as `ChatImageEditor`: the top row on the safe-area top (20pt
    /// in), the video 11pt under it (between the bars, never under the X), 10pt above the trim strip,
    /// 16pt from the strip to the caption bar, the caption bar on the safe-area bottom, rows 26pt in
    /// on the left and 8pt on the right.
    static let topChromeH: CGFloat = ChatImageEditor.topChromeH
    private static let videoStripGap: CGFloat = 10
    private static let stripCaptionGap: CGFloat = 16
    private static let barLeading: CGFloat = 26
    private static let barTrailing: CGFloat = 8

    /// Where the video sits at rest, in window coordinates: the safe-area box minus the bottom
    /// controls (the `safeAreaInset`), the video aspect-fit inside, as `.resizeAspect` draws it.
    static func restRect(_ video: CGSize, controlsH: CGFloat? = nil) -> CGRect? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return nil }
        let inset = window.safeAreaInsets, b = window.bounds
        let width = b.width - inset.left - inset.right
        let height = max(0, b.height - inset.top - inset.bottom - topChromeH - (controlsH ?? lastControlsH))
        return mediaFitRect(video, in: CGRect(x: inset.left, y: inset.top + topChromeH, width: width, height: height))
    }
    @State private var controlsH: CGFloat = VideoApprovalView.lastControlsH

    /// The video area's height at rest (keyboard down): the safe box minus the top row and the bottom
    /// controls, as `restRect` measures it. nil when there is no window to measure.
    private var restVideoHeight: CGFloat? {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return nil }
        let inset = window.safeAreaInsets
        return max(0, window.bounds.height - inset.top - inset.bottom - Self.topChromeH - controlsH)
    }

    /// No zoom-out first (owner 2026-10-14, as the photo editor): a zoomed X lifts off the zoomed
    /// rect (`zoomedRect`). The keyboard still goes down first, or the close is refused.
    private func close() {
        // Refused while Send is exporting (as the drag-down is, `canBegin`): the X closed the
        // screen, then the export finished and sent the video anyway.
        guard !exporting else { return }
        guard sourceKey != nil else { dismiss(); return }
        closeFlag.buttonClose = true
        guard captionFocused else { closeToken += 1; return }
        captionFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { closeToken += 1 }
    }
    @State private var closeFlag = ZoomRectProbe()   // only its buttonClose flag is used here

    /// Where the zoomed video is drawn: `scaleEffect` about the rest rect's centre (the view's frame
    /// is centred on it in both layouts), then `offset` by the pan.
    private func zoomedRect(_ rest: CGRect) -> CGRect {
        let z = max(1, zoom)
        let w = rest.width * z, h = rest.height * z
        return CGRect(x: rest.midX - w / 2 + pan.width, y: rest.midY - h / 2 + pan.height, width: w, height: h)
    }

    /// The pan, kept so the zoomed video's edge cannot leave its rest rect (it could be dragged
    /// clean off screen): at most (zoom - 1) * size / 2 each way. Zero at fit.
    private func clampedPan(_ p: CGSize, zoom z: CGFloat) -> CGSize {
        guard z > 1 else { return .zero }
        let size = videoSize.width > 0 ? videoSize : (poster?.size ?? .zero)
        guard size.width > 0, size.height > 0,
              let r = Self.restRect(size, controlsH: controlsH) else { return p }
        let mx = (z - 1) * r.width / 2, my = (z - 1) * r.height / 2
        return CGSize(width: min(mx, max(-mx, p.width)), height: min(my, max(-my, p.height)))
    }

    private var activeURL: URL { clipList[current].url }
    private var activeClipId: UUID { clipList[current].id }

    @State private var caption = AttachDraftCaption.text
    @State private var playing = false   // PAUSED by default — plays only when the user taps play (user request)
    @State private var hd = false
    @FocusState private var captionFocused: Bool

    // Pinch-to-zoom + pan on the video preview (1×…4×), like the photo viewer.
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var pan: CGSize = .zero
    @GestureState private var drag: CGSize = .zero

    // Trim state
    @State private var videoSize: CGSize = .zero   // natural (rotation-corrected) size → tall-video rounding
    @State private var duration: Double = 0
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double = 0
    @State private var thumbnails: [UIImage] = []
    @State private var scrubTime: Double? = nil   // non-nil while dragging a handle → seek preview
    /// Live playback position (seconds) → scrubber line. Written at 20 Hz while playing, so it is a
    /// class held in `@State` (NOT `@StateObject`, which would subscribe this whole screen): only
    /// `ApprovalTrimHost` observes it, so the caption field and glass no longer redraw on every tick.
    /// The story editor's `TrimPlayheadBox`, same reason.
    @State private var playhead = TrimPlayheadBox()
    @State private var draggingPlayhead = false
    @State private var exporting = false
    @State private var sent = false   // see send()
    /// A trimmed export failed: asks before sending the untrimmed original (it was sent silently).
    @State private var exportFailed = false
    @State private var sendFull: (() -> Void)?

    private let stripHeight: CGFloat = 40   // 40px trim strip (user request)
    private let handleW: CGFloat = 12
    private let minDuration: Double = 1   // keep at least ~1s

    private var trimmed: Bool { duration > 0 && (trimStart > 0.05 || trimEnd < duration - 0.05) }
    // 9:16 or taller → long-portrait presentation (rounded corners on the video itself).
    // Until the track's size loads, the poster's size stands in, so a tall clip opened from a tile
    // is laid out tall from the first frame.
    private var tallSize: CGSize { videoSize.width > 0 ? videoSize : (poster?.size ?? .zero) }
    private var isTallVideo: Bool { isTall(tallSize) }

    // ⛔ ALWAYS DARK — owner 2026-10-17: the editor sits on black, and in light mode its glass buttons, tool
    // row and caption bar drew light grey. The whole editor resolves as dark whatever the phone is set to.
    var body: some View { editorScreen.environment(\.colorScheme, .dark) }

    @ViewBuilder private var editorScreen: some View {
        ZStack {
            // While the still flies, its own black backdrop (under this cover) is the background.
            Color.black.ignoresSafeArea().opacity(arrived ? 1 : 0)
            // Same layout as the image editor: the video aspect-FITS the area BETWEEN the chrome (the
            // top bar + trim strip + caption, reserved by safeAreaInset below) instead of filling the
            // whole screen behind them — fully visible / zoomed-out, letterboxed on black, rounded
            // corners. (Was .ignoresSafeArea() → edge-to-edge full screen.)
            // The white playhead line tracks the player's REAL current time during playback (Bug 1/2 fix):
            // the periodic time observer reports the position every 0.05s and we write it to `playhead`,
            // so the line glides frame-by-frame in sync with the video instead of sitting frozen near the
            // left handle. While the user is dragging a handle/the playhead, `scrubTime` owns the position,
            // so we ignore player time then (no fight between the seek-preview and the observer).
            Group {
                let base = TrimmingPlayerView(url: activeURL, playing: $playing, start: trimStart, end: max(trimStart + 0.1, trimEnd),
                                              scrubTime: scrubTime,
                                              restAt: { min(max(playhead.seconds, trimStart), trimEnd) },
                                              onTime: { t in if scrubTime == nil { playhead.seconds = t } },
                                              onExternalPause: { playing = false })
                    .id(activeClipId)   // switching clips rebuilds the player (the UIView holds its url)
                    // Opened out of a tile: the still that flew in waits UNDER the player, fitted the
                    // same way, so the hand-over never shows black while the first frame decodes.
                    .background {
                        if let poster {
                            Image(uiImage: poster).resizable().scaledToFit()
                        }
                    }
                if !clipReady {
                    posterStandIn   // the file cannot be played yet (see `pendingLoad`)
                } else {
                    // LONG PORTRAIT (9:16+, user spec): the view takes the video's own fitted rect and the
                    // ROUNDED CORNERS hug the video itself; standard ratios fill the area as before.
                    // ONE view for both layouts: the size loads after the player exists, so an if/else
                    // here rebuilt the player (a second AVPlayer, a first-frame flash, a restart) when a
                    // tall clip's size arrived. Only the layout's ratio and the corner radius change now.
                    VideoFitLayout(ratio: isTallVideo ? tallSize.width / tallSize.height : nil) { base }
                        .clipShape(RoundedRectangle(cornerRadius: isTallVideo ? 22 : 0, style: .continuous))
                }
            }
                .scaleEffect(max(1, zoom * pinch))
                .offset(x: pan.width + drag.width, y: pan.height + drag.height)
                .opacity(dismissing || !arrived ? 0 : 1)   // the flying still stands in for it
                // ⛔ THE VIDEO STAYS PUT WHILE THE CAPTION IS TYPED (owner 2026-11-13: "when I open the
                // keyboard the video jumps to the bottom"). The video fitted the space above the
                // caption bar, which the keyboard shrinks, so it shrank and moved down. With the
                // keyboard up it keeps its rest height, anchored at the top, and the keyboard covers
                // its lower part. Zoom (pinch) is unchanged.
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // ⛔ REVERSED (owner 2026-11-14, build 1187 screenshot): with the rest height kept, the
                // keyboard covered the video's lower half and only the play button moved. He wants the
                // video to zoom out and move up into the space above the caption bar, so it now fits
                // that space while typing, the same as at rest. `restVideoHeight` is kept, unused.
                .padding(.top, Self.topChromeH)   // below the top row, as the photo editor
                // The flexible frame takes exactly the space above the keyboard; the fixed-height video
                // inside overflows it downward (top-aligned, not clipped), so it stays put under the keys.
                // ⛔ NOT .ignoresSafeArea(.keyboard) (owner 2026-11-13, build 1174: with it the caption
                // bar stayed under the keyboard, the whole screen stopped avoiding the keys).
                // ⛔ minHeight: 0 IS THE FIX (owner 2026-11-13, build 1187: caption bar still under the
                // keyboard). A frame with only maxHeight takes its CHILD's height when the child is
                // taller, so the rest-height video made this frame (and the whole ZStack) taller than the
                // space above the keyboard and pushed the safeAreaInset caption bar down under the keys.
                // With min AND max set, the frame takes exactly the proposed space; the video overflows it.
                .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                .contentShape(Rectangle())   // NO rounded corners on the frame (user request)
                .gesture(
                    MagnificationGesture()
                        .updating($pinch) { v, s, _ in s = v }
                        .onEnded { v in zoom = min(4, max(1, zoom * v)); pan = clampedPan(pan, zoom: zoom) }
                )
                .simultaneousGesture(
                    zoom > 1 ? DragGesture().updating($drag) { v, s, _ in s = v.translation }
                        .onEnded { v in
                            pan = clampedPan(CGSize(width: pan.width + v.translation.width,
                                                    height: pan.height + v.translation.height), zoom: zoom)
                        } : nil
                )
                // ⛔ NO DOUBLE TAP WHILE TYPING (owner 2026-11-15: "tap empty area to close the
                // keyboard is slow"). A single tap that shares a view with a double tap waits ~0.3 s
                // to rule the second tap out. With the keyboard up the double tap is removed, so the
                // tap that closes it fires at once.
                .gesture(captionFocused ? nil : TapGesture(count: 2).onEnded {
                    withAnimation(.easeInOut(duration: 0.2)) { zoom = zoom > 1 ? 1 : 2; if zoom <= 1 { pan = .zero } }
                })
                .onTapGesture { if captionFocused { captionFocused = false } else { playing.toggle() } }
                // SWIPE between clips (user report: the mixed editor pages by swipe, this one only via
                // rail taps). Horizontal-dominant swipe at rest switches clip; disabled while zoomed
                // (the pan owns the drag there) and for single clips.
                .simultaneousGesture(
                    max(1, zoom * pinch) > 1.01 || clipList.count < 2 ? nil : DragGesture(minimumDistance: 30)
                        .onEnded { g in
                            let dx = g.translation.width, dy = g.translation.height
                            guard abs(dx) > abs(dy) * 1.5, abs(dx) > 60 else { return }
                            let next = dx < 0 ? current + 1 : current - 1
                            guard clipList.indices.contains(next) else { return }
                            withAnimation(.easeInOut(duration: 0.2)) { switchTo(next) }
                        }
                )
            if !playing && scrubTime == nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 66)).foregroundStyle(.white.opacity(0.85))
                    // Owner 2026-11-15: centred on the VIDEO, not the screen. The video sits below
                    // the top row (`topChromeH`), so the button takes the same top padding.
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, Self.topChromeH)
                    .allowsHitTesting(false)
                    .opacity(dismissing ? 0 : 1)   // a close hides it at once, as before
                    .animation(.easeInOut(duration: 0.15)) { $0.opacity(chromeOpacity) }
            }
            // Play tapped before the file was playable: it starts the moment the player exists.
            // Both spinners centred on the VIDEO, as the play button (it sits `topChromeH` down).
            if playing && !clipReady {
                ProgressView().tint(.white).scaleEffect(1.3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.top, Self.topChromeH)
                    .allowsHitTesting(false)
            }
            if exporting {
                ZStack {
                    Color.black.opacity(0.4).ignoresSafeArea()
                    ProgressView().tint(.white).scaleEffect(1.3)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.top, Self.topChromeH)
                }
            }
        }
        // Top bar FLOATS over the video (X · HD) instead of sitting on a black band above it — the
        // video extends up to the top, no black "header". Only the bottom chrome insets the video.
        .overlay(alignment: .top) { topBar.animation(.easeInOut(duration: 0.15)) { $0.opacity(chromeOpacity) } }
        // Thumbnail RAIL (multi-video only): bottom-right of the canvas, above the trim strip — the
        // reference position. Hidden while the caption keyboard is up (the strip area is reclaimed).
        .overlay(alignment: .bottomTrailing) {
            if clipList.count > 1 && !captionFocused { thumbRail }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            bottomControls
                .animation(.easeInOut(duration: 0.15)) { $0.opacity(chromeOpacity) }
                .background(
                    GeometryReader { g in
                        Color.clear
                            .onAppear { if !captionFocused { controlsH = g.size.height; Self.lastControlsH = g.size.height } }
                            .onChange(of: g.size.height) { _, h in if !captionFocused { controlsH = h; Self.lastControlsH = h } }
                    }
                )
        }
        .overlay {
            if let sourceKey, let poster {
                MediaDismissHost(
                    // The X may start zoomed; a drag still needs fit (zoomed, it pans the video).
                    canBegin: { arrived && !captionFocused && !exporting && (zoom <= 1.01 || closeFlag.buttonClose) },
                    media: {
                        let size = videoSize.width > 0 ? videoSize : poster.size
                        guard let r = Self.restRect(size, controlsH: controlsH) else { return nil }
                        return (zoom > 1.01 ? zoomedRect(r) : r, poster)
                    },
                    onHideContent: { hide in
                        dismissing = hide
                        if hide { playing = false }
                    },
                    targetRect: { MediaOpenRects.liveRect(sourceKey) },
                    targetId: { sourceKey },
                    clipRect: { MediaOpenRects.attachClipRect },
                    clipTopCornerRadius: AttachSheetController.topCornerRadius,
                    closeToken: closeToken,
                    onDismiss: {
                        // The copy IS the animation, so the cover goes without its own slide.
                        MediaPresentGate.noteDismissed()
                        withoutPresentationAnimation { dismiss() }
                    },
                    copyFromMediaFrame: true)   // lift off where the video is drawn, above the tools
            }
        }
        .onAppear {
            // One hop, so the fade runs outside the no-animation transaction that presented the cover.
            // A file still arriving (see `pendingLoad`): the player is built when it can be played,
            // and our copy, when made, is what Send uses. Either may already be here.
            if let pendingLoad {
                pendingLoad.onPlayback = { url in
                    guard !clipReady, let first = clipList.first else { return }
                    clipList[0] = ApprovalClip(assetId: first.assetId, url: url, thumb: first.thumb, duration: 0)
                    clipReady = true
                }
                pendingLoad.onFile = { sendFile = $0 }
            }
            if sourceKey != nil, !chromeShown {
                // No withAnimation: it also animated the cover's first layout, sliding the tools up
                // from the bottom (owner 2026-10-14). Only the scoped opacities below animate.
                DispatchQueue.main.async { chromeShown = true }
            }
        }
        .onDisappear { if sourceKey != nil { MediaPresentGate.noteClosed() } }
        .darkAlert("Couldn't prepare the trimmed video. Send the full video?",
                   isPresented: $exportFailed,
                   actions: [
                    .cancel { sendFull = nil; sent = false },   // the screen stays open, Send works again
                    .confirm("Send Full Video") { let run = sendFull; sendFull = nil; run?() },
                   ])
        // Nothing is tappable until the still has landed.
        .allowsHitTesting(arrived)
        .task(id: activeClipId) { if clipReady { await loadVideoIfNeeded() } }
    }

    /// The tools fade in over 0.15s when opened out of a tile (the reference picker's interface fade).
    private var chromeOpacity: Double { sourceKey == nil || chromeShown ? 1 : 0 }

    // MARK: - Thumbnail rail (multi-video)

    private var thumbRail: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(clipList.enumerated()), id: \.element.id) { i, clip in
                    railThumb(i, clip)
                }
            }
            .padding(.top, 10)      // room for the X badge poking above the current thumb
            .padding(.trailing, 10)
            .padding(.leading, 4)
        }
        .frame(maxWidth: 252)       // ~4 of the 48px thumbs; more scroll horizontally
        .padding(.trailing, 8)
        .padding(.bottom, 10)
    }

    @ViewBuilder private func railThumb(_ i: Int, _ clip: ApprovalClip) -> some View {
        let isCurrent = i == current
        Button { switchTo(i) } label: {
            ZStack(alignment: .bottomLeading) {
                Group {
                    if let t = railImage(clip) {
                        Image(uiImage: t).resizable().scaledToFill()
                    } else {
                        Color.gray.opacity(0.3)
                    }
                }
                .frame(width: 48, height: 48)   // 48px thumbs (user spec 2026-07-14: "make small";
                                                // matches the mixed pager's rail)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                // Duration badge (reference look: small dark capsule, bottom-left).
                Text(railDuration(clip))
                    .font(.system(size: 9, weight: .semibold)).foregroundStyle(.white)
                    .padding(.horizontal, 4).padding(.vertical, 1.5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(3)
            }
            .overlay {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(hex: 0x3DA1FD), lineWidth: 2.5)
                }
            }
            .overlay(alignment: .topTrailing) {
                // X on the CURRENT thumb removes that video from the batch (reference behavior).
                if isCurrent && clipList.count > 1 {
                    Button { removeClip(i) } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(.black.opacity(0.72), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .offset(x: 7, y: -7)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func railImage(_ clip: ApprovalClip) -> UIImage? {
        clip.thumb ?? stash[clip.id]?.thumbnails.first ?? (clip.id == activeClipId ? thumbnails.first : nil)
    }

    private func railDuration(_ clip: ApprovalClip) -> String {
        let d: Double = {
            if clip.id == activeClipId, duration > 0 { return trimEnd - trimStart }
            if let s = stash[clip.id] { return s.trimEnd - s.trimStart }
            return clip.duration
        }()
        let s = Int(max(0, d).rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - Clip switching

    private func stashCurrent() {
        // Not before the filmstrip is in: a stash with no thumbnails (switched away mid-load) came
        // back with duration > 0, so the load was skipped and that clip never showed its trim strip.
        // Nothing can be trimmed before the strip shows, so no cut is lost.
        guard duration > 0, !thumbnails.isEmpty else { return }
        stash[activeClipId] = ClipTrim(duration: duration, trimStart: trimStart, trimEnd: trimEnd,
                                       videoSize: videoSize, thumbnails: thumbnails)
    }

    private func switchTo(_ i: Int) {
        guard i != current, clipList.indices.contains(i) else { return }
        stashCurrent()
        playing = false
        scrubTime = nil
        zoom = 1; pan = .zero
        current = i
        restoreOrReset(clipList[i].id)
    }

    private func restoreOrReset(_ id: UUID) {
        if let s = stash[id] {
            duration = s.duration; trimStart = s.trimStart; trimEnd = s.trimEnd
            videoSize = s.videoSize; thumbnails = s.thumbnails
        } else {
            duration = 0; trimStart = 0; trimEnd = 0
            videoSize = .zero; thumbnails = []
        }
        playhead.seconds = trimStart
        // duration == 0 → the .task(id:) reload fetches this clip's metadata + filmstrip.
    }

    private func removeClip(_ i: Int) {
        guard clipList.count > 1, clipList.indices.contains(i) else { return }
        if let aid = clipList[i].assetId { onRemove(aid) }
        stash.removeValue(forKey: clipList[i].id)
        clipList.remove(at: i)
        if i == current {
            let next = min(i, clipList.count - 1)
            current = next
            playing = false
            zoom = 1; pan = .zero
            restoreOrReset(clipList[next].id)
        } else if i < current {
            current -= 1
        }
    }

    private var topBar: some View {
        HStack {
            Button { close() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44).liquidGlass(Circle(), interactive: true).contentShape(Circle())
            }
            .buttonStyle(.plain)
            Spacer()
            if trimmed {
                Text(trimLabel).font(.system(size: 13, weight: .semibold)).foregroundStyle(.primary)
                    .padding(.horizontal, 12).frame(height: 32).liquidGlass(Capsule(), interactive: false)
            }
            // HD toggle (top-right) — 1080p when on, else 720p (matches the photo editor's HD).
            Button { hd.toggle() } label: {
                Text("HD").font(.system(size: 13, weight: .bold))
                    .foregroundStyle(hd ? Color(hex: 0x3DA1FD) : .primary)
                    .frame(width: 44, height: 44).liquidGlass(Circle(), interactive: true).contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
        .frame(height: 44)
        .padding(.horizontal, 20)
    }

    @ViewBuilder private var bottomControls: some View {
        VStack(spacing: 0) {
            // Trim bar HIDES while the caption keyboard is up (user request; matches the multi pager) —
            // typing needs the space, and trimming while typing isn't a real flow.
            // Owner 2026-11-15: closing the caption keyboard was slow. The strip was REMOVED while
            // typing and rebuilt (every filmstrip thumb, the handles) in the same frame the keyboard
            // started down. It now stays mounted and only folds to zero height and fades.
            Group {
                if !thumbnails.isEmpty && duration > 0 {
                    // Owner 2026-10-14: the trim bar arrives the way the caption bar does, a 0.15s
                    // fade in place. It popped in when its filmstrip finished loading.
                    trimStrip.transition(.opacity)
                } else {
                    // RESERVE the strip's slot while the filmstrip loads: the strip appearing LATE grew
                    // the bottom inset after the first frame, so the video fitted BIG first and re-fitted
                    // smaller a beat later (the "zoom out is coming late" report). The image editor never
                    // did this because its chrome height is known synchronously — now this one is too.
                    Color.clear.frame(height: stripHeight)
                }
            }
            .frame(height: captionFocused ? 0 : nil, alignment: .top)
            .opacity(captionFocused ? 0 : 1)
            .allowsHitTesting(!captionFocused)
            // ⛔ NO .clipped() (owner 2026-11-15, build with 29992d6c6: "trim bar I see only half").
            // The strip's frame and handles draw past its own box; clipping cut them off. Folded
            // and at opacity 0 while typing, it shows nothing and takes no touches without a clip.
            .padding(.bottom, captionFocused ? 0 : Self.stripCaptionGap)   // was the VStack's spacing
            captionBar
        }
        .padding(.top, captionFocused ? 0 : Self.videoStripGap)
        .padding(.bottom, captionFocused ? 8 : 0)   // on the safe-area bottom, a little air over the keyboard
        .animation(.easeInOut(duration: 0.2), value: captionFocused)
        .animation(.easeInOut(duration: 0.15), value: thumbnails.isEmpty || duration <= 0)
    }

    // THE shared trimmer (VideoTrimStrip) — one implementation for the single editor AND the multi
    // pager, so every trim fix lands everywhere at once.
    private var trimStrip: some View {
        ApprovalTrimHost(playhead: playhead, duration: duration, thumbnails: thumbnails,
                         trimStart: $trimStart, trimEnd: $trimEnd, scrubTime: $scrubTime,
                         playing: $playing, draggingPlayhead: $draggingPlayhead,
                         stripHeight: stripHeight, handleW: handleW, minDuration: minDuration)
            .padding(.leading, Self.barLeading)   // the caption row's extent (photo editor sizes)
            .padding(.trailing, Self.barTrailing)
    }

    private var captionBar: some View {
        HStack(alignment: .bottom, spacing: 10) {
            // The view-once toggle sits in the caption capsule, as in the photo editor; with it on
            // the field reads "View Once Media" (a view-once clip has no caption).
            HStack(alignment: .bottom, spacing: 8) {
                if offersViewOnce && viewOnce {
                    Text("View Once Media")
                        .foregroundStyle(Color(.systemGray3))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, 9)
                } else {
                    TextField("", text: $caption, prompt: Text("Add a caption…").foregroundColor(Color(.systemGray3)),
                              axis: .vertical)
                        // One line with the keyboard down (owner 2026-11-02); with it up it grows to ~7 lines then scrolls
                        .lineLimit(captionFocused ? 1...7 : 1...1)
                        .foregroundStyle(.primary).focused($captionFocused)
                            .onChange(of: caption) { _, v in if v.count > Limits.captionMaxChars { caption = String(v.prefix(Limits.captionMaxChars)) } }
                        .padding(.vertical, 9)
                }
                if offersViewOnce {
                    Button {
                        viewOnce.toggle()
                        if viewOnce { caption = ""; captionFocused = false }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: viewOnce ? "1.circle.fill" : "1.circle")
                            .font(.system(size: 20))
                            .foregroundStyle(viewOnce ? Color(hex: 0x3DA1FD) : .primary)
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(viewOnce ? "View once on" : "View once off")
                }
            }
            .padding(.leading, 16).padding(.trailing, offersViewOnce ? 4 : 16).frame(minHeight: 40)
            .liquidGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
            Button { send() } label: {
                Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                    .frame(width: 40, height: 40).liquidGlass(Circle(), interactive: true, tint: Theme.defaultBubble(false))   // 40px send (user spec)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain).disabled(exporting || !clipReady)   // nothing to send until the file is playable
            .accessibilityLabel("Send")   // audit 2026-11-26 (A10): was read as "Up Arrow"
        }
        .padding(.leading, Self.barLeading)
        .padding(.trailing, Self.barTrailing)
    }

    private var trimLabel: String {
        let s = Int((trimEnd - trimStart).rounded())
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    // MARK: - Video load / export

    // Per-clip load, driven by .task(id: activeClipId): a clip restored from the stash (duration > 0)
    // skips the work; a fresh clip loads its metadata + filmstrip.
    private func loadVideoIfNeeded() async {
        guard duration <= 0 else { return }
        await loadVideo()
    }

    private func loadVideo() async {
        // The clip this load is for. Switching clips cancels the task, but the awaits below finish
        // anyway, and their writes landed on the NEXT clip (its duration, size or filmstrip).
        let clipId = activeClipId
        let asset = AVURLAsset(url: activeURL)
        let dur = (try? await asset.load(.duration).seconds) ?? 0
        guard dur > 0 else { return }
        // Natural (rotation-corrected) size → drives the long-portrait rounded presentation.
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let sz = try? await track.load(.naturalSize),
           let tf = try? await track.load(.preferredTransform) {
            let r = CGRect(origin: .zero, size: sz).applying(tf)
            let natural = CGSize(width: abs(r.width), height: abs(r.height))
            await MainActor.run { if activeClipId == clipId { videoSize = natural } }
        }
        let stillThisClip: Bool = await MainActor.run {
            guard activeClipId == clipId else { return false }
            duration = dur; trimEnd = dur
            return true
        }
        guard stillThisClip else { return }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .positiveInfinity
        gen.maximumSize = CGSize(width: 160, height: 160)
        let count = 10
        var imgs: [UIImage] = []
        for i in 0..<count {
            let t = CMTime(seconds: dur * Double(i) / Double(count - 1), preferredTimescale: 600)
            if let cg = try? await gen.image(at: t).image { imgs.append(UIImage(cgImage: cg)) }
        }
        await MainActor.run { if activeClipId == clipId { thumbnails = imgs } }
    }

    private func send() {
        // A double tap sent the clip twice (audit, 2026-09-24): an untrimmed send never disables
        // the button, and a trimmed one turns `exporting` off just before handing over, so the
        // button is live again during the dismiss. One send per screen.
        guard !sent else { return }
        sent = true
        let cap = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        // MULTI: export every clip with ITS OWN trim (stashed per clip), deliver the batch in order.
        if let onSendMulti {
            stashCurrent()
            exporting = true
            let clips = clipList
            let cuts = stash
            Task {
                var outs: [URL] = []
                var failed = false
                for clip in clips {
                    if let cut = cuts[clip.id], cut.duration > 0,
                       cut.trimStart > 0.05 || cut.trimEnd < cut.duration - 0.05 {
                        let out = await exportTrimmed(url: clip.url, start: cut.trimStart, end: cut.trimEnd)
                        if out == nil { failed = true }
                        outs.append(out ?? clip.url)
                    } else {
                        outs.append(clip.url)
                    }
                }
                let result = outs, anyFailed = failed
                await MainActor.run {
                    exporting = false
                    let deliver: () -> Void = { onSendMulti(result, cap, hd); if selfDismissOnSend { dismiss() } }
                    if anyFailed { sendFull = deliver; exportFailed = true } else { deliver() }
                }
            }
            return
        }
        let once = offersViewOnce && viewOnce ? onSendViewOnce : nil
        let sendHD = hd
        let deliver: (URL) -> Void = { u in
            if let once { once(u, sendHD) } else { onSend(u, cap, sendHD) }
            if selfDismissOnSend { dismiss() }
        }
        guard trimmed else { deliver(sendURL); return }
        exporting = true
        let src = sendURL
        Task {
            let out = await exportTrimmed(url: src, start: trimStart, end: trimEnd)
            await MainActor.run {
                exporting = false
                guard let out else {
                    sendFull = { deliver(src) }
                    exportFailed = true
                    return
                }
                deliver(out)
            }
        }
    }

    private func exportTrimmed(url: URL, start: Double, end: Double) async -> URL? {
        let asset = AVURLAsset(url: url)
        // Tracks loaded before the export is asked for — the build-695 crash, see the same helper
        // in `MediaApprovalView` for the trace.
        guard let tracks = try? await asset.load(.tracks), !tracks.isEmpty,
              let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality)
        else { return nil }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mp4")
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                        end: CMTime(seconds: end, preferredTimescale: 600))
        do { try await session.export(to: out, as: .mp4) } catch { return nil }
        return out
    }
}

/// The only view on this screen that observes the 20 Hz playhead (see `VideoApprovalView.playhead`).
/// The shared `VideoTrimStrip` takes a plain binding, so the box is unwrapped here, one level above.
private struct ApprovalTrimHost: View {
    @ObservedObject var playhead: TrimPlayheadBox
    let duration: Double
    let thumbnails: [UIImage]
    @Binding var trimStart: Double
    @Binding var trimEnd: Double
    @Binding var scrubTime: Double?
    @Binding var playing: Bool
    @Binding var draggingPlayhead: Bool
    let stripHeight: CGFloat
    let handleW: CGFloat
    let minDuration: Double

    var body: some View {
        VideoTrimStrip(duration: duration, thumbnails: thumbnails,
                       trimStart: $trimStart, trimEnd: $trimEnd,
                       playhead: $playhead.seconds, scrubTime: $scrubTime,
                       playing: $playing, draggingPlayhead: $draggingPlayhead,
                       stripHeight: stripHeight, handleW: handleW, minDuration: minDuration)
    }
}

/// Lays out its one child either filling the proposed space (`ratio == nil`) or at the largest
/// rect of `ratio` (width / height) that fits it, like `.aspectRatio(ratio, contentMode: .fit)`.
/// The child keeps the same identity whichever way it is laid out, so switching never rebuilds it.
private struct VideoFitLayout: Layout {
    var ratio: CGFloat?

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let ratio, ratio > 0 else {
            return subviews.first?.sizeThatFits(proposal) ?? .zero
        }
        switch (proposal.width, proposal.height) {
        case let (w?, h?):
            let width = min(w, h * ratio)
            return CGSize(width: width, height: width / ratio)
        case let (w?, nil):
            return CGSize(width: w, height: w / ratio)
        case let (nil, h?):
            return CGSize(width: h * ratio, height: h)
        case (nil, nil):
            let ideal = subviews.first?.sizeThatFits(.unspecified) ?? .zero
            return CGSize(width: ideal.width, height: ideal.width / ratio)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            subview.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
        }
    }
}

// AVPlayer that loops within [start, end] and supports scrub-seeking while a trim handle is dragged.
private struct TrimmingPlayerView: UIViewRepresentable {
    let url: URL
    @Binding var playing: Bool
    var start: Double
    var end: Double
    var scrubTime: Double?
    /// Where the line is (clamped into the trim). A drag ends with the player parked here, so the
    /// picture and the line agree and Play starts at the line: a handle drag left the player on the
    /// handle's frame (the end handle's, say) while the line stayed put, and Play jumped to the start.
    var restAt: () -> Double = { 0 }
    var onTime: ((Double) -> Void)? = nil   // live playhead position (seconds)
    var onExternalPause: (() -> Void)? = nil   // the system paused it (call, background, headphones out)

    func makeUIView(context: Context) -> TrimPlayerUIView {
        let v = TrimPlayerUIView(url: url); v.onTime = onTime; v.onExternalPause = onExternalPause; return v
    }
    func updateUIView(_ v: TrimPlayerUIView, context: Context) {
        v.onTime = onTime
        v.onExternalPause = onExternalPause
        v.setRange(start: start, end: end)
        if let s = scrubTime {
            v.seek(to: s); v.scrubbing = true
        } else if v.scrubbing {
            v.scrubbing = false; v.seek(to: restAt())
        }
        playing ? v.play() : v.pause()
    }
    static func dismantleUIView(_ v: TrimPlayerUIView, coordinator: ()) { v.teardown() }
}

final class TrimPlayerUIView: UIView {
    private let player: AVPlayer
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var pauseObservers: [NSObjectProtocol] = []
    var onExternalPause: (() -> Void)?
    private var wantsPlay = false   // what the `playing` binding last asked for
    var scrubbing = false           // a drag was seeking it on the last update (see `restAt`)
    private var start: Double = 0
    private var end: Double = .greatestFiniteMagnitude
    var onTime: ((Double) -> Void)?
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }

    init(url: URL) {
        player = AVPlayer(playerItem: AVPlayerItem(url: url))
        super.init(frame: .zero)
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        // Loop within [start, end]: every 0.05s check the play head, report it (drives the scrubber),
        // and seek back to start at the out-point.
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.05, preferredTimescale: 600), queue: .main) { [weak self] time in
            guard let self else { return }
            self.onTime?(time.seconds)
            guard self.player.rate > 0 else { return }
            if time.seconds >= self.end - 0.03 || time.seconds < self.start - 0.1 {
                self.player.seek(to: CMTime(seconds: self.start, preferredTimescale: 600),
                                 toleranceBefore: .zero, toleranceAfter: .zero)
            }
        }
        // The 0.05 s ticks can miss the last 0.03 s before the item's own end (an untrimmed clip,
        // or the end handle left at the end): the player then stopped on the last frame with
        // `playing` still true, so no play button and no loop. Loop from the item end as well.
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime,
                                                             object: player.currentItem, queue: .main) { [weak self] _ in
            guard let self, self.wantsPlay else { return }
            self.player.seek(to: CMTime(seconds: self.start, preferredTimescale: 600),
                             toleranceBefore: .zero, toleranceAfter: .zero)
            self.player.play()
        }
        // A call, the app going to the background or headphones coming out pause AVPlayer by
        // itself, while `playing` stayed true: no play button, and the first tap only "paused".
        // Show it paused, as the full-screen viewer does, so one tap resumes.
        let nc = NotificationCenter.default
        pauseObservers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification,
                                             object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self?.externallyPaused()
        })
        pauseObservers.append(nc.addObserver(forName: AVAudioSession.routeChangeNotification,
                                             object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
            self?.externallyPaused()
        })
        pauseObservers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                             object: nil, queue: .main) { [weak self] _ in
            self?.externallyPaused()
        })
        // Do NOT auto-play — the owner's `playing` binding drives play/pause (paused by default).
    }

    private func externallyPaused() {
        guard wantsPlay else { return }
        wantsPlay = false
        player.pause()
        onExternalPause?()
    }
    required init?(coder: NSCoder) { fatalError("not implemented") }

    func setRange(start: Double, end: Double) { self.start = start; self.end = end }
    func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func play() {
        wantsPlay = true
        if player.currentTime().seconds >= end - 0.03 || player.currentTime().seconds < start - 0.1 {
            player.seek(to: CMTime(seconds: start, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        player.play()
    }
    func pause() { wantsPlay = false; player.pause() }
    func teardown() {
        wantsPlay = false
        player.pause()
        if let o = timeObserver { player.removeTimeObserver(o); timeObserver = nil }
        if let o = endObserver { NotificationCenter.default.removeObserver(o); endObserver = nil }
        pauseObservers.forEach { NotificationCenter.default.removeObserver($0) }
        pauseObservers = []
    }
}

extension VideoApprovalView {
    /// The poster, laid out as the player will be, while a pending file is not playable yet.
    @ViewBuilder var posterStandIn: some View {
        if let poster {
            let image = Image(uiImage: poster).resizable().scaledToFit()
            if isTall(poster.size) {
                image.clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                image
            }
        } else {
            Color.clear
        }
    }
}
