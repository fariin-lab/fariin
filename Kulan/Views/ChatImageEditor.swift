import SwiftUI
import Combine
import PencilKit
import CoreImage
import CoreImage.CIFilterBuiltins

// In-chat photo editor: the picked image fills the screen with a caption bar
// and a tool row — crop (aspect), pen (draw), light (adjust filters), HD (full-quality). On send
// the edits are flattened into one image and handed back via onSend (+ an optional caption).
// Every button is real. Reuses DrawingCanvas (defined in StoryEditorView.swift).
struct ChatImageEditor: View {
    let source: UIImage
    var onSend: (_ image: Data, _ caption: String, _ hd: Bool, _ viewOnce: Bool) -> Void = { _, _, _, _ in }
    // Edit-only mode (used by the multi-image approval screen to edit ONE photo): no caption / view-once /
    // send — just crop + pen, and a Done button that returns the edited image via onReturn.
    var editOnly: Bool = false
    var startDrawing: Bool = false
    var onReturn: ((UIImage) -> Void)? = nil
    // Presented INLINE (fade overlay, e.g. the multi pager's Pen) → close via onClose; dismiss() would
    // pop the PRESENTING screen instead. Mirrors ChatCropView's inline mode.
    var inline: Bool = false
    var onClose: (() -> Void)? = nil
    // false when presented OVER the media sheet: Send must NOT dismiss this editor itself — the caller
    // closes the SHEET, which takes the whole stack down in ONE motion. Self-dismissing first revealed
    // the sheet for a beat before it closed (the flash the user reported).
    var selfDismissOnSend: Bool = true
    /// Opened from a tile in the attach sheet's grid (`MediaOpenRects.key(.attach, assetId)`): the X
    /// and a drag down fly the photo back INTO that tile, through the same `MediaDismissHost` the chat
    /// viewer closes with. Nil keeps the plain close for every other caller.
    var sourceKey: String? = nil
    /// Opened out of an attach tile: the editor is on screen WHILE the photo flies (so its tools can
    /// fade in during the flight, as the reference picker's do) and shows only its tools until the
    /// flying copy lands. Default = already landed, for every other caller.
    @ObservedObject var arrival = EditorArrival(landed: true)
    /// False from the Scheduled sheet: no view-once toggle, since a scheduled photo is sent without
    /// it and would otherwise go out permanent without a word. Declared last (memberwise order).
    var allowViewOnce: Bool = true
    /// Scratch Card (owner 2026-11-29): set through `scratchSend`. Nil = no Scratch Card button (the
    /// Scheduled sheet, the viewer's edit-and-send, a channel post, editing a message's media).
    /// `seed`: this editor's cover seed, sent as the message's clientId, so the card goes out with
    /// the stickers the preview showed (the bubble and the receiver seed by `clientId ?? id`).
    var onSendScratch: ((_ image: Data, _ caption: String, _ hd: Bool, _ cover: ScratchCover,
                         _ seed: String) -> Void)? = nil
    private var arrived: Bool { arrival.landed }
    @Environment(\.dismiss) private var dismiss

    private func close() {
        if sourceKey != nil, !inline { closeHome() }
        else if inline { onClose?() } else { dismiss() }
    }

    // MARK: Fly home to the attach tile (sourceKey != nil)

    @State private var dismissing = false   // a close is flying → the live photo hidden, the copy shows it
    @State private var closeToken = 0       // bump → MediaDismissHost runs the button close as a fly-home
    @State private var zoomOutToken = 0
    @State private var zoom: CGFloat = 1
    private static let zoomFitTolerance: CGFloat = 1.02

    /// ⛔ NO ZOOM-OUT FIRST — owner 2026-10-14: "zoomed in, X zooms out and then closes; close it
    /// straight away". The reference picker's X flies the photo home from its CURRENT frame
    /// (`transitionViewContentRect` is the content view converted through the zoomed scroll view),
    /// so the copy is built from `zoomProbe.imageWindowRect()`, the zoomed rect, and no zoom-out runs.
    /// (The chat viewer keeps its own zoom-out-first rule; this is the attach editor only.)
    /// The caption keyboard still goes down first: `canBegin` refuses while it is up, and a refused
    /// button close is a plain dismiss with no animation at all.
    private func closeHome() {
        zoomProbe.buttonClose = true
        guard captionFocused else { closeToken += 1; return }
        captionFocused = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { closeToken += 1 }
    }
    @State private var zoomProbe = ZoomRectProbe()

    /// The copy IS the animation, so the cover goes without its own slide.
    private func instantDismiss() {
        MediaPresentGate.noteDismissed()
        withoutPresentationAnimation { dismiss() }
    }

    /// The last measured height of the bottom tools, so the OPEN can land on the rest rect before the
    /// editor exists to measure it.
    ///
    /// ⛔ KEPT ACROSS LAUNCHES — owner 2026-10-15, two screenshots: "first 9:16 photo after a restart
    /// opens at the wrong size, a second later it jumps right; after that it is fine". This lived in
    /// memory only and started every launch at a 118 guess, but the tools measure 104, so the first
    /// open of each run landed 14pt short (the photo is height-limited, so smaller all round) and the
    /// editor's own photo, laid out from the real measurement, replaced it at landing: the jump. The
    /// measurement then overwrote the guess, which is why only the first open was wrong.
    /// The fallback is the bar's own arithmetic (tool row 44 + gap 12 + caption bar 40 + 8 below, as
    /// `VideoApprovalView.lastControlsH` does); the saved value is per text size, since a bigger
    /// caption font makes the bar taller.
    private static var lastChromeH: CGFloat {
        get {
            let v = UserDefaults.standard.double(forKey: chromeKey)
            return v > 0 ? v : 40 + 16 + 40
        }
        set { UserDefaults.standard.set(Double(newValue), forKey: chromeKey) }
    }
    /// Only the attach editor's bar is what `restRect` lands on: edit-only has a taller Done button,
    /// and the pen bar replaces the tools while drawing. A typed caption grows the bar, and every
    /// open starts with an empty one.
    private func remember(_ h: CGFloat) {
        guard !editOnly, !isDrawing, caption.isEmpty, h > 0 else { return }
        Self.lastChromeH = h
    }
    private static var chromeKey: String {
        "attachEditor.chromeH.v2.\(UIApplication.shared.preferredContentSizeCategory.rawValue)"
    }

    /// Where the photo sits at rest, in window coordinates. The open flies onto it and the close
    /// lifts off it, so it is the SAME arithmetic as `canvasArea` + `canvasView`: the safe-area box,
    /// minus the bottom tools and the 12pt gap, top-anchored, the photo aspect-fit inside.
    static func restRect(_ image: CGSize, chromeH: CGFloat? = nil) -> CGRect? {
        guard let window = AppWindow.keyWindow else { return nil }
        let inset = window.safeAreaInsets, b = window.bounds
        let width = b.width - inset.left - inset.right
        let height = max(0, b.height - inset.top - inset.bottom - topChromeH - (chromeH ?? lastChromeH) - photoToolsGap)
        return mediaFitRect(image, in: CGRect(x: inset.left, y: inset.top + topChromeH, width: width, height: height))
    }

    /// ⛔ THE REFERENCE PICKER'S EDITOR SIZES — owner 2026-10-15, two screenshots side by side
    /// ("make it exactly like that"; "caption bar: system bar, content inside the safe area").
    /// Measured on his phone at 2.15 px/pt: the top button row sits ON the safe-area top (44pt, no
    /// extra padding); the photo starts 11pt under it, so the photo is app content BETWEEN the bars
    /// and never under the ✕; 10pt from the photo to the tools; 16pt from the tools to the caption
    /// bar; and the caption bar stands on the safe-area bottom like a system bar (0pt, it was 8).
    /// Sides: the tools and the field start 26pt in, the send is 8pt from the right edge.
    static let topChromeH: CGFloat = 44 + 11
    static let photoToolsGap: CGFloat = 10
    private static let toolsCaptionGap: CGFloat = 16
    private static let barLeading: CGFloat = 26
    private static let barTrailing: CGFloat = 8

    /// 9:16 or taller gets rounded corners at rest; the open lands on the same radius.
    static func restCornerRadius(_ image: CGSize) -> CGFloat {
        image.width > 0 && image.height >= image.width * (16.0 / 9.0) - 1 ? 22 : 0
    }

    @State private var viewOnce = false   // view-once: recipient can open the photo exactly once
    @State private var scratchCover: ScratchCover?   // Scratch Card (2026-11-29): nil = a normal photo
    @State private var showScratchPicker = false
    /// A cover was picked but Scratch Card went off (or locked) before Send: say so, never send the
    /// photo open instead (2026-11-29 check).
    @State private var scratchGoneAlert = false
    /// The cover preview (owner 2026-11-30): with a cover picked, the photo shows under the same cover
    /// the receiver first sees. "View Image" (tap) or a long press (while held) shows it bare.
    @State private var peekToggled = false
    @State private var peekHeld = false
    /// The stickers' layout seed for this editor's preview. It goes out as the message's clientId
    /// (`onSendScratch`), which seeds the sent card on both phones, so the preview is the card.
    @State private var scratchSeed = UUID().uuidString
    /// The live cover preview, for the close: a drag-down (or the X) flies home what is on screen.
    @State private var coverRef = EditorCoverRef()
    private var coverShown: Bool { scratchCover != nil && !peekToggled && !peekHeld }
    @State private var penHue = 0.01      // palette slider (0 = white end); default RED (user spec
                                          // 2026-07-14) — 0.01 = the red start of the rainbow band
    @State private var isHighlighter = false
    @State private var penWidth: CGFloat = 6
    @State private var showCrop = false
    @State private var caption = AttachDraftCaption.text
    @State private var drawing = PKDrawing()
    @State private var isDrawing = false
    /// The story pen's two questions, same words (see `penBar`): Clear All, and ✕ with strokes drawn.
    @State private var showClearAll = false
    @State private var confirmDiscardDrawing = false
    @State private var filterIndex = 0
    @State private var aspectIndex = 0
    /// Starts at Settings > Sent Media Quality, and is not remembered after the send (`PhotoQuality`).
    @State private var hd = PhotoQuality.default.isHD
    @State private var sent = false   // see send()
    @State private var canvasSize: CGSize = .zero
    @State private var bottomChromeH: CGFloat = ChatImageEditor.lastChromeH   // measured live from the actual bottom bars (toolbar heights queried at runtime)
    @FocusState private var captionFocused: Bool
    @State private var captionTopY: CGFloat = 0
    @State private var chromeShown = false   // set true on appear; see chromeOverlay's opacity

    private static let aspects: [(String, CGFloat?)] = [("Original", nil), ("Square", 1), ("Portrait", 4.0/5.0)]

    // Memoized: filtering+cropping the FULL-RES image is expensive; recompute only when the filter
    // or aspect changes (onChange below), NOT on every caption keystroke / body re-eval.
    @State private var editedCache: UIImage?
    /// The photo as it stands: the one this editor was built with, or the better one handed over
    /// since (an attach open starts on a rough picture and the full file follows; see `arrival`).
    private var base: UIImage { arrival.image ?? source }
    private var edited: UIImage { editedCache ?? base }
    /// Bumped by every recompute, crop and bake, so a filter pass that lands late paints nothing.
    @State private var editGen = 0
    /// ⛔ OFF THE MAIN THREAD, AND NEVER ABOVE THE LARGEST SEND (perf audit 2026-11-11 M2). The
    /// filter and crop ran here on main, on the full camera original, for every filter tap: a
    /// visible stall and hundreds of MB. Now the work runs in the background on a copy bounded to
    /// `PhotoQuality.high.maxSide` (nothing sent is bigger), and the screen keeps the last picture
    /// until the new one is ready.
    private func recomputeEdited() {
        editGen += 1
        let gen = editGen
        let src = base, filter = filterIndex, aspect = Self.aspects[aspectIndex].1
        let genBox = $editGen, cacheBox = $editedCache
        let work = Task.detached(priority: .userInitiated) {
            EditorImageOps.cropped(EditorImageOps.filtered(EditorImageOps.bounded(src), filter), aspect: aspect)
        }
        pendingEdit = PendingEdit(gen: gen, task: work)
        Task { @MainActor in
            let out = await work.value
            guard genBox.wrappedValue == gen else { return }
            cacheBox.wrappedValue = out
        }
    }

    /// The newest filter pass still running, so Send, crop and the pen's bake can wait for it.
    struct PendingEdit { let gen: Int; let task: Task<UIImage, Never> }
    @State private var pendingEdit: PendingEdit?
    /// True while Send (or Done) waits for that pass; the send button shows a spinner.
    @State private var settling = false

    /// ⛔ THE LATEST FILTER, ALWAYS (2026-11-11). A filter tap runs in the background, and Send,
    /// crop and the pen's bake read `edited` at once: a tap just before them sent, cropped or drew on
    /// the picture WITHOUT that filter, and the bump of `editGen` they make then dropped the filter
    /// for good. Now they wait for the pass that is still running, land it, then do their work.
    @MainActor private func whenSettled(_ work: @escaping @MainActor () -> Void) {
        guard let pending = pendingEdit, pending.gen == editGen else { work(); return }
        settling = true
        Task { @MainActor in
            let out = await pending.task.value
            if editGen == pending.gen { editedCache = out }
            pendingEdit = nil
            settling = false
            work()
        }
    }

    // ⛔ ALWAYS DARK — owner 2026-10-17: the editor sits on black, and in light mode its glass buttons, tool
    // row and caption bar drew light grey. The whole editor resolves as dark whatever the phone is set to.
    var body: some View {
        editorScreen.environment(\.colorScheme, .dark)
            .sheet(isPresented: $showScratchPicker) {
                ScratchCoverPicker(photo: base, selected: scratchCover) { picked in
                    scratchCover = picked
                    peekToggled = false
                    peekHeld = false
                    // One or the other: a view-once photo is a pill, never a card.
                    // The preview shows the card as the receiver first sees it: at fit, not zoomed.
                    if picked != nil { viewOnce = false; zoomOutToken += 1 }
                    showScratchPicker = false
                }
                // Dark like the editor under it (the sheet is not inside its environment): the
                // sheet's own presentation, so its background and the tiles' light borders match.
                .preferredColorScheme(.dark)
                // Height: the picker measures its own content (`ScratchCoverPicker.fitHeight`).
                .presentationDragIndicator(.visible)
            }
            .alert("Scratch Card isn't available", isPresented: $scratchGoneAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Your photo was not sent. Tap Send again to send it as a normal photo.")
            }
    }

    /// The Scratch Card button shows: a send that can carry one, and the Plus feature `scratchCard`
    /// not off for this account (locked shows it with the Plus star).
    private var offersScratch: Bool { onSendScratch != nil && !editOnly && ScratchCard.sendState != .off }
    /// Without Plus (feature "plus"): the button opens the Plus gate instead of the cover picker.
    private var scratchLocked: Bool { ScratchCard.sendState == .locked }
    /// A cover rides the send only while the feature is on for this account now.
    private var scratchUsable: Bool { offersScratch && ScratchCard.sendState == .on }

    @ViewBuilder private var editorScreen: some View {
        GeometryReader { geo in editorBody(geo.size) }
    }

    // Extracted from `body` so the type-checker isn't overloaded (the ZStack + gesture + 5 onChange
    // modifiers inline blew the expression limit).
    private func editorBody(_ size: CGSize) -> some View {
        ZStack {
            // While the copy flies, its own black backdrop (under this cover) is the background.
            Color.black.ignoresSafeArea().opacity(arrived ? 1 : 0)
            // FULL-SCREEN image (matches the multi-image editor): the photo fills the screen and the
            // tools/caption float over it. Canvas, drawing layer, and flatten all share this rect.
            // Only the photo hides while a close flies; the black and the tools stay live and are
            // faded with the finger by MediaDismissHost (the root's alpha), as in the chat viewer.
            canvasView(canvasArea(size))
                .opacity(dismissing || !arrived ? 0 : 1)
            chromeOverlay
                // Opened out of an attach tile: the tools fade in over 0.15s (the reference
                // picker's interface fade) instead of appearing all at once when the photo lands.
                // ⛔ ONLY THE OPACITY ANIMATES — owner 2026-10-14: the buttons came up from the
                // bottom. A `withAnimation` around `chromeShown` also animated the cover's first
                // real layout, which lands in the same tick, so the tools slid into place. The
                // scoped animation touches nothing but this opacity.
                .animation(.easeInOut(duration: 0.15)) { $0.opacity(sourceKey == nil || chromeShown ? 1 : 0) }
            cropOverlay
        }
        .overlay {
            if let sourceKey, !inline {
                MediaDismissHost(
                    // Never while drawing, cropping, typing a caption, or zoomed in: each of those
                    // owns the vertical drag.
                    // The X may start zoomed (see closeHome); a drag still needs fit, since a
                    // zoomed drag is the photo's own pan.
                    canBegin: { arrived && !isDrawing && !showCrop && !captionFocused
                                && (zoom <= Self.zoomFitTolerance || zoomProbe.buttonClose) },
                    media: {
                        let img = edited
                        if zoomProbe.buttonClose, zoom > Self.zoomFitTolerance,
                           let r = zoomProbe.imageWindowRect() {
                            return (r, img)   // lift off exactly where the zoomed photo is drawn
                        }
                        guard let r = Self.restRect(img.size, chromeH: bottomChromeH) else { return nil }
                        // A cover is up (2026-11-30 audit): the bare photo flew home and the cover
                        // vanished at lift-off. The cover as drawn now flies instead; it is read here,
                        // before `onHideContent` hides the canvas.
                        if coverShown, let v = coverRef.view, v.window != nil,
                           v.bounds.width > 0, v.bounds.height > 0 {
                            let snap = UIGraphicsImageRenderer(bounds: v.bounds).image { _ in
                                _ = v.drawHierarchy(in: v.bounds, afterScreenUpdates: false)
                            }
                            return (r, snap)
                        }
                        return (r, img)
                    },
                    onHideContent: { dismissing = $0 },
                    targetRect: { MediaOpenRects.liveRect(sourceKey) },
                    targetId: { sourceKey },
                    clipRect: { MediaOpenRects.attachClipRect },
                    clipTopCornerRadius: AttachSheetController.topCornerRadius,
                    closeToken: closeToken,
                    onDismiss: { instantDismiss() },
                    copyFromMediaFrame: true)
            }
        }
        // Swipe DOWN anywhere on the canvas closes the keyboard (reads the drag without consuming it).
        // Not from the caption (owner 2026-11-02): a selection handle dragged down there is the same
        // drag. 36pt above the field covers the top handle's knob.
        .simultaneousGesture(
            DragGesture(minimumDistance: 18, coordinateSpace: .global)
                .onChanged { g in
                    if captionFocused, g.startLocation.y < captionTopY - 36, g.translation.height > 24 { captionFocused = false }
                }
        )
        .onAppear {
            canvasSize = canvasArea(size)
            recomputeEdited()
            if startDrawing { isDrawing = true }
            // One hop, so the fade runs outside the no-animation transaction that presented the cover.
            if sourceKey != nil, !chromeShown {
                DispatchQueue.main.async { chromeShown = true }   // animated by the scoped .animation only
            }
        }
        // Nothing is tappable until the photo has landed (the reference blocks touches in flight too),
        // nor until the full-resolution photo is in: an edit made on the rough preview would be lost.
        .allowsHitTesting(arrived && arrival.fullReady)
        // The cover is really gone: release a tap on another tile that came in while it was leaving.
        .onDisappear { if sourceKey != nil { MediaPresentGate.noteClosed() } }
        .onChange(of: size) { _, s in canvasSize = canvasArea(s) }
        .onChange(of: bottomChromeH) { _, _ in canvasSize = canvasArea(size) }
        .onChange(of: filterIndex) { _, _ in recomputeEdited() }
        .onChange(of: aspectIndex) { _, _ in recomputeEdited() }
        // A better picture arrived (the 1280pt one, then the full file): take it up. Nothing can
        // have been edited yet, because the tools are held until `fullReady`.
        // ⛔ `onChange`, NOT `onReceive` on the publisher — owner 2026-10-14 (build 918): "the image
        // has blur". A `@Published` publisher fires from willSet, so inside its handler the property
        // still held the ROUGH picture; the recompute read that and cached it, and the sharp one
        // never showed. `onChange` runs after the value has changed.
        .onChange(of: arrival.image.map { ObjectIdentifier($0) }) { _, _ in recomputeEdited() }
    }

    // Chrome INSIDE the native safe area (no manual inset math). The canvas ignores the keyboard, so
    // opening the caption keyboard lifts ONLY this bottom bar — the photo and top X stay put.
    private var chromeOverlay: some View {
        VStack(spacing: 0) {
            // ⛔ THE PEN PAGE IS THE STORY PEN — owner, 2026-09-28: "the pen page is using the old pen
            // design, use the design the story uses". Its top bar is the story's: undo on the left and
            // Clear All on the right, both only once something is drawn. The ✕ and the ✓ are in the
            // bottom bar (`penBar`), as there. Outside the pen, the editor's own ✕ stays.
            Group {
                if isDrawing { penTopBar } else {
                    HStack {
                        Button { close() } label: {   // inline overlay → onClose; presented cover → dismiss
                            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                                .frame(width: 44, height: 44)
                                .liquidGlass(Circle(), interactive: true)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        Spacer()
                    }
                    .padding(.horizontal, 20)   // the reference's top button, 20pt in (2026-10-15)
                }
            }
            .frame(height: 44)
            Spacer(minLength: 0)
            Group {
                if isDrawing { penBar.padding(.bottom, 8) }
                else { bottomBar.padding(.bottom, captionFocused ? 8 : 0) }
            }
            // Live-measure the bottom chrome so the image area excludes exactly its height (toolbar
            // heights queried at runtime). Skipped while the keyboard is up so the canvas
            // never resizes with the keyboard.
            .background(
                GeometryReader { g in
                    Color.clear
                        .onAppear { if !captionFocused { bottomChromeH = g.size.height; remember(g.size.height) } }
                        .onChange(of: g.size.height) { _, h in if !captionFocused { bottomChromeH = h; remember(h) } }
                }
            )
        }
        .animation(.easeInOut(duration: 0.2), value: captionFocused)
        // The story pen's two questions, in its words (StoryEditorView).
        .darkConfirm("Clear all drawing?", isPresented: $showClearAll,
                     destructive: "Clear All", cancel: "Cancel",
                     onDestructive: { drawing = PKDrawing() })
        .darkConfirm("Discard your drawing?", isPresented: $confirmDiscardDrawing,
                     destructive: "Discard", cancel: "Keep Drawing",
                     onDestructive: { leavePen() })
    }

    // Crop presented INLINE with a cross-fade (in-place crop feel).
    @ViewBuilder private var cropOverlay: some View {
        if showCrop {
            // ⛔ THE CROP STARTS FROM THE PHOTO AS IT IS NOW — owner, 2026-09-28: "when I draw with
            // the pen and then crop, the drawing is gone". It was handed `source`, the untouched
            // original, and its result replaced `edited` outright: every stroke already baked into
            // the photo (and any earlier crop) was thrown away. `edited` carries them, and it is
            // already filtered, so the result is taken as it is rather than filtered a second time.
            ChatCropView(image: edited, inline: true,
                         onClose: { withAnimation(.easeInOut(duration: 0.28)) { showCrop = false } }) { cropped in
                editGen += 1   // a filter pass still running must not paint over the crop
                editedCache = cropped
            }
            .transition(.opacity)
            .zIndex(20)
        }
    }

    // Image area = the screen MINUS the bottom chrome (tools + caption), exactly like the single VIDEO
    // editor reserves its trim strip + caption via .safeAreaInset(edge:.bottom). The photo aspect-FITS
    // this reduced area, so by default it's fully visible / zoomed-out (never filling under the chrome),
    // and pinch zooms in from there — identical framing to the video editor. Canvas, drawing layer, and
    // flatten all share this rect. (While the keyboard is up bottomChromeH is frozen, so the photo never
    // resizes with the keyboard.)
    private func canvasArea(_ s: CGSize) -> CGSize {
        // -12: breathing gap between the photo's bottom edge and the tool row (the fitted image was
        // touching the crop/pen/HD buttons).
        CGSize(width: s.width, height: max(0, s.height - Self.topChromeH - bottomChromeH - Self.photoToolsGap))
    }

    // The photo aspect-FITS the canvas area — fully visible, letterboxed on black, one uniform rule
    // for every ratio (1:1, 4:5, 3:4, 2:3, 4:3, 3:2, 16:9, 9:16, 19.5:9, 20:9). Pinch zoom keeps
    // min = fit. Strokes are BAKED into the image when draw mode ends (see bakeDrawing) — they live
    // in the image's own pixels, so zoom/pan can never desync an annotation from the photo.
    @ViewBuilder private func canvasView(_ area: CGSize) -> some View {
        ZStack {
            if isDrawing {
                Image(uiImage: edited)
                    .resizable().scaledToFit()
                    .frame(width: area.width, height: area.height)
                // Custom brush: OUR palette slider drives the ink (no PKToolPicker chrome).
                DrawingCanvas(drawing: $drawing, isActive: true,
                              penColor: penHue == 0 ? .white : UIColor(hue: penHue, saturation: 1, brightness: 1, alpha: 1),
                              showsToolPicker: false,
                              inkType: isHighlighter ? .marker : .pen,
                              penWidth: penWidth)
                    .frame(width: area.width, height: area.height)
            } else {
                // ONE frame system for ALL images (single + multi, tall + normal): a full-screen
                // ZoomImageView. Pinch zoom is screen-centered and natural (the scroll view is full
                // screen); tall (9:16+) images get rounded corners on the IMAGE itself via cornerRadius
                // (kept visually constant across zoom). Normal ratios: cornerRadius 0 → unchanged.
                ZoomImageView(image: edited, onSingleTap: { captionFocused = false },
                              onZoom: { zoom = $0 },   // gates the drag-close, as in the viewer
                              cornerRadius: isTallMedia ? 22 : 0,
                              // Video-editor parity: the zoomed photo overflows the letterboxed canvas and
                              // covers the full screen at high zoom (no top/bottom borders); chrome floats.
                              clipsZoomOverflow: false,
                              zoomOutToken: zoomOutToken,
                              probe: zoomProbe)
                    .frame(width: area.width, height: area.height)
                if scratchCover != nil {
                    scratchPreview(area)
                }
            }
        }
        // Media sits in the area ABOVE the bottom chrome (top-anchored, like the video editor): the photo
        // fills from the top down to just above the tools/caption, so the reserved chrome band stays clear
        // and the two never overlap.
        .frame(width: area.width, height: area.height)
        .padding(.top, Self.topChromeH)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    // 9:16 or taller → the long-portrait presentation (rounded, fully visible). Standard ratios unchanged.
    private var isTallMedia: Bool {
        edited.size.width > 0 && edited.size.height >= edited.size.width * (16.0 / 9.0) - 1
    }

    /// The Scratch Card preview (owner 2026-11-30): the receiver's own cover view (the bubble's
    /// `ScratchBubbleCover`: blurred still of this photo, the theme's tint and stickers, the "Scratch"
    /// pill) drawn over the photo's fitted rect, so the sender sees what goes out. A "View Image" pill
    /// shows the bare photo until tapped again; a long press shows it while held. While a cover is
    /// picked the photo stays at fit (the touch layer takes the pinch), so the cover always matches it.
    @ViewBuilder private func scratchPreview(_ area: CGSize) -> some View {
        let img = edited.size
        let fit = img.width > 0 && img.height > 0 ? min(area.width / img.width, area.height / img.height) : 0
        let fitted = CGSize(width: img.width * fit, height: img.height * fit)
        ZStack {
            // Touches: tap drops the keyboard (as the photo's own tap does), long press peeks.
            Color.clear
                .contentShape(Rectangle())
                .onLongPressGesture(minimumDuration: 0.25, maximumDistance: 40, perform: {
                    peekHeld = true
                }, onPressingChanged: { pressing in
                    if !pressing { peekHeld = false }
                })
                .onTapGesture { captionFocused = false }
            if let cover = scratchCover, fitted.width > 0 {
                EditorScratchCover(cover: cover, seed: scratchSeed, image: edited, ref: coverRef)
                    .frame(width: fitted.width, height: fitted.height)
                    .clipShape(RoundedRectangle(cornerRadius: isTallMedia ? 22 : 0, style: .continuous))
                    .opacity(coverShown ? 1 : 0)
                    .animation(.easeInOut(duration: 0.18), value: coverShown)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                Button { peekToggled.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: peekToggled ? "eye.slash" : "eye")
                            .font(.system(size: 13, weight: .semibold))
                        Text(peekToggled ? "Show Cover" : "View Image")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 32)
                    .liquidGlass(Capsule(), interactive: true)
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .padding(.bottom, 12)
                .frame(width: fitted.width, height: fitted.height, alignment: .bottom)
                .accessibilityLabel(peekToggled ? "Show Cover" : "View Image")
            }
        }
        .frame(width: area.width, height: area.height)
    }

    // Composite the current strokes INTO the image (at the exact rect they were drawn in) and clear
    // the live drawing. After this, annotations are pixels of the photo itself — zooming/panning the
    // editor (or the recipient's viewer) moves them in perfect sync, permanently anchored.
    @MainActor private func bakeDrawing() {
        guard !drawing.bounds.isEmpty else { return }
        guard pendingEdit?.gen != editGen else { whenSettled { bakeDrawing() }; return }
        let canvas = canvasSize == .zero ? AppWindow.bounds.size : canvasSize
        let img = edited.size
        guard img.width > 0, img.height > 0, canvas.width > 0, canvas.height > 0 else { return }
        // The photo is drawn scaledToFit inside the canvas, so it occupies a CENTERED fitted rect. The
        // old bake rendered the whole canvas (letterbox black bars baked in → the extra black bar +
        // distortion). Bake ONLY that fitted rect so the output keeps the photo's exact aspect.
        let fit = min(canvas.width / img.width, canvas.height / img.height)
        let fitted = CGSize(width: img.width * fit, height: img.height * fit)
        let origin = CGPoint(x: (canvas.width - fitted.width) / 2, y: (canvas.height - fitted.height) / 2)
        // Output at the photo's native resolution.
        let outScale = max(1, img.width / fitted.width)
        // Crop the strokes to exactly the photo's on-screen rect (drawing coords == canvas coords).
        let strokes = drawing.image(from: CGRect(origin: origin, size: fitted), scale: outScale)
        let composed = ZStack {
            Image(uiImage: edited).resizable().frame(width: fitted.width, height: fitted.height)
            Image(uiImage: strokes).resizable().frame(width: fitted.width, height: fitted.height)
        }
        .frame(width: fitted.width, height: fitted.height)
        let r = ImageRenderer(content: composed)
        r.scale = outScale
        if let baked = r.uiImage {
            editGen += 1   // a filter pass still running must not paint over the drawing
            editedCache = baked
            drawing = PKDrawing()
        }
    }

    /// The story pen's top bar (`StoryEditorView.penTopBar`): undo on the left, Clear All on the right,
    /// and nothing at all until there is a stroke to act on.
    @ViewBuilder private var penTopBar: some View {
        if !drawing.strokes.isEmpty {
            HStack {
                Button {
                    var s = drawing.strokes
                    if !s.isEmpty { s.removeLast(); drawing = PKDrawing(strokes: s) }
                } label: {
                    Image(systemName: "arrow.uturn.backward").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                // It asks first, as the story's does: undo one stroke at a time is not a way back.
                Button { showClearAll = true } label: {
                    Text("Clear All")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 40)
                        .liquidGlass(Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
        }
    }

    /// The story pen's bottom bar (`StoryEditorView.penBar`): the colour slider, then ✕ · one capsule
    /// holding pen, highlighter and width · a blue ✓. Same sizes, same glass, same words.
    private var penBar: some View {
        let currentColor = penHue == 0 ? Color.white : Color(hue: penHue, saturation: 1, brightness: 1)
        return VStack(spacing: 14) {
            GradientSlider(value: $penHue, track: LinearGradient(
                colors: [.white] + stride(from: 0.02, through: 1.0, by: 0.08).map { Color(hue: $0, saturation: 1, brightness: 1) },
                startPoint: .leading, endPoint: .trailing))
                .padding(.horizontal, 20)
            HStack(spacing: 12) {
                // CANCEL, and it asks before it throws strokes away.
                Button { closePenFromCancel() } label: {
                    Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                HStack(spacing: 22) {
                    penCapsuleTool("pencil.tip", active: !isHighlighter) { isHighlighter = false }
                    penCapsuleTool("highlighter", active: isHighlighter) { isHighlighter = true }
                    // The width, which is also where the chosen colour shows as a solid.
                    Button { penWidth = penWidth >= 16 ? 4 : penWidth + 6 } label: {
                        Circle().fill(currentColor)
                            .frame(width: min(penWidth + 6, 24), height: min(penWidth + 6, 24))
                            .frame(width: 32, height: 32).contentShape(Rectangle())
                    }
                    .buttonStyle(StoryPressStyle())
                }
                .padding(.horizontal, 20).frame(height: 46)
                .liquidGlass(Capsule())

                Spacer(minLength: 8)

                // Keep the drawing. Edit-only (opened straight into pen from the multi-image screen)
                // hands the photo straight back, with no editor page in between.
                Button { finishPen() } label: {
                    Image(systemName: "checkmark").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.black)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle(), interactive: true, tint: .white)   // a black page: the action is white here (owner 2026-10-31)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
        }
    }

    /// The story pen's capsule tool: a plain glyph, blue while it is the one in use.
    private func penCapsuleTool(_ icon: String, active: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 20, weight: .medium))
                .foregroundStyle(active ? Color(hex: 0x3DA1FD) : .white)
                .frame(width: 32, height: 32).contentShape(Rectangle())
        }
        .buttonStyle(StoryPressStyle())
    }

    /// ✕ in the pen: nothing drawn, it simply leaves; strokes drawn, it asks Discard / Keep first.
    private func closePenFromCancel() {
        if drawing.strokes.isEmpty { leavePen() } else { confirmDiscardDrawing = true }
    }

    /// Out of the pen without keeping this session's strokes (they are only baked on ✓). Edit-only
    /// has no editor page behind the pen, so leaving the pen is leaving.
    private func leavePen() {
        drawing = PKDrawing()
        if editOnly { close() } else { isDrawing = false }
    }

    private func finishPen() {
        if editOnly { returnEdited() } else { bakeDrawing(); isDrawing = false }
    }

    // Bottom chrome (attachment approval toolbar): a row of round glass tool buttons, then the
    // caption capsule + round send. Minimal — no dead icons, everything works.
    private var bottomBar: some View {
        VStack(spacing: Self.toolsCaptionGap) {
            // Tool row: crop · draw · HD — HIDDEN while typing a caption (keyboard up). HD is album-level
            // in edit-only mode, so it's dropped there.
            if !captionFocused {
                HStack(spacing: 0) {
                    // One glass capsule holding every tool (owner 2026-11-30 "make them one group"):
                    // the iOS 26 grouped toolbar look; material capsule below iOS 26 (`liquidGlass`).
                    HStack(spacing: 4) {
                        tool("crop", active: false) { whenSettled { withAnimation(.easeInOut(duration: 0.28)) { showCrop = true } } }
                        tool("scribble", active: isDrawing) { if isDrawing { bakeDrawing() }; isDrawing.toggle() }
                        if !editOnly {
                            tool("", active: hd, label: "HD") { hd.toggle() }
                                .accessibilityValue(hd ? "High quality" : "Standard quality")
                        }
                        if offersScratch {
                            // The chosen theme's sticker on the button; the hand while none or Plain.
                            tool("hand.draw", active: scratchCover != nil && !scratchLocked,
                                 label: scratchLocked ? nil : scratchCover?.tileEmoji) {
                                captionFocused = false
                                if scratchLocked {
                                    // The one answer to a locked Plus feature: its gate sheet.
                                    PlusStore.presentLocked(feature: ScratchCard.plusFeature)
                                } else {
                                    showScratchPicker = true
                                }
                            }
                            .overlay(alignment: .bottomTrailing) {
                                if scratchLocked { PlusCornerMark(size: 15).offset(x: 1, y: 1).allowsHitTesting(false) }
                            }
                            .accessibilityLabel("Scratch Card")
                            .accessibilityValue(scratchCover.map { "\($0.title) cover" } ?? "Off")
                            // ⛔ ONE OR THE OTHER (owner 2026-11-29: "I can send View Once and Scratch"):
                            // with View Once on, Scratch Card is greyed out and takes no tap, so the two
                            // never look chosen together. Turn View Once off to pick a cover.
                            .disabled(viewOnce && allowViewOnce)
                            .opacity(viewOnce && allowViewOnce ? 0.35 : 1)
                        }
                    }
                    .padding(.horizontal, 4)
                    .frame(height: 40)
                    .liquidGlass(Capsule())
                    Spacer()
                }
                .photoQualityHint(hd: hd)
                .transition(.opacity)
            }

            // Edit-only: a single Done button returns the edited photo (no caption/send).
            if editOnly {
                Button { returnEdited() } label: {
                    Text("Done").font(.system(size: 17, weight: .semibold)).foregroundStyle(.black)
                        .frame(maxWidth: .infinity).frame(height: 48)
                        .background(Color.white, in: Capsule())
                }
                .buttonStyle(.plain)
            } else {

            // Caption + send (text toolbar). The ① toggle (view-once button) sits in the
            // capsule; view-once media can't carry a caption, so the field becomes "View Once Media".
            // .bottom-aligned so the send button hugs the bottom of a tall multi-line caption.
            HStack(alignment: .bottom, spacing: 10) {
                // .bottom-aligned inner row too, so the ① toggle STAYS at the bottom (next to the last
                // line + send) as the caption grows — it was floating UP with the first line.
                HStack(alignment: .bottom, spacing: 8) {
                    if viewOnce {
                        // Centered in the field — same vertical padding as the TextField line, so the
                        // label sits dead-center in the capsule (it was riding low/off-center).
                        Text("View Once Media")
                            .foregroundStyle(Color(.systemGray3))
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 9)
                    } else {
                        // Multi-line caption: 1 → ~7 lines, then scrolls.
                        TextField("", text: $caption, prompt: Text("Add a caption…").foregroundColor(Color(.systemGray3)),
                                  axis: .vertical)
                            // One line with the keyboard down, the whole caption with it up (owner 2026-11-02).
                            .lineLimit(captionFocused ? 1...7 : 1...1)
                            .foregroundStyle(.white).focused($captionFocused)
                    .onChange(of: caption) { _, v in if v.count > Limits.captionMaxChars { caption = String(v.prefix(Limits.captionMaxChars)) } }
                            .padding(.vertical, 9)   // vertical centering for a single line
                    }
                    if allowViewOnce, AppFeature.on(.viewOnce) {
                    Button {
                        viewOnce.toggle()
                        if viewOnce { caption = ""; captionFocused = false; scratchCover = nil }
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    } label: {
                        Image(systemName: viewOnce ? "1.circle.fill" : "1.circle")
                            .font(.system(size: 20))
                            .foregroundStyle(viewOnce ? Color(hex: 0x3DA1FD) : .primary)
                            .frame(width: 40, height: 40)   // matches the 40px bar; bottom-aligned
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // The same rule the other way: a cover picked greys View Once out.
                    // Only while the cover can really be sent: if Scratch Card went locked or off
                    // mid-edit, its button can no longer remove the cover, so View Once stays open.
                    .disabled(scratchCover != nil && scratchUsable)
                    .opacity(scratchCover != nil && scratchUsable ? 0.35 : 1)
                    .accessibilityHint(scratchCover != nil && scratchUsable ? "Not with a Scratch Card. Remove the cover first." : "")
                    }
                }
                .padding(.leading, 16).padding(.trailing, allowViewOnce ? 4 : 16).frame(minHeight: 40)
                .liquidGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: true)
                .onGeometryChange(for: CGFloat.self, of: { $0.frame(in: .global).minY }) { captionTopY = $0 }
                Button { send() } label: {
                    Group {
                        if settling {
                            ProgressView().tint(.white)   // the last filter is still being applied
                        } else {
                            Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        }
                    }
                    .frame(width: 40, height: 40)   // 40px send button (user spec)
                    .background(Color(hex: 0x3DA1FD), in: Circle())
                }
                .buttonStyle(StoryPressStyle())
                .accessibilityLabel("Send")   // audit 2026-11-26 (A10): was read as "Up Arrow"
            }
            }   // end else (non-edit-only caption+send)
        }
        .padding(.leading, Self.barLeading)
        .padding(.trailing, Self.barTrailing)
    }

    // One tool inside the shared glass capsule (crop · pen · HD · Scratch Card): 40pt tall, white
    // glyph; when on (HD, pen, a cover picked) an accent glyph on a soft round highlight inside the
    // capsule. The capsule itself carries the glass, so the buttons have none of their own.
    @ViewBuilder
    private func tool(_ icon: String, active: Bool, label: String? = nil, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let label {
                    Text(label).font(.system(size: label == "HD" ? 12 : 18, weight: .bold))
                } else {
                    Image(systemName: icon).font(.system(size: 16, weight: .medium))
                }
            }
            .foregroundStyle(active ? Color(hex: 0x3DA1FD) : .primary)
            .frame(width: 34, height: 34)
            .background(Circle().fill(Color.white.opacity(active ? 0.16 : 0)))
            .frame(width: 40, height: 40)
            .contentShape(Rectangle())
        }
        .buttonStyle(StoryPressStyle())
    }

    private func send() {
        // A double tap on Send posted the photo twice (audit, 2026-09-24): nothing disabled the
        // button while the screen was closing. One send per editor.
        guard !sent else { return }
        // The sender picked a cover, and the Plus state is read live: if Scratch Card went off or
        // locked meanwhile, the photo must not quietly go out uncovered. The cover is dropped and
        // the sender told, so the next Send is a normal photo they chose.
        if scratchCover != nil, !(viewOnce && allowViewOnce), !scratchUsable {
            scratchCover = nil
            scratchGoneAlert = true
            return
        }
        // The cover is decided HERE, at the tap the guard above passed (2026-11-30 audit): read again
        // after the settle, a Plus flip meanwhile turned it to nil and the photo went out open.
        let chosenCover: ScratchCover? = (viewOnce && allowViewOnce) ? nil : scratchCover
        let seed = scratchSeed
        sent = true
        whenSettled {
            // Scratch Card went off or locked while the edit settled: the same as the guard above,
            // never a fall-through to an open photo.
            if chosenCover != nil, !scratchUsable {
                sent = false
                scratchCover = nil
                scratchGoneAlert = true
                return
            }
            // Audit 2026-11-26 (A56): the JPEG is made off the main thread. A camera original
            // (12 MP or more, decoded lazily) used to be decoded and encoded inside this tap, and
            // the editor froze with Send held. The spinner the settle already uses shows meanwhile,
            // and the editor closes once the bytes exist (`onSend` may close it itself).
            let picture = flattenImage()
            let quality: CGFloat = hd ? 0.95 : 0.85
            let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
            let sendHD = hd, sendViewOnce = viewOnce && allowViewOnce
            let sendScratch = sendViewOnce ? nil : chosenCover
            let scratchSend = onSendScratch
            settling = true
            Task { @MainActor in
                let data = await Task.detached(priority: .userInitiated) {
                    EditorImageOps.jpeg(picture.image, composed: picture.composed, quality: quality)
                }.value
                settling = false
                if let cover = sendScratch, let scratchSend {
                    scratchSend(data, text, sendHD, cover, seed)
                } else {
                    onSend(data, text, sendHD, sendViewOnce)
                }
                if selfDismissOnSend { dismiss() }
            }
        }
    }

    // Edit-only: hand the flattened (cropped + drawn) image back to the multi-image screen.
    // Audit 2026-11-26 (A56): the picture itself, with no JPEG round trip on the main thread (it
    // cost a hitch on every Done and some quality); the send path encodes it later.
    @MainActor private func returnEdited() {
        guard !settling else { return }
        whenSettled {
            onReturn?(flattenImage().image)
            close()   // inline overlay → onClose; presented cover → dismiss
        }
    }

    /// The picture to send. `composed` is true when it is the drawing's canvas-sized composite
    /// (already small); false for the edited image itself, which `EditorImageOps.jpeg` bounds
    /// before encoding.
    @MainActor private func flattenImage() -> (image: UIImage, composed: Bool) {
        let base = edited
        // No drawing overlay → the edited image at its full size, up to the HD cap. (The
        // ImageRenderer path below rasterizes at screen size, which silently downscaled every sent
        // photo so the "HD" toggle did nothing.) The drawing path must still composite at canvas size.
        if drawing.bounds.isEmpty {
            return (base, false)
        }
        let size = canvasSize == .zero ? AppWindow.bounds.size : canvasSize
        let composed = ZStack {
            Image(uiImage: base).resizable().scaledToFit().frame(width: size.width, height: size.height)
            if !drawing.bounds.isEmpty {
                Image(uiImage: drawing.image(from: CGRect(origin: .zero, size: size), scale: UIScreen.main.scale)).resizable()
            }
        }
        .frame(width: size.width, height: size.height)
        let r = ImageRenderer(content: composed); r.scale = UIScreen.main.scale
        if let img = r.uiImage { return (img, true) }
        return (base, false)
    }
}

/// The editor's picture work, outside the view so it can run off the main thread.
enum EditorImageOps {
    static let filters: [(String, String?)] = [
        ("Original", nil), ("Vivid", "CIPhotoEffectChrome"), ("Mono", "CIPhotoEffectMono"),
        ("Fade", "CIPhotoEffectFade"), ("Noir", "CIPhotoEffectNoir"),
    ]
    private static let ctx = CIContext()

    /// Upright, decoded, and at most the largest send size on its long side.
    /// Audit 2026-11-26 (A56): the editor's send bytes, off the main thread. The edited image is
    /// bounded first (the HD cap the send path keeps anyway), so a camera original is never encoded
    /// at full size; a composite is already canvas-sized.
    static func jpeg(_ image: UIImage, composed: Bool, quality: CGFloat) -> Data {
        let src = composed ? image : bounded(image)
        return src.jpegData(compressionQuality: quality) ?? Data()
    }

    static func bounded(_ image: UIImage) -> UIImage {
        let maxSide = PhotoQuality.high.maxSide
        let px = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let longest = max(px.width, px.height)
        guard longest > maxSide else { return image }
        let f = maxSide / longest
        let target = CGSize(width: (px.width * f).rounded(), height: (px.height * f).rounded())
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        return UIGraphicsImageRenderer(size: target, format: fmt).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func filtered(_ image: UIImage, _ idx: Int) -> UIImage {
        guard idx != 0, let name = filters[idx].1, let ci = CIImage(image: image),
              let f = CIFilter(name: name) else { return image }
        f.setValue(ci, forKey: kCIInputImageKey)
        guard let out = f.outputImage, let cg = ctx.createCGImage(out, from: out.extent) else { return image }
        return UIImage(cgImage: cg, scale: image.scale, orientation: image.imageOrientation)
    }

    static func cropped(_ image: UIImage, aspect: CGFloat?) -> UIImage {
        guard let aspect, let cg = image.cgImage else { return image }
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        var cw = w, ch = h
        if w / h > aspect { cw = h * aspect } else { ch = w / aspect }
        let rect = CGRect(x: (w - cw) / 2, y: (h - ch) / 2, width: cw, height: ch)
        guard let cropped = cg.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
}

/// Whether the photo flying out of an attach tile has landed in the editor yet (see `arrival`).
final class EditorArrival: ObservableObject {
    @Published var landed: Bool
    /// The best picture so far, for an editor opened before its photo had fully loaded (an attach
    /// tile starts the flight on a rough picture). Nil = the one the editor was built with.
    @Published var image: UIImage?
    /// The full-resolution photo is in. False holds the tools (see `ChatImageEditor`).
    @Published var fullReady: Bool
    /// Run once by the story editor the moment it is on screen (owner 2026-10-18, build 969): its
    /// library tile flight starts HERE, in the same turn its controls start growing, so the picture
    /// and the controls run on one clock. Nil for every other editor.
    var onEnter: (() -> Void)?
    init(landed: Bool, fullReady: Bool = true) {
        self.landed = landed
        self.fullReady = fullReady
    }
}

extension ChatImageEditor {
    /// Offers Scratch Card (owner 2026-11-29) and sends a photo picked with a cover through `send`.
    /// `when: false` keeps the button away (a channel post, editing a message's media).
    func scratchSend(when allowed: Bool,
                     _ send: @escaping (_ image: Data, _ caption: String, _ hd: Bool, _ cover: ScratchCover,
                                        _ seed: String) -> Void) -> Self {
        var copy = self
        copy.onSendScratch = allowed ? send : nil
        return copy
    }
}

/// The receiver's Scratch Card cover (`ScratchBubbleCover`) over the photo in the send editor, with
/// the "Scratch" pill the receiver's card wears. Its blurred still is made from the photo as edited
/// now (filter, crop, drawing), keyed by that picture so a new edit gets a new still.
private struct EditorScratchCover: UIViewRepresentable {
    let cover: ScratchCover
    let seed: String
    let image: UIImage
    let ref: EditorCoverRef
    /// Holds the last picture seen, so its address cannot be reused by a new edit while it is
    /// compared, and a token per picture for the still key (2026-11-30 audit: keyed by the address,
    /// a crop that landed where the freed picture had been showed the old picture's still).
    final class Coordinator {
        var photo: UIImage?
        var token = UUID()
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeUIView(context: Context) -> ScratchBubbleCover {
        let v = ScratchBubbleCover(frame: .zero)
        ref.view = v
        return v
    }
    func updateUIView(_ v: ScratchBubbleCover, context: Context) {
        ref.view = v
        v.configure(cover: cover, seed: seed, showsPill: true)
        let photo = image
        let c = context.coordinator
        if c.photo !== photo {
            c.photo = photo
            c.token = UUID()
        }
        if cover.isGift {
            // The Gift's paper is opaque: no still is made under it.
            v.setStill(key: "editor:\(seed):\(c.token)", sharp: { nil }, rough: { nil })
        } else {
            v.setStill(key: "editor:\(seed):\(c.token)", sharp: { .image(photo) }, rough: { nil })
        }
    }
}

/// The editor's live cover view, read by the close to fly home what is on screen.
final class EditorCoverRef {
    weak var view: UIView?
}
