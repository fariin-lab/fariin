import SwiftUI
import UIKit
import Photos
import AVFoundation
import StoryUI   // StoryCanvas: the editor's wash, drawn into the flying card

// MARK: - Dark, including the parts SwiftUI does not own

/// Pin a whole PRESENTATION to dark — the UIKit chrome as well as the SwiftUI content.
///
/// `.environment(\.colorScheme, .dark)` is not enough and his screenshot is the proof: the picker
/// carried that pin already and still came up with a WHITE bar and a light segmented control over a
/// dark grid, on a light-mode phone. The reason is that those two are not SwiftUI. A NavigationStack
/// is a `UINavigationController` and a segmented `Picker` is a `UISegmentedControl`, and both resolve
/// their colours from the UIKit **trait collection**, which a SwiftUI environment value does not
/// touch. So the content went dark and the chrome stayed light — two themes at once, which is
/// exactly what he photographed.
///
/// `overrideUserInterfaceStyle` is the trait, and setting it on the presented view controller
/// cascades to every child controller and every subview under it. `StoryViewersSheetView` has done
/// precisely this since it was written, for precisely this reason — its search field and scroll
/// indicators came out light-on-light the same way.
///
/// Applied to the PRESENTED controller (climb to the top of this presentation's own chain) and not
/// to the window: this must darken the picker, not the app behind it.
private struct DarkPresentation: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView { Probe() }
    func updateUIView(_ v: UIView, context: Context) { (v as? Probe)?.pin() }

    final class Probe: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            pin()
        }

        func pin() {
            guard window != nil else { return }
            var responder: UIResponder? = self
            while let cur = responder {
                if let vc = cur as? UIViewController {
                    // The top of THIS presentation, so a NavigationStack's own controller cannot be
                    // the one that gets pinned while the bar above it belongs to its parent.
                    var top = vc
                    while let p = top.parent { top = p }
                    if top.overrideUserInterfaceStyle != .dark { top.overrideUserInterfaceStyle = .dark }
                    return
                }
                responder = cur.next
            }
        }
    }
}

extension View {
    /// Every story surface is dark whatever the phone is set to (owner's standing rule). Both halves
    /// of that: the SwiftUI environment for our own views, and the UIKit trait for the chrome.
    func storyAlwaysDark() -> some View {
        environment(\.colorScheme, .dark)
            .background(DarkPresentation().frame(width: 0, height: 0).allowsHitTesting(false))
    }

    /// A two-button confirmation that is dark on a light-mode phone. See `DarkConfirm`.
    func darkConfirm(_ title: String,
                     isPresented: Binding<Bool>,
                     destructive: String,
                     cancel: String = "Keep Editing",
                     onDestructive: @escaping () -> Void,
                     onCancel: @escaping () -> Void = {}) -> some View {
        background(
            DarkConfirm(title: title, isPresented: isPresented,
                        destructive: destructive, cancel: cancel,
                        onDestructive: onDestructive, onCancel: onCancel)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        )
    }
}

/// ⚠️ A CONFIRMATION THAT IS ACTUALLY DARK, BECAUSE `storyAlwaysDark` CANNOT REACH ONE.
///
/// His 2026-08-12 screenshot: "Discard this story?" comes up as a pale grey panel with black text,
/// over an editor that is entirely black, on a light-mode phone. The editor already carries
/// `storyAlwaysDark()`, and the note there claims it covers "this screen's alerts" — that claim is
/// what the screenshot disproves.
///
/// The reason is that pinning `overrideUserInterfaceStyle` on the presented controller only reaches
/// what is UNDER that controller. A SwiftUI `.alert` is not: it is presented into a presentation
/// context of its own, so the trait we set on the editor never gets a vote and the alert falls back
/// to the phone's setting. Nothing that can be written on the editor's side fixes that.
///
/// So the alert is presented as UIKit, and the style is set on the ALERT ITSELF, which is the one
/// place that cannot be overruled. Everything else about it is stock: same two buttons, same
/// destructive red, same cancel role — this replaces where it is presented from, not what it is.
///
/// ⚠️ `presented` IS A LATCH AND IT HAS TO BE. `updateUIViewController` runs many times for one
/// state change, and presenting an alert that is already up either throws or stacks two of them.
private struct DarkConfirm: UIViewControllerRepresentable {
    let title: String
    @Binding var isPresented: Bool
    let destructive: String
    let cancel: String
    let onDestructive: () -> Void
    let onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var presented = false }

    func makeUIViewController(context: Context) -> UIViewController {
        let vc = UIViewController()
        vc.view.backgroundColor = .clear
        vc.view.isUserInteractionEnabled = false
        return vc
    }

    func updateUIViewController(_ host: UIViewController, context: Context) {
        guard isPresented, !context.coordinator.presented, host.view.window != nil else {
            // The alert dismisses itself on either button, so there is nothing to take down here —
            // only the latch to re-arm once the binding comes back down.
            if !isPresented { context.coordinator.presented = false }
            return
        }
        context.coordinator.presented = true
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        // THE LINE THE WHOLE TYPE EXISTS FOR.
        alert.overrideUserInterfaceStyle = .dark
        alert.addAction(UIAlertAction(title: destructive, style: .destructive) { _ in
            isPresented = false
            context.coordinator.presented = false
            onDestructive()
        })
        alert.addAction(UIAlertAction(title: cancel, style: .cancel) { _ in
            isPresented = false
            context.coordinator.presented = false
            onCancel()
        })
        // From whatever is actually on screen: this host sits at zero size inside the editor, so it
        // is the editor's own presentation that puts the alert up, exactly as the SwiftUI one did.
        var presenter: UIViewController = host
        while let up = presenter.presentedViewController { presenter = up }
        presenter.present(alert, animated: true)
    }
}

// ADD STORY IS THE CAMERA (owner, 2026-08-03, with his reference shot: "when i click add story show
// this page this camera, old page remove"). The picker page that used to open first is now the
// LIBRARY behind the camera's bottom-left button, which is where every story camera keeps it.
//
// This type stays the flow's container because it owns every onward presentation — editor, video
// editor, text composer, audience sheet — and those must all hang off ONE view. The camera is simply
// its root now instead of a cover it raised.
//
//  • Camera: capture → StoryEditorView.
//  • CAMERA / TEXT switch → the text card on the same page → NEXT → audience sheet.
//  • Library button → the Photos / Albums grid, which is the only path that also takes VIDEO.
struct AddStorySheet: View {
    var onPosted: () -> Void = {}
    /// HOW THIS SCREEN PUTS ITSELF AWAY WHEN NOTHING PRESENTED IT.
    ///
    /// ⚠️ `@Environment(\.dismiss)` IS A NO-OP UNLESS SOMETHING IS PRESENTING YOU, and since the
    /// camera stopped being a `fullScreenCover` (see `StoryCameraDoor`, which slides it in from the
    /// left instead of up from the bottom) there is no presentation to end. Left alone, every close
    /// in here — the ✕, and every posted story — would have silently done nothing.
    ///
    /// The door passes a closer; when it is absent `dismiss()` still runs, so this type keeps
    /// working anywhere it IS presented normally.
    var onDismiss: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    /// The one way out, so a future close cannot pick the wrong one.
    private func closeSelf() {
        if let onDismiss { onDismiss() } else { dismiss() }
    }
    /// The way out after a POST, which is not the ✕'s slide: the picture flies into My Story
    /// (`StoryCameraDoor.closeAfterPost`). Absent, a post closes like the ✕.
    var onPostedClose: (() -> Void)? = nil
    private func closeAfterPost() {
        if let onPostedClose { onPostedClose() } else { closeSelf() }
    }
    @State private var editorImage: EditorImage?
    @State private var editorVideo: EditorVideo?
    /// THE EDITOR FOR SOMETHING PICKED IN THE LIBRARY, presented FROM the library sheet rather than
    /// from this root — which is the whole of the fix below, and why these are separate from
    /// `editorImage` / `editorVideo`. Two covers cannot be bound to one item while both the root and
    /// the sheet are in the hierarchy; they would fight over who presents.
    @State private var libraryEditorImage: EditorImage?
    @State private var libraryEditorVideo: EditorVideo?
    @State private var shareTextStory: StoryShareData?     // finished text story → the audience sheet
    @State private var showLibrary = false

    var body: some View {
        StoryCameraView(
            // ⚠️ RAISED WITHOUT ITS ANIMATION, WHICH IS THE WHOLE OF HIS "IT SLIDES UP FROM THE
            // BOTTOM". `.fullScreenCover` is a UIKit modal and `.coverVertical` is simply what a
            // modal does; there is no transition to style and nothing in the editor could have
            // caused it. His second screenshot caught it mid-slide, camera above and the editor's
            // rounded card climbing in below.
            //
            // Disabling animations for THIS state change alone — not with a `.transaction` on the
            // view, which would flatten the camera's own mode slide and everything else in it —
            // makes the cover replace rather than travel. The motion he asked for is then entirely
            // ours: the camera fades its buttons off the frozen photo (`handingOver`), the editor
            // fades its own in over the same picture (`chromeIn`). Nothing slides, so nothing has to
            // be caught up with.
            onCapture: { d in
                guard let ui = UIImage(data: d) else { return }
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { editorImage = EditorImage(ui) }
            },
            onClose: { closeSelf() },
            // A recorded clip goes to the SAME editor a library video opens in, so a story filmed
            // here and a story picked from Photos are trimmed and captioned the same way.
            // Same handover for a recording — his "dont forget is i reacord video use same
            // Transaction".
            onVideo: { url in
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { editorVideo = EditorVideo(url) }
            },
            // TEXT is a mode of the camera page now, not a cover raised over it, so the finished
            // story arrives here already rendered and goes straight to the audience sheet.
            onTextStory: { d, taps in shareTextStory = StoryShareData(data: d, stickers: taps) },
            onLibrary: { showLibrary = true })
        // ⛔ NOT FOLLOWING THE KEYBOARD WHILE AN EDITOR COVERS IT (owner 2026-11-05, build 1098 crash:
        // the emoji key froze the story editor inside the keyboard's tracking pass). Screens under a
        // full-screen cover are still laid out by that pass; one that follows the keyboard gives it
        // frames to animate that nobody can see. The camera keeps its keyboard for its own text mode.
        .ignoresSafeArea(.keyboard, edges: (editorImage != nil || editorVideo != nil || showLibrary) ? .bottom : [])
        // These two are the CAMERA's editors. A photo taken here closes back to the camera, which is
        // where it was taken. The library has its own pair, presented from the library itself.
        .fullScreenCover(item: $editorImage) { item in
            StoryEditorView(source: item.image, onPosted: { onPosted(); closeAfterPost() })
        }
        // ⚠️ A RECORDED CLIP OPENS THE COMPOSER, NOT A SCREEN OF ITS OWN — his three reports of two
        // story editors on the video path end here. See `StoryEditorView.sourceVideo`.
        .fullScreenCover(item: $editorVideo) { item in
            StoryEditorView.forVideo(url: item.url, onPosted: { onPosted(); closeAfterPost() })
        }
        // THE PICKER DOES NOT CLOSE WHEN YOU PICK (owner 2026-08-04: "the media picker should not
        // close automatically after I select a photo… only close it when I tap the close button").
        //
        // It used to close itself, hold the picture in a `pending` slot, and open the editor from the
        // ROOT once the sheet had finished dismissing — because a cover asked for while the sheet
        // above it is still going down silently never appears. Closing the editor then had to raise
        // the picker all over again, from the bottom, as a brand new presentation. That is the slide
        // out and slide back in he is seeing, twice per picture.
        //
        // Presenting the editor from INSIDE the sheet removes the whole problem rather than timing
        // around it: the picker stays exactly where it is, the editor covers it, and closing the
        // editor reveals the picker still sitting there with its scroll position intact.
        .sheet(isPresented: $showLibrary) {
            StoryLibraryPicker(
                onImage: { ui, id in openLibraryImage(ui, assetID: id) },
                onVideo: { url, id in openLibraryVideo(url, assetID: id) },
                flyScope: .story)
            // No text field on the picker, and the editor it presents types over it: see above.
            .ignoresSafeArea(.keyboard)
            .fullScreenCover(item: $libraryEditorImage) { item in
                StoryEditorView(source: item.image, onPosted: { onPosted(); closeAfterPost() },
                                sourceAssetID: item.assetID,
                                flySourceKey: item.flyKey,
                                arrival: item.arrival)
                    // Clear, so the flying copy and the picker show through until the photo lands,
                    // and a drag-close reveals the picker, not black. The editor paints its own black.
                    .presentationBackground(.clear)
            }
            .fullScreenCover(item: $libraryEditorVideo) { item in
                StoryEditorView.forVideo(url: item.url, assetID: item.assetID,
                                         onPosted: { onPosted(); closeAfterPost() },
                                         poster: item.poster, flySourceKey: item.flyKey,
                                         arrival: item.arrival)
                    .presentationBackground(.clear)   // as the photo's, above
            }
        }
        // Text story → audience sheet (was posting straight to "everyone", ignoring audience — M4).
        .sheet(item: $shareTextStory) { s in
            // ⚠️ AND ITS TAP AREAS. This dropped them on the floor until a text story could carry a
            // link: the photo editor reaches the same sheet by its own route (see `StoryEditorView`)
            // and passes them, so the field existed and this call simply never used it.
            ShareStorySheet(image: s.data, stickers: s.stickers,
                            onPosted: {
                                // ⛔ THE SAME FLIGHT AS A PHOTO (owner 2026-11-02): with nothing
                                // prepared the text story had no picture to fly into My Story.
                                StoryPostFlight.prepare(imageData: s.data, rect: StoryPostFlight.textCardRect,
                                                        cornerRadius: StoryPostFlight.textCardRadius)
                                onPosted(); closeAfterPost()
                            })
        }
    }

    // The asset id rides along so the editor's first item counts against the story's five and shows
    // as a tick the next time the + opens the picker. Nil for a camera capture, which has no asset.
    struct EditorImage: Identifiable {
        let id = UUID(); let image: UIImage; let assetID: String?
        /// The library tile it flew out of, and the flight's landing, for the zoom open/close.
        /// Nil = opened without a flight (the camera, or no tile on screen).
        var flyKey: String? = nil
        var arrival = EditorArrival(landed: true)
        init(_ i: UIImage, assetID: String? = nil) { image = i; self.assetID = assetID }
    }

    @State private var libraryFlying = false

    /// ⛔ A LIBRARY PHOTO ZOOMS OUT OF ITS TILE — owner 2026-10-18: it slid up from the bottom, which
    /// is only the cover's own slide; nothing ever flew. The reference's `MediaEditorScreen.animateIn`
    /// `.gallery`: the picture grows from the tile's rect into the story card over 0.4s on their
    /// cubic, the black under it fading in over 0.35s, while the editor's controls grow out of the
    /// same spot (`StoryEditorView.flySourceKey`). The pipeline is the attach editor's (`MediaOpen.fly`,
    /// `MediaPresentGate`, `InstantCover`); only the numbers are the story editor's.
    private func openLibraryImage(_ ui: UIImage, assetID: String?) {
        guard libraryEditorImage == nil, !libraryFlying else { return }
        let key = assetID.map { MediaOpenRects.key(.story, $0) }
        guard let key, MediaOpenRects.liveRect(key) != nil else {
            libraryEditorImage = EditorImage(ui, assetID: assetID)   // no tile: the plain cover
            return
        }
        libraryFlying = true
        Task {
            var copy = await Self.screenSized(ui)
            var rest = StoryEditorView.flyRest(for: ui)
            // ⛔ THE CANVAS FLIES WITH THE PHOTO — owner 2026-10-19: a wide photo opened on black and
            // its colour wash came in only after the landing. The editor's card (wash included) was
            // hidden for the flight and only the photo flew. The reference moves its whole preview
            // container, wash and all, its bounds opening from the tile's shape to the card. Flying
            // the card itself, aspect-filled into the tile, is the same picture: the wash grows out
            // with the photo and the landed card is identical to it. A portrait photo fills the card
            // already (rest corner 40), so it flies as it did.
            if let r = rest, r.cornerRadius == 0, let card = StoryEditorView.flyCardRect() {
                copy = await Self.cardComposite(photo: copy, colourSource: ui, card: card.size, photoRect: r.rect.offsetBy(dx: -card.minX, dy: -card.minY))
                rest = (card, 40)
            }
            var item = EditorImage(ui, assetID: assetID)
            item.flyKey = key
            item.arrival = EditorArrival(landed: false)
            let ready = item
            flyFromTile(key: key, copy: copy, rest: rest, arrival: item.arrival,
                        present: { libraryEditorImage = ready },
                        plain: { libraryEditorImage = EditorImage(ui, assetID: assetID) })
        }
    }

    /// The same flight for a clip (owner 2026-10-18, "go finish"): the reference flies a still for
    /// video too. Its first frame, at the moment the editor will show it, is the copy and the
    /// placeholder the editor wears (`StoryEditorView.forVideo(poster:)`), so the landing matches.
    private func openLibraryVideo(_ url: URL, assetID: String?) {
        guard libraryEditorVideo == nil, !libraryFlying else { return }
        let key = assetID.map { MediaOpenRects.key(.story, $0) }
        guard let key, MediaOpenRects.liveRect(key) != nil else {
            libraryEditorVideo = EditorVideo(url, assetID: assetID)
            return
        }
        libraryFlying = true
        Task {
            // `resolveSourceVideo`'s frame, same time and size, so its later swap changes nothing.
            let asset = AVURLAsset(url: url)
            let dur = (try? await asset.load(.duration).seconds) ?? 0
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 1200, height: 1200)
            let t = CMTime(seconds: min(0.1, max(0.01, dur / 2)), preferredTimescale: 600)
            guard let cg = try? await gen.image(at: t).image else {
                libraryFlying = false
                libraryEditorVideo = EditorVideo(url, assetID: assetID)
                return
            }
            let poster = UIImage(cgImage: cg)
            var item = EditorVideo(url, assetID: assetID)
            item.flyKey = key
            item.poster = poster
            item.arrival = EditorArrival(landed: false)
            let ready = item
            flyFromTile(key: key, copy: poster, rest: StoryEditorView.flyRest(for: poster, video: true),
                        arrival: item.arrival,
                        present: { libraryEditorVideo = ready },
                        plain: { libraryEditorVideo = EditorVideo(url, assetID: assetID) })
        }
    }

    /// A screen-sized copy of the picture, decoded off the main thread, so a 48 MP original cannot
    /// stall the flight's first frames. The editor keeps the full one.
    private static func screenSized(_ ui: UIImage) async -> UIImage {
        let px = AppWindow.bounds.size.applying(.init(scaleX: UIScreen.main.scale, y: UIScreen.main.scale))
        let fitted = AVMakeRect(aspectRatio: ui.size, insideRect: CGRect(origin: .zero, size: px)).size
        return await Task.detached(priority: .userInitiated) { ui.preparingThumbnail(of: fitted) ?? ui }.value
    }

    /// The story card as the editor first draws it: `StoryCanvas`'s wash (sampled from the full
    /// picture, as the editor samples it) with the photo at its rest. Off the main thread.
    private static func cardComposite(photo: UIImage, colourSource: UIImage, card: CGSize, photoRect: CGRect) async -> UIImage {
        await Task.detached(priority: .userInitiated) {
            let c = StoryCanvas.colours(of: colourSource)
            return UIGraphicsImageRenderer(size: card).image { ctx in
                let cg = ctx.cgContext
                if let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: [c.top.cgColor, c.bottom.cgColor] as CFArray, locations: [0, 1]) {
                    cg.drawLinearGradient(g, start: .zero, end: CGPoint(x: 0, y: card.height), options: [])
                }
                photo.draw(in: photoRect)
            }
        }.value
    }

    /// The flight itself, one for both kinds. `plain` = no tile or no window left to fly in.
    private func flyFromTile(key: String, copy: UIImage,
                             rest: (rect: CGRect, cornerRadius: CGFloat)?, arrival: EditorArrival,
                             present: @escaping () -> Void, plain: @escaping () -> Void) {
        guard MediaOpenRects.liveRect(key) != nil, let rest else {
            libraryFlying = false
            plain()
            return
        }
        // ⛔ ONE CLOCK FOR THE PICTURE AND THE CONTROLS — owner 2026-10-18, build 969: "the zoom
        // flashes and shakes at about 90% ... after it lands at 100% the position changes again".
        // The copy used to leave the tile at the TAP and the editor came up over it later, once it
        // was built, so its controls' 0.4s growth started 0.1-0.2s behind the picture. The whole
        // editor tree carries that growth (`StoryEditorView` `flyEntry`), its photo included, and the
        // photo is shown the moment the copy lands: it appeared over the landed copy still a few
        // percent small and off centre and then kept moving. Theirs moves the preview and the
        // controls in one `animateIn`, from one start, after the screen has its layout. So the
        // editor is raised first, invisible (no black, no photo, controls at 0), and the flight
        // starts from its first hop, in the same turn as its controls (`arrival.onEnter`).
        arrival.onEnter = {
            // `InstantCover` holds UIKit animations off for 0.15s after the raise, and the editor
            // is usually on screen inside that: the flight must move, so the hold ends here.
            InstantCover.release()
            // Read now, not at the tap: the grid may have moved while the editor was built.
            guard let from = MediaOpenRects.liveRect(key) else {
                arrival.landed = true
                libraryFlying = false
                return
            }
            // The tile is hidden for the flight so the picture is never on screen twice. Hidden
            // here, not at the tap, so it stays put while the (invisible) editor is being built.
            MediaSourceVisibility.shared.hide(key)
            MediaOpen.fly(image: copy, from: from, sourceCornerRadius: 0,
                          clip: MediaOpenRects.liveViewRect(MediaOpenRects.key(.story, "grid")),
                          to: rest.rect, destinationCornerRadius: rest.cornerRadius,
                          timing: MediaOpen.storyEditorCurve,
                          timingDuration: MediaOpen.storyEditorDuration,
                          backdropFade: MediaOpen.storyEditorBackdropIn,
                          // Under the editor, so its controls grow in OVER the picture, as theirs do.
                          under: Self.topPresentedContainer(),
                          // Empty: the editor is already up. Passed so the copy is held 0.05s past
                          // the landing, the frames the editor needs to draw its own photo.
                          onStart: {}) {
                arrival.landed = true
                libraryFlying = false
                // The editor is opaque over the tile by now; give it back for the close to find.
                DispatchQueue.main.async { MediaSourceVisibility.shared.reveal() }
            }
        }
        MediaPresentGate.present { InstantCover.run { present() } }   // no system slide
        // An editor that never comes up (a dropped presentation) must not hold every later tap.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            guard arrival.onEnter != nil else { return }
            arrival.onEnter = nil
            arrival.landed = true
            libraryFlying = false
        }
    }

    /// The window's top presentation container: the story editor's, once it is up.
    private static func topPresentedContainer() -> UIView? {
        guard let win = UIApplication.shared.connectedScenes
                .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first,
              var top = win.rootViewController else { return nil }
        while let next = top.presentedViewController, !next.isBeingDismissed { top = next }
        // Nothing presented means no editor yet: no container to stay under (the old order).
        guard top !== win.rootViewController else { return nil }
        var v: UIView? = top.view
        while let s = v?.superview, s !== win { v = s }
        return v?.superview === win ? v : nil
    }
    struct EditorVideo: Identifiable {
        let id = UUID(); let url: URL; let assetID: String?
        /// A library tile flight, as `EditorImage`'s; `poster` is the clip's first frame it flies.
        var flyKey: String? = nil
        var poster: UIImage? = nil
        var arrival = EditorArrival(landed: true)
        init(_ u: URL, assetID: String? = nil) { url = u; self.assetID = assetID }
    }

}

// MARK: - The app's own media picker

/// The Photos/Albums grid behind the story camera's library button — ONE component now, because the
/// composers' + must open THIS and never Apple's PhotosPicker (owner 2026-08-05: "Never fall back to
/// Apple's Photo Picker"). It always offers BOTH photos and videos, whatever the post already holds,
/// and it does not close itself when you pick (owner rule): the host decides what a pick does, and
/// the X is the only thing that closes it.
/// One resolved thing the picker hands back. The batch path returns these in the order they were
/// TAPPED, which is the order they will appear in the editor's strip.
struct StoryPick {
    enum Kind {
        case image(UIImage)
        case video(URL)
    }
    let kind: Kind
    /// WHICH LIBRARY ASSET THIS CAME FROM, and it is what lets the picker and the post stay in step.
    ///
    /// The five-item ceiling is the POST's, not one picker session's, so on the next + the picker has
    /// to show what the post already holds as ticks — and to do that it needs a name for each item
    /// that survives being turned into a `UIImage` or an exported file. The asset's local identifier
    /// is that name. Nil for anything with no asset behind it (a camera capture), which still spends
    /// budget but cannot be ticked.
    let assetID: String?

    static func image(_ i: UIImage, assetID: String? = nil) -> StoryPick { .init(kind: .image(i), assetID: assetID) }
    static func video(_ u: URL, assetID: String? = nil) -> StoryPick { .init(kind: .video(u), assetID: assetID) }
}

struct StoryLibraryPicker: View {
    var onImage: (UIImage, String?) -> Void
    var onVideo: (URL, String?) -> Void
    /// TICK SEVERAL, THEN ADD THEM ALL AT ONCE (owner 2026-08-07: "i cant add one by one that soo
    /// hard… make selete only when i click that button, after selete photo picker show preview
    /// images i seleted and add button, when i add go direct"). Off by default so the CREATE flow in
    /// `AddStorySheet` is untouched — there the first tap raises the editor, which is a different
    /// intent. The two editors' + button turns it on.
    var allowsMultiple: Bool = false
    /// WHAT THE POST ALREADY HOLDS, as asset identifiers in strip order — ticked the moment this
    /// opens, and the reason the ceiling cannot reset.
    ///
    /// His 2026-08-11 report: pick five, Add, tap + again, and the picker offered five MORE, for
    /// ever. The limit was a property of one picker session because `picked` is this view's own
    /// state and a sheet is built fresh every time it is presented. Seeding it from the post makes
    /// the ceiling the POST's, which is what it was always meant to be, and it also answers the
    /// second half of his spec: at the limit the + must still open and SHOW what is already chosen,
    /// so something can be taken off to make room rather than the button doing nothing.
    var preselected: [String] = []
    /// Items in the post that did NOT come from this picker — a camera capture. They spend budget
    /// and cannot be shown as ticks, because there is no asset to tick.
    var reservedCount: Int = 0
    /// Add/Done: what the person took OFF (asset ids the host removes) and what they added, in tap
    /// order. One callback for both halves so the host applies the whole change as one move — the
    /// picker's selection IS the post's selection, which is his "must always stay synchronized".
    var onApply: ((_ removed: [String], _ added: [StoryPick]) -> Void)? = nil
    /// ⛔ CREATE STICKER OPENS THIS PICKER, NOT APPLE'S — owner 2026-10-18. A sticker is made from a
    /// photo, so that door hides the videos. Off for every story door, which keeps both kinds.
    var photosOnly: Bool = false
    /// Set by a door that flies the picked photo out of its tile (Create Sticker): each tile and the
    /// grid register in `MediaOpenRects` under this scope, so the open can leave from the tile and
    /// the close can land back on it. Nil (the story doors) registers nothing.
    var flyScope: MediaOpenRects.Scope? = nil
    /// The one action on a tile's long-press platter in single-pick mode.
    var pickLabel: String = "Add to Story"
    /// RAW VIDEO PICK (video sticker maker, 2026-12-01): a picked video is handed back as its asset,
    /// not resolved here: no 10-minute check, no export. The maker reads it in place and shows its
    /// own download progress for an iCloud clip. Nil for every other door, which is unchanged.
    var onVideoAsset: ((PHAsset) -> Void)? = nil
    /// ⛔ PHOTOS SENT AS FILES — owner 2026-11-08: the chat's Add files page opens THIS picker, and
    /// what is ticked goes out as file messages carrying the original bytes. When set, the button
    /// reads "Send N" and hands back the raw assets in tap order without resolving them to images
    /// (the host exports each original itself). Nil for every story door, which is unchanged.
    var onSendAssets: (([PHAsset]) -> Void)? = nil
    /// The ceiling for a door that is not a story (the story's own is `storyLimit`).
    var maxPicks: Int? = nil
    private var fileMode: Bool { onSendAssets != nil }
    @Environment(\.dismiss) private var dismiss
    @StateObject private var store = PhotoGridStore()
    @State private var tab = 0                 // 0 = Photos, 1 = Albums
    @State private var openAlbum: AlbumInfo?
    @State private var loadingVideo = false   // brief spinner while a (possibly iCloud) video resolves
    @State private var tooLongVideo = false   // pick over the 10-minute ceiling
    /// Chosen assets, in tap order. Identifiers rather than PHAssets so the same asset reached from
    /// the Photos tab and from inside an Album is one selection, not two.
    @State private var picked: [PHAsset] = []
    /// What was already in the post when this opened, so Add can tell a NEW pick from one that is
    /// merely still ticked — and so a tick turned OFF is reported as a removal.
    @State private var initialIDs: Set<String> = []
    @State private var seeded = false
    @State private var resolving = false      // Add tapped: fetching the full images / video files
    /// THE WHOLE POST'S CEILING, not one batch's. Each image is held at full resolution, and this is
    /// the one place that can add a handful in a single tap.
    ///
    /// FIVE, on the owner's word (2026-08-10): "story limit when you chose select now 10 plz make it
    /// 5 only". It was ten. The memory argument gets better rather than worse with the smaller
    /// number, so there is nothing to weigh here — halving the worst case halves the peak the editor
    /// has to hold at full resolution.
    private static let storyLimit = 5
    /// How many ticks this session may hold: the ceiling less whatever is in the post that cannot be
    /// shown here (a camera capture). Everything else in the post is already ticked, so it counts
    /// itself.
    private var limit: Int { max(0, (maxPicks ?? Self.storyLimit) - reservedCount - unresolvedCount) }
    /// Ids the post holds that the library will no longer resolve — the photo was deleted since it
    /// was picked. They cannot be ticked, and they are still in the post, so they spend budget the
    /// same way a camera capture does. Without this the ceiling would quietly hand back a free slot
    /// for every one of them.
    @State private var unresolvedCount = 0
    /// The ticks that were not there when this opened — what Add actually has to fetch, and the
    /// number on the button.
    private var freshPicks: [PHAsset] { picked.filter { !initialIDs.contains($0.localIdentifier) } }
    @State private var tooMany = false
    /// A batch where some, or all, of the ticks would not resolve: an iCloud original that will not
    /// come down, or a video whose file cannot be exported. The count so the notice can say how many
    /// were lost, and the ones that DID resolve so they still go through when he taps OK. Handing
    /// them over BEFORE the notice is answered is not an option: dismissing this sheet takes its
    /// alert down with it, which is a message he would never see. See `addPicked`.
    @State private var someFailed = false
    @State private var failedCount = 0
    @State private var resolvedBatch: [StoryPick] = []
    /// The removals waiting on that same notice, so taking something off and adding something else
    /// stays one move even when part of the batch would not open.
    @State private var resolvedRemoved: [String] = []
    /// ⛔ THE + REOPENS THE FOLDER THE LAST PICK CAME FROM — owner, 2026-10-12: "I navigate to a
    /// folder and pick an image; then the + next to the caption opens the library from the
    /// beginning again. Make it reopen the same folder." Written at pick time (`pick`): the album
    /// the picture was taken from, or nothing for a pick from the Photos tab. Read when the editors'
    /// + opens this picker (`allowsMultiple`), once the albums have loaded. The create flow, where
    /// the first tap raises the editor, is untouched.
    @AppStorage("story.picker.lastAlbum") private var lastAlbumID = ""
    @State private var reopenedAlbum = false

    private func reopenLastAlbum() {
        // ⛔ THE ONE FOLDER, FETCHED ON ITS OWN AT THE OPEN (owner, 2026-10-12, on 877: "it shows
        // Recents for seconds, then goes to the folder"). Waiting for the album list meant waiting
        // for `load` and then `loadAlbums`, which counts every album on the phone. PhotoKit finds one
        // album by its id at once, so the picker lands in it on its first frame.
        guard allowsMultiple, !fileMode, !reopenedAlbum, !lastAlbumID.isEmpty,
              let album = (store.pinned + store.albums).first(where: { $0.id == lastAlbumID })
                ?? store.album(id: lastAlbumID) else { return }
        reopenedAlbum = true
        tab = 1
        // Straight into the folder, not a push animation on a sheet that has just appeared.
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t) { openAlbum = album }
    }

    private let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                // APPLE'S CONTROL, NOT SWIFTUI'S PICTURE OF IT (owner 2026-08-11: "change to the
                // other design for apple, not custom").
                //
                // This was `Picker(.segmented)`, and the trap is already written down from the
                // camera bar's five attempts: **SwiftUI's segmented Picker does not render as the
                // system's glass control here.** It is documented as the same control, but SwiftUI
                // drives it through its own appearance path and it comes out as the flat grey track
                // in his screenshot. UIKit's `UISegmentedControl`, handed nothing at all, draws the
                // real thing. See `ComposerTypeSwitch` in StoryCameraView.
                //
                // Deliberately its OWN representable rather than sharing the camera's: that one is
                // the reference app's control down to the uppercase titles and the 14pt rounded font, it took
                // five attempts to get right, and it ships on a screen this one has no business
                // changing. Same rule, different words.
                // ⚠️ `.fixedSize(vertical:)`, NOT `.frame(height:)`, AND THAT IS THE WHOLE OF HIS
                // "make it 40px" ON THIS BAR.
                //
                // A `.frame(height: 40)` gives the representable a 40pt SLOT; it does not make the
                // control 40pt tall. UIKit lays the segmented control out at its own intrinsic
                // height inside that slot and centres it, so the capsule he can actually see came
                // out around 34 with three points of dead space above and below it. Asking for the
                // vertical intrinsic to be honoured makes the control ITSELF the 40, which is how
                // the camera's CAMERA/TEXT bar got to the same number he approved there.
                //
                // Horizontal is deliberately NOT fixed: the segments still split the full width.
                if tab == 0 { photosTab } else { collectionsTab }
                if allowsMultiple, !picked.isEmpty { selectionBar }
            }
            // ONE BLACK, not two. The theme fix made the bar dark; it did not make it the SAME dark.
            //
            // A navigation bar's default background is a translucent chrome material, so it sits a
            // few percent lighter than the content under it and picks up a faint colour cast from
            // whatever it is blurring — his "why is the top green and the bottom the real dark". The
            // segmented control's row had the same problem for the same reason: no background of its
            // own, so it showed whatever the bar was drawing behind it.
            //
            // Pinning both to `systemBackground` — which under this screen's forced-dark trait is the
            // same black the grid and the album list already use — means there is one colour on the
            // screen and nothing left to sample.
            .background(Color(.systemBackground))
            // ⛔ AND THEN THE PIN CAME OFF AGAIN (owner, 2026-08-20: "black border only
            // appearing before scroll … like apple style … follow apple guidelines").
            //
            // Pinning it solved the two-blacks problem by making the bar a wall: opaque from the
            // first frame, so the grid began BELOW it and the top of the screen was a black band
            // with an X in it. Apple's bars do not do that. They are transparent while the scroll
            // is at rest at the top and grow their material only once content is actually behind
            // them — the scroll edge effect — which is what makes the photographs look like they
            // slide UNDER the controls instead of stopping at them.
            //
            // Leaving both modifiers off is that behaviour; `.automatic` is the default. The colour
            // cast that forced the pin is not a risk any more for the reason written at the top of
            // this file: the screen is held in a dark trait, so the material it blurs and the grid
            // it blurs are the same black to begin with.
            // ⛔ NO TITLE, AND THE SWITCH RIDES THE BAR (owner, 2026-08-20, with the reference shot).
            // "Add to Story" was a word for a screen that is obviously a picker: it took the middle
            // of the bar, pushed the Photos/Collections switch onto a row of its own underneath, and
            // cost the grid a whole band of height to say something the grid already says.
            //
            // One row now: the app's standard glass X on the left, the switch in the middle. Both
            // are Liquid Glass, which is what the rest of this app's sheets use and what the
            // reference shows.
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // ⚠️ `sharedBackgroundVisibility(.hidden)` ON iOS 26, OR THE X IS DRAWN TWICE.
                // `CloseXButton` is itself a glass circle, and from 26 a toolbar item puts its own
                // glass behind whatever it holds — so the button came out as a circle inside a
                // circle, which is the owner's "duplicate X". `SendContactSheet` already carries
                // this exact guard for the same button.
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .topBarLeading) { CloseXButton { dismiss() } }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .topBarLeading) { CloseXButton { dismiss() } }
                }
                ToolbarItem(placement: .principal) {
                    // ⛔ APPLE'S OWN SEGMENTED CONTROL, NOT OURS (owner, 2026-08-20: make it exactly
                    // the calls page's All/Missed bar, "native Apple", not custom). That bar is a
                    // plain `Picker` with `.pickerStyle(.segmented)` in the principal slot, so this
                    // is the same three lines — the width is wider only because the words are.
                    Picker("", selection: $tab) {
                        Text("Photos").tag(0)
                        Text("Collections").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 220)
                }
            }
            .navigationDestination(item: $openAlbum) { album in albumGrid(album) }
            .overlay { if loadingVideo { ProgressView().controlSize(.large).tint(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity).background(.black.opacity(0.35)) } }
            .alert("That's the limit", isPresented: $tooMany) {
                Button("OK", role: .cancel) {}
            } message: {
                // The old wording — "add these first, then tap + again for more" — described the bug
                // it was written under: the ceiling reset on every +, so it really was per batch.
                // It is the post's ceiling now, and the way past it is to take something off.
                Text(fileMode
                     ? "You can send up to \(maxPicks ?? Self.storyLimit) photos at once."
                     : "A story can hold \(Self.storyLimit) photos and videos. Take one off to add another.")
            }
            .alert("Couldn't add everything", isPresented: $someFailed) {
                Button("OK", role: .cancel) {
                    let batch = resolvedBatch
                    let removed = resolvedRemoved
                    resolvedBatch = []
                    resolvedRemoved = []
                    failedCount = 0
                    // Only close on the way out if something is actually being taken along. When
                    // nothing resolved, the picker stays open with the ticks still on, so trying
                    // again is one tap rather than finding everything from scratch.
                    //
                    // ⚠️ AND THE REMOVALS GO WITH IT, ALL OR NOTHING. Applying them on their own
                    // here would take items OUT of the post while the replacements he picked failed
                    // to arrive — a net loss he never asked for. Staying open keeps the post exactly
                    // as it was and his ticks exactly where he left them.
                    guard !batch.isEmpty else { return }
                    onApply?(removed, batch)
                    dismiss()
                }
            } message: {
                Text(resolvedBatch.isEmpty
                     ? "None of what you picked would open. They may still be downloading from iCloud. Give it a moment and try again."
                     : "\(failedCount) of them wouldn't open, so the rest were added. They may still be downloading from iCloud.")
            }
            .alert("That video is too long", isPresented: $tooLongVideo) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Stories can be up to \(Limits.storyVideoPickSeconds / 60) minutes. Longer videos are posted as several stories, but this one is past the limit.")
            }
            // Asked for HERE, not on the camera: opening the camera should not raise a photo-library
            // permission prompt for a screen that is not showing the library yet.
            // ⚠️ `loadAlbums()` IS NOT CALLED HERE ANY MORE. It used to start beside `load()` and
            // race it through PhotoKit for the tab nobody is looking at; `load()` chains it once the
            // grid has its list. See both.
            // Before the first frame, so the + never shows Recents first. See `reopenLastAlbum`.
            .onAppear { store.photosOnly = photosOnly; reopenLastAlbum() }
            .task { store.photosOnly = photosOnly; store.load(); seedFromPost() }
            // The albums arrive after the grid (`load` chains `loadAlbums`); the + lands in the last
            // folder the moment they are here.
            .onChange(of: store.pinned.count + store.albums.count) { _, _ in reopenLastAlbum() }
        }
        // ALWAYS DARK, like every story surface (owner's standing rule). On the picker itself so
        // every presentation — the camera's library button and both editors' + — is dark without
        // each caller remembering.
        //
        // THE ENVIRONMENT VALUE ALONE WAS NOT ENOUGH and the comment that used to sit here said it
        // was. It claimed the environment is "what the chrome and controls actually read", and his
        // 2026-08-06 screenshot says otherwise: white bar, light segmented control, dark grid, all
        // at once. The bar and the control are UIKit and read the trait. See `storyAlwaysDark`.
        .storyAlwaysDark()
        // ⚠️ THE SHEET'S OWN BACKDROP, which is NOT the content's background.
        //
        // His 2026-08-07 screenshot, both top corners circled: a white sliver in the rounded corners
        // of the picker sheet. The grid and the bar are painted `systemBackground` and forced dark,
        // so the CONTENT was black — but a sheet is a UIKit presentation with its own surface behind
        // that content, and the rounded corners are exactly where it shows. In light mode that
        // surface is white, so the only place it was visible was two little wedges at the top.
        //
        // On the picker itself rather than on its three call sites, for the same reason
        // `storyAlwaysDark` lives here: every door that opens this thing should get it without
        // remembering to.
        .presentationBackground(.black)
    }

    // MARK: - Photos tab
    private var photosTab: some View {
        ScrollView {
            // The Text card and the Camera tile are gone: the camera screen in front of this one owns
            // both, and offering them twice is how a picker turns back into a menu.
            VStack(spacing: 0) {
                if store.limited { limitedAccessRow }
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(shown(store.assets), id: \.localIdentifier) { asset in tile(asset) }
                }
                .padding(.horizontal, 2)
            }
        }
        .background { gridAnchor }
        .overlay { if store.accessDenied { photosAccessOff } }
    }

    /// LIMITED PHOTOS ACCESS (only some photos shared with the app): the system's own Select More
    /// Photos sheet, then the grid and the albums are fetched again so the new picks show at once.
    /// Without this a person who shared a few photos had no way, from here, to reach the rest.
    private var limitedAccessRow: some View {
        HStack(spacing: 10) {
            Text("You've allowed access to some photos only.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button("Select More") { presentLimitedPicker() }
                .font(.footnote.weight(.semibold))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func presentLimitedPicker() {
        var top = AppWindow.rootViewController
        while let p = top?.presentedViewController { top = p }
        guard let top else { return }
        PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: top) { _ in
            DispatchQueue.main.async { store.reload() }
        }
    }

    /// An album (or the whole library) with nothing this picker can show: say so, never a blank page.
    private var emptyAlbumNotice: some View {
        VStack(spacing: 12) {
            Text(photosOnly ? "No Photos" : "No Photos or Videos").font(.headline)
            if store.limited {
                Text("You've allowed access to some photos only.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Select More Photos") { presentLimitedPicker() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(32)
    }

    /// Everything, or only the photos for a door that asked for them (`photosOnly`).
    private func shown(_ assets: [PHAsset]) -> [PHAsset] {
        photosOnly ? assets.filter { $0.mediaType == .image } : assets
    }

    /// The grid's own frame for a flying door (`flyScope`): the open and the close are clipped to it,
    /// as the attach grid's are (`MediaOpenRects.attachGridKey`).
    @ViewBuilder private var gridAnchor: some View {
        if let flyScope { MediaViewAnchor(key: MediaOpenRects.key(flyScope, "grid")) }
    }

    /// 2026-09-24 decision D22: Photos access refused. Same title and Open Settings button as the
    /// app's other "access is off" prompts (see `ChatsSettingsView`), shown in place of the empty
    /// grid. Coming back from Settings asks again, so a new yes fills the grid without reopening.
    private var photosAccessOff: some View {
        VStack(spacing: 12) {
            Text("Photos access is off").font(.headline)
            Text(fileMode ? "Allow Photos access in Settings to send photos as files."
                          : "Allow Photos access in Settings to add photos and videos to your story.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Open Settings") {
                if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
            }
            .buttonStyle(.borderedProminent)
            // Audit M21: the app's tint is `.primary`, so on this dark sheet the default prominent
            // pill was a white fill under its white label. The action colour pair, as GroupStatsView uses.
            .tint(Color.fariinAction)
            .foregroundStyle(Color.onFariinAction)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(.systemBackground))
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
            store.load()
        }
    }

    // MARK: - The selection bar
    //
    // His spec in his own words: "after selete photo picker Show preview images i seleted and add
    // button, when i add go direct". So the previews are the thing that tells him what he has, each
    // one can be taken back off without hunting for it in the grid again, and Add is the only way
    // out with them.
    private var selectionBar: some View {
        VStack(spacing: 0) {
            Divider().overlay(Color.white.opacity(0.12))
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(picked, id: \.localIdentifier) { asset in
                            StoryThumb(asset: asset, store: store)
                                .frame(width: 52, height: 52)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                // Tap a preview to drop it. The grid's own tick does the same, but
                                // the picture he is looking at is the one he wants to remove.
                                .overlay(alignment: .topTrailing) {
                                    Image(systemName: "xmark.circle.fill")
                                        .font(.system(size: 15))
                                        .symbolRenderingMode(.palette)
                                        .foregroundStyle(.white, .black.opacity(0.6))
                                        .padding(2)
                                }
                                .onTapGesture { toggle(asset) }
                        }
                    }
                    .padding(.vertical, 10)
                }
                Button {
                    addPicked()
                } label: {
                    // ⚠️ WHITE ON WHITE, AND THIS IS WHY. The app is monochrome: `KulanApp` sets
                    // `.tint(.primary)` so there is no system blue anywhere, which makes
                    // `Color.accentColor` here exactly `Color.primary`. This sheet is forced DARK
                    // (`DarkPresentation`), and `.primary` in the dark is white — so the pill was a
                    // white capsule carrying white text. His screenshot: a blank white lozenge with
                    // three items waiting in the tray and no way to see what the button says.
                    //
                    // A filled pill in a monochrome app takes the BACKGROUND colour as its label,
                    // never a hardcoded white. That is what every other filled control in the app
                    // does, and it stays legible whichever way the sheet is themed.
                    // ⚠️ IT COUNTS WHAT IS BEING ADDED, NOT WHAT IS TICKED. With the post's items
                    // ticked from the start, "Add 5" over five pictures that are already in the
                    // story would be a lie — and the same button is now also the way OUT of a
                    // change that only took something off, which is what "Done" says.
                    Text(freshPicks.isEmpty ? "Done" : "\(fileMode ? "Send" : "Add") \(freshPicks.count)")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Color.onFariinAction)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(Color.fariinAction, in: Capsule())   // one action colour
                }
                .disabled(resolving)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 6)
        }
        .background(Color(.systemBackground))
    }

    /// TICK WHAT THE POST ALREADY HOLDS, once, before anything is drawn.
    ///
    /// ⚠️ THE FETCH DOES NOT PROMISE THE ORDER YOU ASKED IN. `fetchAssets(withLocalIdentifiers:)`
    /// returns them in its own order, and the tick numbers are the order they will appear in the
    /// story — so the result is indexed and then read back in `preselected`'s order. An id that no
    /// longer resolves (the photo was deleted from the library since it was picked) simply drops
    /// out: it stays in the post, and `reservedCount` is not adjusted for it, so at worst the person
    /// is offered one slot fewer than the ceiling. Refusing to open over it would be much worse.
    private func seedFromPost() {
        guard allowsMultiple, !seeded else { return }
        seeded = true
        guard !preselected.isEmpty else { return }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: preselected, options: nil)
        var byID: [String: PHAsset] = [:]
        result.enumerateObjects { asset, _, _ in byID[asset.localIdentifier] = asset }
        picked = preselected.compactMap { byID[$0] }
        initialIDs = Set(picked.map(\.localIdentifier))
        unresolvedCount = max(0, preselected.count - picked.count)
    }

    private func toggle(_ asset: PHAsset) {
        if let i = picked.firstIndex(where: { $0.localIdentifier == asset.localIdentifier }) {
            picked.remove(at: i)
            return
        }
        // The 10-minute rule is checked HERE as well as on the single-tap path, so a clip that can
        // never be posted is refused while he is choosing rather than after he has committed to a
        // batch and waited for it to resolve.
        if asset.mediaType == .video, asset.duration > Double(Limits.storyVideoPickSeconds) + 1 {
            tooLongVideo = true
            return
        }
        guard picked.count < limit else { tooMany = true; return }
        picked.append(asset)
    }

    /// Resolve everything, IN TAP ORDER, then hand the batch over and close.
    ///
    /// Sequential rather than a task group on purpose: an iCloud fetch of ten originals in parallel
    /// is how a picker runs the phone out of memory, and the spinner is already covering the wait.
    /// A single item that fails to resolve is skipped rather than failing the batch, but it is
    /// COUNTED and said out loud: see the notice below.
    private func addPicked() {
        guard !resolving else { return }
        // WHAT CAME OFF is as much a part of this as what went on: a tick that was on when this
        // opened and is off now means that item leaves the post. His spec in as many words — "if
        // they want to replace something, they must first deselect an existing item".
        let stillPicked = Set(picked.map(\.localIdentifier))
        let removed = initialIDs.filter { !stillPicked.contains($0) }
        let chosen = freshPicks
        // Nothing new to fetch, so there is nothing to wait for: this is the Done case, where the
        // only change is what was taken off (or nothing at all, and the post is left as it is).
        guard !chosen.isEmpty else {
            onApply?(Array(removed), [])
            dismiss()
            return
        }
        // Files door: the host exports each original itself, so nothing is resolved here.
        if let onSendAssets {
            onSendAssets(chosen)
            dismiss()
            return
        }
        resolving = true
        Task {
            var out: [StoryPick] = []
            for asset in chosen {
                if asset.mediaType == .video {
                    if let url = await store.videoURL(asset) { out.append(.video(url, assetID: asset.localIdentifier)) }
                } else if let ui = await store.fullImage(asset) {
                    out.append(.image(ui, assetID: asset.localIdentifier))
                }
            }
            await MainActor.run {
                resolving = false
                // NOTHING IS DROPPED IN SILENCE ANY MORE. Every failed resolve was skipped without a
                // word and an empty result returned on the spot, so ticking four could add two, or
                // none, and the sheet simply sat there. From the outside that is the Add button not
                // working. Say how many did not come through, in the same plain style as the other
                // two refusals on this screen, and hand over the ones that did.
                let missing = chosen.count - out.count
                if missing > 0 {
                    resolvedBatch = out
                    resolvedRemoved = Array(removed)
                    failedCount = missing
                    someFailed = true
                    return
                }
                onApply?(Array(removed), out)
                dismiss()
            }
        }
    }

    // MARK: - Collections tab
    //
    // APPLE'S SHAPE, NOT OUR OWN (owner 2026-08-11, with the layout drawn out): Recents and
    // Favourites pinned at the top with no heading, then a big **Albums** heading and everything
    // else under it. What was here was a plain `List` of 54pt thumbnails with a chevron on each
    // row — the system's default list, which is exactly what he means by "custom": it looks like a
    // settings screen, not like Photos.
    //
    // Rebuilt as a scroll of plain rows so the numbers are ours to match his drawing: an 80pt
    // rounded-square cover, the title over its count, and a hairline that starts at the cover's own
    // leading edge. No chevron — Photos has none, and a row that is entirely tappable does not need
    // one to say so.
    private var collectionsTab: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(store.pinned.enumerated()), id: \.element.id) { i, album in
                    albumRow(album)
                    if i < store.pinned.count - 1 { rowDivider }
                }
                if !store.albums.isEmpty {
                    Text("Albums")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, Self.rowInset)
                        // Air above it, because it is a section break and not another row. Less
                        // underneath: the hairline below belongs to the first album, not to this.
                        .padding(.top, store.pinned.isEmpty ? 8 : 26)
                        .padding(.bottom, 10)
                    rowDivider
                }
                ForEach(Array(store.albums.enumerated()), id: \.element.id) { i, album in
                    albumRow(album)
                    if i < store.albums.count - 1 { rowDivider }
                }
            }
            .padding(.top, 6)
        }
        // Only while there is genuinely nothing yet. Both lists are written in one go when the fetch
        // lands, so an empty `pinned` AND `albums` is the loading state — and a library with no
        // albums at all resolves to the same spinner for a beat and then an empty screen, which is
        // the truth about a library with no albums.
        // 2026-09-24 decision D22: with Photos access off there is nothing to load, so the notice
        // replaces the spinner here too.
        .overlay {
            if store.accessDenied { photosAccessOff }
            else if store.pinned.isEmpty && store.albums.isEmpty {
                // Loaded and still nothing (a photos-only door on a library of videos, or limited
                // access with nothing shared): say so instead of spinning for ever.
                if store.albumsLoaded { emptyAlbumNotice } else { ProgressView() }
            }
        }
    }

    /// The row inset, and the hairline's leading edge — one number so the two cannot drift.
    private static let rowInset: CGFloat = 20

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.10))
            .frame(height: 0.5)
            .padding(.leading, Self.rowInset)
    }

    private func albumRow(_ album: AlbumInfo) -> some View {
        Button { openAlbum = album } label: {
            HStack(spacing: 14) {
                Group {
                    if let cover = album.cover {
                        StoryThumb(asset: cover, store: store)
                    } else {
                        // A collection with no cover still gets the same block, so the titles down
                        // the screen stay on one line as the eye travels.
                        Rectangle().fill(Color(.systemGray5))
                    }
                }
                .frame(width: 80, height: 80)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text(album.title)
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(album.count)")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Self.rowInset)
            .padding(.vertical, 10)
            .contentShape(Rectangle())   // the whole row, Spacer included
        }
        .buttonStyle(.plain)
    }

    private func albumGrid(_ album: AlbumInfo) -> some View {
        // ⚠️ THE BAR HAS TO BE ON THIS SCREEN TOO, and that is his 2026-08-08 report: picking from
        // the Photos tab shows Send and Preview, picking from inside an album shows nothing.
        //
        // `selectionBar` sits in the root `VStack` beside the two tabs, which is correct for the
        // tabs because they are that view's own content. An album is not: it is PUSHED by
        // `navigationDestination`, so it covers the root and leaves the bar behind on the parent.
        // The selection was never lost — `picked` is the root's state and the ticks were numbering
        // correctly, which is why it looked like only the buttons were missing. There was simply
        // nothing on this screen to draw them.
        //
        // A `safeAreaInset` rather than another VStack: it lays the bar over the bottom edge and
        // insets the grid's scroll content by exactly its height, so the last row can still be
        // scrolled clear of it instead of hiding underneath.
        // ONE FETCH PER DRAW, held in `items`, so the grid and the empty notice cannot disagree.
        let items = shown(store.assets(in: album.collection))
        return ScrollView {
            VStack(spacing: 0) {
                if store.limited { limitedAccessRow }
                LazyVGrid(columns: cols, spacing: 2) {
                    ForEach(items, id: \.localIdentifier) { asset in tile(asset) }
                }
                .padding(.horizontal, 2)
            }
        }
        // ⛔ NEVER A BLANK PAGE (owner 2026-12-02, the empty "Videos" album): an album with nothing
        // this door can pick says so.
        .overlay { if items.isEmpty { emptyAlbumNotice } }
        .background { gridAnchor }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if allowsMultiple, !picked.isEmpty { selectionBar }
        }
        .navigationTitle(album.title)
        .navigationBarTitleDisplayMode(.inline)
        // The pushed screen gets the same one black as the root, for the reason written at the
        // root's own background: anything left to the navigation stack's default draws a
        // translucent chrome material and reads as a different, lighter colour.
        .background(Color(.systemBackground))
        // Same scroll edge effect as the picker it was pushed from — see the note there.
    }

    private func tile(_ asset: PHAsset) -> some View {
        StoryThumb(asset: asset, store: store)
            .aspectRatio(1, contentMode: .fill)
            .clipped()
            // The tile the photo flies out of and back into (`flyScope`; nothing for the story doors).
            .modifier(PickerFlySource(id: asset.localIdentifier, scope: flyScope))
            // Video tiles get the standard duration badge (bottom-right, like the system Photos app).
            .overlay(alignment: .bottomTrailing) {
                if asset.mediaType == .video {
                    Text(durationLabel(asset.duration))
                        .font(.caption2.weight(.semibold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 5))
                        .padding(4)
                }
            }
            // Dim what is already chosen, so the grid reads at a glance from across the screen.
            //
            // ⚠️ THE PICTURE ONLY, AND THAT IS THE WHOLE OF HIS "SELECTED COLOR LOOKS GREY" REPORT.
            // This sat BELOW the tick overlay, so it faded the tick along with the photograph: a
            // white disc at 55% over a dark grid is grey, and the number on it went with it. The
            // badge is the one thing on a dimmed tile that must stay at full strength, so the dim
            // is applied here — under the tick, over the picture — instead of over everything.
            .opacity(allowsMultiple && picked.contains(where: { $0.localIdentifier == asset.localIdentifier }) ? 0.55 : 1)
            // The pick is handed to the HOST, and the grid stays where it is. In the create flow the
            // host raises an editor over this sheet; in the editors' add-more flow the host appends
            // the item and you can keep tapping. The resolve happens HERE with its spinner, because
            // an iCloud video can take a moment.
            // THE TICK, numbered so the order he taps is visibly the order they will arrive in.
            .overlay(alignment: .topTrailing) {
                if allowsMultiple {
                    let n = picked.firstIndex(where: { $0.localIdentifier == asset.localIdentifier })
                    ZStack {
                        Circle()
                        // Same trap as the Add pill below: `accentColor` is `.primary` in this app,
                        // and `.primary` in this dark sheet is white — so a ticked circle was a
                        // white disc with a white number on it, unreadable exactly when it has
                        // something to say. Filled with the tint, numbered in the background colour.
                            .fill(n == nil ? Color.black.opacity(0.25) : Color.primary)
                            .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1.5))
                        if let n {
                            Text("\(n + 1)").font(.caption2.weight(.bold))
                                .foregroundStyle(Color(.systemBackground))
                        }
                    }
                    .frame(width: 22, height: 22)
                    .padding(5)
                }
            }
            .onTapGesture { pick(asset) }
            // ⚠️ THE SYSTEM'S OWN LIFT, NOT A HAND-BUILT ONE — his 2026-08-18 correction, with the
            // All Media page named as the thing to copy: "use swift longpress for apple native
            // preview, not custom".
            //
            // The first attempt was a long-press gesture raising a full-screen overlay of my own, and
            // he was right about it: whatever it is dressed as, a picture over a hand-made blur is not
            // the iOS lift. `.contextMenu` hands the whole interaction to UIKit — the press timing,
            // the lift, the parallax, the platter, the dismissal, the haptic — which is exactly what
            // the All Media grid he pointed at is already using, one line, in this same app.
            //
            // `preview:` is what makes it worth doing here. Without it the lift shows the TILE, and a
            // tile in a four-column grid is a thumbnail; with it, the same gesture shows the picture
            // at a size worth inspecting, which was the whole point of the request.
            //
            // The one action on the platter is the tap this tile already does, so the menu can never
            // disagree with the grid about what picking means.
            .contextMenu {
                Button { pick(asset) } label: {
                    Label(allowsMultiple ? "Select" : pickLabel, systemImage: "plus.circle")
                }
            } preview: {
                StoryPhotoPreview(asset: asset, store: store)
            }
    }

    /// ONE PICK, TWO DOORS — the tile's tap and the lift's own button. Extracted rather than copied so
    /// the menu cannot drift from the grid: the five-item ceiling, the ten-minute video refusal and
    /// the multi-select tick all live here and are answered the same way whichever door was used.
    private func pick(_ asset: PHAsset) {
        // Where this pick came from, for the next + to reopen — see `reopenLastAlbum`.
        // The files door keeps out of the story's "last folder" memory.
        if !fileMode { lastAlbumID = openAlbum?.id ?? "" }
        // In multi mode a tap only ticks. Nothing is resolved, nothing is handed over and
        // the sheet does not move until Add.
        if allowsMultiple { toggle(asset); return }
        if asset.mediaType == .video {
            if let onVideoAsset { onVideoAsset(asset); return }
            guard !loadingVideo else { return }
            // TEN MINUTES IS THE CEILING (owner's spec). Under it, any length is fine — a
            // long video becomes several 90-second stories on its own. Over it, say so
            // BEFORE the iCloud download rather than after somebody waits for it.
            guard asset.duration <= Double(Limits.storyVideoPickSeconds) + 1 else {
                tooLongVideo = true
                return
            }
            loadingVideo = true
            Task {
                let url = await store.videoURL(asset)
                loadingVideo = false
                if let url { onVideo(url, asset.localIdentifier) }
            }
        } else {
            Task {
                if let ui = await store.fullImage(asset) { onImage(ui, asset.localIdentifier) }
            }
        }
    }

    private func durationLabel(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// The picker tile's place in `MediaOpenRects`, for a door with a `flyScope` (owner 2026-10-18,
/// Create Sticker). The attach grid's own reporter, square corners like the tile, and the same hide
/// while a flight is on it. No scope, no reporter: the story doors are untouched.
private struct PickerFlySource: ViewModifier {
    let id: String
    let scope: MediaOpenRects.Scope?
    @ViewBuilder func body(content: Content) -> some View {
        if let scope {
            content.modifier(MediaRectReporter(id: id, scope: scope, cornerRadius: 0))
        } else {
            content
        }
    }
}

// A grid thumbnail that loads its PHAsset image once (guarded against PhotoKit's double callback).
struct StoryThumb: View {
    let asset: PHAsset
    let store: PhotoGridStore
    @State private var image: UIImage?
    var body: some View {
        GeometryReader { geo in
            // ⛔ CENTRED, LIKE THE ATTACH SHEET'S TILES (owner 2026-10-18): the ZStack took the
            // filled picture's own size and a GeometryReader pins its child top-leading, so every tile
            // showed the photo's TOP-LEFT and the zoom (which flies a centre crop) landed on a
            // different part of it. The cell's own frame, the picture filled from its middle.
            ZStack {
                Color(.systemGray6)
                if let image { Image(uiImage: image).resizable().scaledToFill() }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
            // ⛔ THE TAP STAYS IN THE TILE (owner 2026-10-18: "I tap a picture and another opens").
            // `.clipped()` hides the filled picture's overflow but still lets it take touches, so a tap
            // near a tile's edge landed on the neighbour's hidden overflow and opened that photo.
            .contentShape(Rectangle())
            // Two pictures, not one: PhotoKit's cached thumbnail lands more or less at once and the
            // sharp resize replaces it a moment later. See `PhotoGridStore.thumbnails`.
            .task {
                guard image == nil else { return }
                let side = max(1, geo.size.width) * UIScreen.main.scale
                for await img in store.thumbnails(asset, size: CGSize(width: side, height: side)) {
                    image = img
                }
            }
        }
    }
}

/// THE PICTURE THE SYSTEM LIFT SHOWS — `.contextMenu(preview:)` on every tile in the picker.
///
/// Everything about the interaction belongs to UIKit: the press, the lift, the parallax, the platter
/// and the way it goes away. This is only what is drawn inside it.
///
/// ⚠️ IT SIZES ITSELF FROM THE ASSET, NOT FROM THE IMAGE THAT HAS NOT ARRIVED YET. A context-menu
/// preview is measured ONCE, when the lift begins, so a view that starts empty and grows when its
/// picture lands would be lifted as a small box and then have a photograph drawn into it. `PHAsset`
/// carries `pixelWidth`/`pixelHeight` synchronously, so the box is the right shape from the first
/// frame and only the pixels arrive late.
///
/// ⚠️ THE SAME OPPORTUNISTIC STREAM THE TILES USE, which is what makes it appear at once: PhotoKit
/// answers immediately with whatever it has cached — usually the very tile being held — and again
/// with the sharp one. A `fullImage` request would leave the lift empty until it lands, which on an
/// iCloud original is the whole time the finger is down. A video previews at its poster frame through
/// the same call.
private struct StoryPhotoPreview: View {
    let asset: PHAsset
    let store: PhotoGridStore
    @State private var image: UIImage?

    /// Big enough to be worth looking at, and inside the screen on both axes so iOS never has to
    /// shrink the platter to fit it.
    private var box: CGSize {
        let screen = AppWindow.bounds
        let wide = min(screen.width - 40, 360)
        let tall = min(screen.height * 0.62, 560)
        let pw = max(1, CGFloat(asset.pixelWidth)), ph = max(1, CGFloat(asset.pixelHeight))
        let ratio = pw / ph
        // Fit the asset's own shape into that box, whichever edge binds first.
        return wide / tall > ratio
            ? CGSize(width: max(80, tall * ratio), height: tall)
            : CGSize(width: wide, height: max(80, wide / ratio))
    }

    var body: some View {
        ZStack {
            Color.black
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .frame(width: box.width, height: box.height)
        .clipped()
        // ⚠️ THE TAP THE LIFT WAS MISSING, AND IT HAS TO BE OURS. His ask, after the preview itself
        // started working: the hold gives no vibration.
        //
        // `d5833ba0` had one, on the hand-built press. `e2b4ee88` replaced that press with the
        // system lift and deleted the line without replacing it, on the assumption written into the
        // note at the call site — that UIKit's own interaction brings a haptic with it. It does for a
        // UIKit `UIContextMenuInteraction`; SwiftUI's `.contextMenu` does not deliver one here.
        //
        // ⚠️ FIRED FROM THE PREVIEW'S OWN `onAppear`, WHICH IS THE LIFT ITSELF. SwiftUI gives no
        // will-present callback for `.contextMenu`, and adding a competing `LongPressGesture` to the
        // tile to get one would fight both the system press and the grid's scroll — see the scroll
        // and gesture rules. This view is built ONLY when the menu is actually being presented, so
        // its appearance is exactly the moment the picture lifts and there is nothing to keep in step.
        //
        // `.medium`, the same weight the deleted line used, so the feel does not change from what he
        // already approved.
        .onAppear { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
        .task(id: asset.localIdentifier) {
            image = nil
            let side = max(AppWindow.bounds.width, AppWindow.bounds.height) * UIScreen.main.scale
            for await img in store.thumbnails(asset, size: CGSize(width: side, height: side)) {
                image = img
            }
        }
    }
}

/// THE SYSTEM'S SEGMENTED CONTROL, WITH NOTHING DONE TO IT.
///
/// ⚠️ **ANYTHING PAINTED ON THE TRACK TURNS IT INTO FLAT GREY PLASTIC**, and that single fact is the
/// whole of this file's worth of history: no `backgroundColor`, no background image, no divider
/// image, no tint. On a dark sheet a material has nothing to refract, so every wash or tint resolves
/// to grey — which is what SwiftUI's `Picker(.segmented)` was giving us here, and what he
/// photographed. Only the font and the two title colours are set, and the dark trait is PINNED
/// rather than hardcoding white, because a hardcoded white is a restyle and a restyled system
/// control is a custom one again.
///
/// Full width by design (no `.fixedSize()`): the segments split the bar evenly the way the Photos
/// picker's does, rather than shrinking to their words.
/// ⚠️ NO LONGER USED BY THIS SCREEN. The picker's bar is Apple's own segmented control now, on the
/// owner's word (2026-08-20) — the calls page's All/Missed bar, exactly. Kept because it is a real
/// control other screens may still want and deleting it is not part of that instruction.
struct GlassSegmentedSwitch: UIViewRepresentable {
    let titles: [String]
    @Binding var selection: Int

    /// 40pt tall, the height he asked for on the camera's bar (2026-08-09, "make it 40px") and the
    /// same one the Photos album bar uses. The default track is ~32.
    private final class TallSegmentedControl: UISegmentedControl {
        override var intrinsicContentSize: CGSize {
            var s = super.intrinsicContentSize
            s.height = 40
            return s
        }
    }

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = TallSegmentedControl(items: titles)
        control.selectedSegmentIndex = selection
        control.overrideUserInterfaceStyle = .dark   // this sheet is always dark; see storyAlwaysDark
        let normal = UIFont.preferredFont(forTextStyle: .body)
        let selected = UIFontDescriptor.preferredFontDescriptor(withTextStyle: .body)
            .withSymbolicTraits(.traitBold).map { UIFont(descriptor: $0, size: normal.pointSize) } ?? normal
        control.setTitleTextAttributes([.font: normal, .foregroundColor: UIColor.secondaryLabel], for: .normal)
        control.setTitleTextAttributes([.font: selected, .foregroundColor: UIColor.label], for: .selected)
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.onChange = { selection = $0 }
        // Only when it actually differs: writing the same index back mid-update restarts the
        // selection animation.
        if control.selectedSegmentIndex != selection { control.selectedSegmentIndex = selection }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var onChange: (Int) -> Void = { _ in }
        @objc func changed(_ sender: UISegmentedControl) { onChange(sender.selectedSegmentIndex) }
    }
}

struct AlbumInfo: Identifiable, Hashable {
    let id: String
    let collection: PHAssetCollection
    let title: String
    let count: Int
    let cover: PHAsset?
    static func == (l: AlbumInfo, r: AlbumInfo) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

@MainActor
final class PhotoGridStore: ObservableObject {
    @Published var assets: [PHAsset] = []
    /// Recents and Favourites, in that order — the two that sit above the `Albums` heading.
    @Published var pinned: [AlbumInfo] = []
    /// Everything else: the remaining smart albums (Videos, Selfies, Screenshots…) and the ones the
    /// person made themselves.
    @Published var albums: [AlbumInfo] = []
    /// 2026-09-24 decision D22: Photos access was refused (denied or restricted).
    @Published var accessDenied = false
    /// Photos access is "selected photos only": the picker offers the system's Select More Photos.
    @Published var limited = false
    /// The album list has been fetched at least once (so an empty list is the truth, not loading).
    @Published var albumsLoaded = false
    /// ⛔ SET BY THE PICKER BEFORE `load()` (owner 2026-12-02: "Videos album is showing empty" in
    /// Create Sticker). A photos-only door used to fetch photos AND videos here and filter the videos
    /// out only when drawing a grid, so the album list still offered Videos (counted with its videos)
    /// and its page drew nothing at all. Now every fetch here, the album counts included, asks for
    /// photos only, so an album with no photos is simply not listed.
    var photosOnly = false
    private let manager = PHCachingImageManager()

    /// Photos AND videos (stories take both, like every big app), or photos only for a door that
    /// takes no video (`photosOnly`). Nonisolated: the fetches below run off the main thread.
    nonisolated private static func predicate(photosOnly: Bool) -> NSPredicate {
        photosOnly
            ? NSPredicate(format: "mediaType == %d", PHAssetMediaType.image.rawValue)
            : NSPredicate(format: "mediaType == %d OR mediaType == %d",
                          PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
    }

    /// After the system's Select More Photos sheet: everything again, so new picks show at once.
    func reload() {
        assets = []
        pinned = []
        albums = []
        albumsLoaded = false
        load()
    }

    /// ⚠️ THE GRID IS EMPTY UNTIL THIS PUBLISHES, AND IT USED TO PUBLISH ONCE, AT THE END — his
    /// 2026-08-16 report, with a photograph of the picker showing nothing but its two tabs.
    ///
    /// Three things were between the sheet opening and the first tile, and the first two of them are
    /// pure waiting:
    ///
    /// 1. **Permission was asked for again every single time.** `requestAuthorization` is a round
    ///    trip to another process even when the answer has been yes since the day the app was
    ///    installed, and nothing could start until it came back. It is only asked now when the
    ///    answer is not already on hand.
    /// 2. **The albums fetch ran at the same moment.** `loadAlbums` runs a separate `fetchAssets`
    ///    for EVERY album on the phone to get its count and its cover, and those queue up against
    ///    this one inside PhotoKit — so the screen you are looking at waited behind the counting of
    ///    a screen you are not. It is chained behind the first page now (see `loadAlbums`).
    /// 3. **Nothing was shown until everything was counted.** `enumerateObjects` faults in every
    ///    asset in the library, and then the whole array arrives at SwiftUI in one write — on a
    ///    library of tens of thousands, `ForEach` builds that many identities before it can lay out
    ///    the first row. The first screenful is published on its own now and the rest follows a beat
    ///    later, which is the whole difference between "instant" and "broken".
    ///
    /// ⚠️ STILL THE WHOLE LIBRARY (owner 2026-08-04: "mediapicker is showing small media only, it's
    /// not showing all media in my phone"). The cap is not back; the list is delivered in two pieces
    /// rather than one, and both pieces are in the same order they always were.
    func load() {
        guard assets.isEmpty else { return }   // a re-opened sheet already has its list
        let only = photosOnly
        Self.authorized { ok in
            // 2026-09-24 decision D22: a refusal is published, so the sheet can say so and offer
            // Settings instead of showing an empty grid (and an albums spinner that never ends).
            let isLimited = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .limited
            Task { @MainActor in self.accessDenied = !ok; self.limited = ok && isLimited }
            guard ok else { return }
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.predicate = Self.predicate(photosOnly: only)
            let result = PHAsset.fetchAssets(with: opts)
            // ENOUGH TO FILL THE SCREEN, AND NOT ONE MORE. Three columns of square tiles is about
            // eighteen rows on the tallest phone; sixty is comfortably past the fold with room for
            // a flick before the rest lands.
            let head = min(60, result.count)
            var first: [PHAsset] = []
            first.reserveCapacity(head)
            for i in 0..<head { first.append(result.object(at: i)) }
            Task { @MainActor in self.assets = first }

            // The rest on this same background queue — a `PHAsset` is a lightweight reference and
            // the grid is lazy, so holding them all costs nothing to DRAW. It was only ever the
            // faulting and SwiftUI's identity pass that had to get out of the first frame's way.
            var all: [PHAsset] = []
            all.reserveCapacity(result.count)
            result.enumerateObjects { a, _, _ in all.append(a) }
            Task { @MainActor in
                if all.count > first.count { self.assets = all }
                self.loadAlbums()   // …and only now, with the grid already on screen
            }
        }
    }

    /// Permission, without paying for it twice. `authorizationStatus` is a local read; the REQUEST is
    /// the round trip to another process, and it is only worth making when nobody has answered yet.
    ///
    /// ⚠️ THE ANSWER NEVER COMES BACK ON THE CALLER'S THREAD. Both callers do PhotoKit fetches
    /// inside it and both are called from the main actor, so answering inline would put the whole
    /// library scan on the thread that has to draw the sheet — which is the opposite of the bug this
    /// is here to fix.
    private static func authorized(_ done: @escaping @Sendable (Bool) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status != .notDetermined else {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { s in   // already off-main
                done(s == .authorized || s == .limited)
            }
            return
        }
        let ok = status == .authorized || status == .limited
        DispatchQueue.global(qos: .userInitiated).async { done(ok) }
    }

    /// RECENTS AND FAVOURITES COME OUT SEPARATELY, because the Collections screen pins them above
    /// everything else the way Apple's Photos does — see `collectionsTab`. They used to arrive in
    /// the same flat list as every other album, which is why the screen could only ever be one long
    /// undifferentiated list.
    ///
    /// ⚠️ CALLED BY `load()` ONCE THE PHOTOS GRID HAS ITS LIST, NOT BESIDE IT. `info(_:)` runs a
    /// fetch per album — every smart album and every one the person made — and those go through the
    /// same PhotoKit machinery the grid is waiting on. Started together, the tab nobody is looking
    /// at delays the tab they are. Collections is one tap away and this is finished long before that
    /// tap; the Photos grid is on screen the instant the sheet opens.
    /// One album by its id, straight from PhotoKit, for the + reopening the last folder without
    /// waiting for `loadAlbums`. Nil when access has not been granted yet, the album is gone, or
    /// it holds nothing this picker can post (the same rule `loadAlbums` applies).
    func album(id: String) -> AlbumInfo? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited,
              let coll = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [id], options: nil).firstObject
        else { return nil }
        let opts = PHFetchOptions()
        opts.predicate = Self.predicate(photosOnly: photosOnly)
        let assets = PHAsset.fetchAssets(in: coll, options: opts)
        guard assets.count > 0 else { return nil }
        return AlbumInfo(id: coll.localIdentifier, collection: coll,
                         title: coll.localizedTitle ?? "Album",
                         count: assets.count, cover: assets.firstObject)
    }

    func loadAlbums() {
        guard pinned.isEmpty, albums.isEmpty else { return }
        let only = photosOnly
        Self.authorized { ok in
            guard ok else { return }
            let imgOpts = PHFetchOptions()
            imgOpts.predicate = Self.predicate(photosOnly: only)
            // An album with nothing this picker can post is not shown at all — the count and the
            // cover both come from the SAME filtered fetch, so neither can promise something the
            // grid behind it would not have.
            func info(_ coll: PHAssetCollection) -> AlbumInfo? {
                let assets = PHAsset.fetchAssets(in: coll, options: imgOpts)
                guard assets.count > 0 else { return nil }
                return AlbumInfo(id: coll.localIdentifier, collection: coll,
                                 title: coll.localizedTitle ?? "Album",
                                 count: assets.count, cover: assets.firstObject)
            }
            // `.smartAlbumUserLibrary` IS "Recents" — the name is the only surprising thing about it.
            var pinnedOut: [AlbumInfo] = []
            for subtype in [PHAssetCollectionSubtype.smartAlbumUserLibrary, .smartAlbumFavorites] {
                PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: subtype, options: nil)
                    .enumerateObjects { coll, _, _ in if let i = info(coll) { pinnedOut.append(i) } }
            }
            let pinnedIDs = Set(pinnedOut.map(\.id))
            var out: [AlbumInfo] = []
            func collect(_ collections: PHFetchResult<PHAssetCollection>) {
                collections.enumerateObjects { coll, _, _ in
                    // Skipped rather than deduplicated afterwards: the two pinned ones are fetched
                    // by subtype above and would otherwise appear twice, once in each place.
                    guard !pinnedIDs.contains(coll.localIdentifier), let i = info(coll) else { return }
                    out.append(i)
                }
            }
            collect(PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: .any, options: nil))
            collect(PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil))
            Task { @MainActor in self.pinned = pinnedOut; self.albums = out; self.albumsLoaded = true }
        }
    }

    func assets(in collection: PHAssetCollection) -> [PHAsset] {
        let opts = PHFetchOptions()
        opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        opts.predicate = Self.predicate(photosOnly: photosOnly)
        let result = PHAsset.fetchAssets(in: collection, options: opts)
        var arr: [PHAsset] = []
        result.enumerateObjects { a, _, _ in arr.append(a) }
        return arr
    }

    /// A TILE'S PICTURE, AS SOON AS THERE IS ONE AND THEN AGAIN WHEN IT IS SHARP.
    ///
    /// ⚠️ IT USED TO ASK FOR `.highQualityFormat`, WHICH MEANS "DO NOT SHOW ME ANYTHING UNTIL IT IS
    /// PERFECT" — and that is the second half of his 2026-08-16 "the images take too long to
    /// appear". PhotoKit keeps a small thumbnail for every asset and can hand it back more or less
    /// instantly; high quality declines it and waits for a fresh resize instead, per tile, dozens at
    /// a time. On anything living in iCloud it is worse than a wait, it is a DOWNLOAD before the
    /// tile draws anything at all.
    ///
    /// `.opportunistic` is the mode that fits a grid: the cached one first, the sharp one after. It
    /// calls back more than once, which is why this is a stream and not one `await` — resuming a
    /// checked continuation twice is a crash, and taking only the first would leave every tile
    /// blurry for good.
    ///
    /// Cancelling the stream cancels the request, so tiles flicked past stop competing with the ones
    /// that are actually on screen.
    func thumbnails(_ asset: PHAsset, size: CGSize) -> AsyncStream<UIImage> {
        let manager = self.manager   // captured once, so neither closure below reaches back for self
        return AsyncStream { cont in
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .opportunistic
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = true
            let id = manager.requestImage(for: asset, targetSize: size,
                                          contentMode: .aspectFill, options: opts) { img, info in
                if let img { cont.yield(img) }
                // Degraded means "a better one is still coming". Anything else — the sharp image, a
                // cancellation, an error — is the end of it, and finishing on an error matters:
                // without it a tile that cannot load would hold its task open forever.
                let more = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                if !more { cont.finish() }
            }
            cont.onTermination = { _ in manager.cancelImageRequest(id) }
        }
    }

    func fullImage(_ asset: PHAsset) async -> UIImage? {
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        return await withCheckedContinuation { cont in
            manager.requestImage(for: asset, targetSize: PHImageManagerMaximumSize, contentMode: .aspectFit, options: opts) { img, _ in
                cont.resume(returning: img)
            }
        }
    }

    // Resolve a picked video asset to a playable file URL. Plain assets hand back their file
    // directly (AVURLAsset); edited/slow-mo ones come back as an AVComposition, so fall back to a
    // passthrough export into a temp file. iCloud-offloaded videos download first (network allowed).
    func videoURL(_ asset: PHAsset) async -> URL? {
        let opts = PHVideoRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        let av: AVAsset? = await withCheckedContinuation { cont in
            var resumed = false   // PhotoKit can call back more than once (degraded → final)
            manager.requestAVAsset(forVideo: asset, options: opts) { av, _, _ in
                guard !resumed else { return }
                resumed = true
                cont.resume(returning: av)
            }
        }
        guard let av else { return nil }
        if let urlAsset = av as? AVURLAsset { return urlAsset.url }
        // AVComposition (slow-mo / edited): export as-is to a temp mp4.
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("story-pick-\(UUID().uuidString).mp4")
        guard let session = AVAssetExportSession(asset: av, presetName: AVAssetExportPresetPassthrough) else { return nil }
        do { try await session.export(to: out, as: .mp4) } catch { return nil }
        return out
    }
}
