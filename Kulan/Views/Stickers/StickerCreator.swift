import UIKit
import SwiftUI
import ImageIO
import AVFoundation
import Photos
import Vision
import VisionKit
import CoreImage

// ⛔ MAKE A STICKER FROM A PHOTO — owner 2026-10-17. Pick one photo, lift the subject out of it
// on this phone (Vision's foreground mask, the same on-device model the system Photos lift uses),
// show it, save it to Favorites. NOTHING LEAVES THE PHONE: no upload, no service, no network. When
// the model finds no subject, the photo itself can be kept as a rounded-square sticker instead.
//
// Every step can fail (a broken file, an iCloud photo that will not download, no subject) and each
// failure says so in an alert rather than closing silently.
//
// ⛔ OUR PICKER, NOT APPLE'S, AND THE PHOTO FLIES — owner 2026-10-18: "do not open Apple's default
// Photo Library. Use our existing custom photo library sheet, the one I am using in story." The
// sheet is `StoryLibraryPicker` (photos AND videos, the Videos album included, when the sticker
// panel's `createVideo` is on for everyone or for this account; owner 2026-12-03). The picked photo zooms out of its tile onto the
// Save page through `MediaOpen.fly` with the attach editor's own numbers, and the X or a drag down
// flies it back into the same tile through `MediaDismissHost`, as the attach editor closes. The
// picker stays under the Save page the whole time, so X still lands back on the library.
enum StickerCreatorDoor {
    /// Weak: once the sheet is gone (X, swipe down, Save) nothing holds it, and the next tap opens
    /// a fresh one.
    @MainActor private static weak var presented: UIViewController?

    /// Posted after a sticker was saved and the creator has closed; the chat's composer opens the panel.
    static let created = Notification.Name("StickerCreatorDoor.created")
    /// Posted just BEFORE the creator closes after a save (owner 2026-10-18, build 973: "first the
    /// keyboard, a second later the stickers"). iOS hands the field its focus back during the close,
    /// with whatever keys it has then; the composer puts the sticker panel on it first.
    static let willReturn = Notification.Name("StickerCreatorDoor.willReturn")
    /// Posted when the creator went away WITHOUT a send (X, swipe down): the chat puts the sticker
    /// panel back, so leaving reads as never having left it (owner 2026-10-19).
    static let closedWithoutSending = Notification.Name("StickerCreatorDoor.closedWithoutSending")
    /// Set by Send just before the close, read once when the host goes.
    @MainActor static var sent = false
    /// Opened from a chat: the video maker's finish sheet also offers "Create and send".
    @MainActor static var fromChat = true
    /// Opened from the full-screen photo / video viewer's "..." menu (SPEC 17.7): nothing is sent
    /// and the chat's sticker panel is not brought back when it closes.
    @MainActor static var fromViewer = false
    @MainActor private static var prewarmed = false

    /// Said when the panel has the maker off for this account (owner 2026-12-04).
    static let offWords = "Making stickers isn't available right now."

    @MainActor static func present(fromChat: Bool = true) {
        guard StickerFeatures.createAny else { ToastNotice.show(offWords); return }
        guard presented == nil, let top = WebLink.topViewController() else { return }
        sent = false
        Self.fromChat = fromChat
        fromViewer = false
        // The cutout model loads while he picks a photo, not after (once per launch).
        warmUp()
        let host = DoorHost(rootView: StickerCreatorSheet())
        // The picker is a story surface: always dark, black behind its rounded corners.
        host.view.backgroundColor = .black
        host.overrideUserInterfaceStyle = .dark
        presented = host
        top.present(host, animated: true)
    }

    /// Loads the cutout model once per launch, off the main thread. The photo viewer calls it as it
    /// opens (owner 2026-12-04: "Create Sticker from an opened photo takes long"): the model's first
    /// load was most of that wait, and only the picker path warmed it.
    @MainActor static func warmUp() {
        guard !prewarmed, StickerFeatures.createPhoto else { return }
        prewarmed = true
        Task.detached(priority: .utility) { StickerArtMaker.prewarm() }
    }

    /// EDIT STICKER (owner 2026-10-19, from a custom sticker's sheet in a chat): the Save page
    /// straight away with this picture as its photo, no picker under it and no tile to fly from,
    /// so it opens and closes the plain way. Send and X behave as they do from the picker.
    @MainActor static func edit(image: UIImage) {
        guard StickerFeatures.createPhoto else { ToastNotice.show(offWords); return }
        openSavePage(image, origin: nil, viewer: false)
    }

    /// CREATE STICKER FROM THE PHOTO VIEWER (owner 2026-12-01, SPEC 17.7): the "..." menu under Save
    /// Image. The Save page with the photo already decrypted on this phone, origin "chat" (someone's
    /// photo can never reach Popular). It saves the sticker to my stickers and sends nothing.
    @MainActor static func makeFromPhoto(_ image: UIImage) {
        guard StickerFeatures.createPhoto else { ToastNotice.show(offWords); return }
        openSavePage(image, origin: .chat, viewer: true)
    }

    @MainActor private static func openSavePage(_ image: UIImage, origin: StickerOrigin?, viewer: Bool) {
        guard presented == nil, let top = WebLink.topViewController(),
              let cg = StickerArtMaker.normalized(image) else { return }
        sent = false
        fromViewer = viewer
        let item = StickerEditItem(photo: UIImage(cgImage: cg), cg: cg, sourceKey: nil,
                                   arrival: EditorArrival(landed: true))
        // X has no picker to go back to here: it takes the whole door down.
        let host = DoorHost(rootView: StickerSaveView(item: item, arrival: item.arrival,
                                                      onClose: { StickerCreatorDoor.close() },
                                                      origin: origin, sends: !viewer))
        host.view.backgroundColor = .black
        host.overrideUserInterfaceStyle = .dark
        host.modalPresentationStyle = .fullScreen
        presented = host
        top.present(host, animated: true)
    }

    /// A video sticker whose Create failed (the toast's tap, SPEC 7.2): the editor again, where it
    /// was, for 2 minutes after the failure.
    @MainActor static func reopen() {
        guard presented == nil, let top = WebLink.topViewController(),
              let model = StickerMakerRecovery.take() else { return }
        sent = false
        model.resumeAfterReopen()
        let host = DoorHost(rootView: StickerVideoMakerView(model: model, onClose: { StickerCreatorDoor.close() }))
        host.view.backgroundColor = .black
        host.overrideUserInterfaceStyle = .dark
        host.modalPresentationStyle = .fullScreen
        presented = host
        top.present(host, animated: true)
    }

    /// EDIT A VIDEO STICKER I MADE (long-press Edit in the keyboard): the editor with the saved
    /// recipe, when its source video is still in the photo library. Create then makes a NEW sticker
    /// that replaces this one (`sourceSid`, R6). False when it cannot (no recipe, the video is gone):
    /// the caller says the video is gone.
    @MainActor @discardableResult
    static func editVideo(_ sticker: Sticker, fromChat: Bool = true) -> Bool {
        guard presented == nil, sticker.isVideo, sticker.isMine,
              let recipe = StickerVideoRecipe.load(stickerId: sticker.stickerId),
              let assetId = recipe.assetId,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetId], options: nil).firstObject,
              let top = WebLink.topViewController() else { return false }
        sent = false
        Self.fromChat = fromChat
        fromViewer = false
        let host = DoorHost(rootView: StickerVideoEditOpener(asset: asset, recipe: recipe,
                                                             stickerId: sticker.stickerId))
        host.view.backgroundColor = .black
        host.overrideUserInterfaceStyle = .dark
        host.modalPresentationStyle = .fullScreen
        presented = host
        top.present(host, animated: true)
        return true
    }

    /// MAKE STICKER FROM A CHAT VIDEO (long-press a video bubble, or the media viewer's menu, SPEC
    /// 7.2 entry points 2 and 3): the maker straight on Screen A with the already-decrypted local
    /// file. `origin` is `.chat` for someone else's video (it can never reach Popular). `viewer`:
    /// opened from the full-screen video viewer's "..." menu (SPEC 17.7): Create only, nothing sent.
    @MainActor static func makeFromVideo(_ url: URL, origin: StickerOrigin = .chat, fromChat: Bool = true,
                                         viewer: Bool = false) {
        guard presented == nil, StickerFeatures.createVideo, let top = WebLink.topViewController() else { return }
        sent = false
        Self.fromChat = fromChat && !viewer
        fromViewer = viewer
        let host = DoorHost(rootView: StickerVideoURLOpener(url: url, origin: origin))
        host.view.backgroundColor = .black
        host.overrideUserInterfaceStyle = .dark
        host.modalPresentationStyle = .fullScreen
        presented = host
        top.present(host, animated: true)
    }

    /// The sheet and everything it raised, in one motion; `done` once they are gone.
    @MainActor static func close(then done: (() -> Void)? = nil) {
        guard let host = presented else { done?(); return }
        presented = nil
        // The presenter, not the host: the host has the Save page up, and dismissing the host
        // itself would only take that down (see `StoryCameraDoor.close`).
        (host.presentingViewController ?? host).dismiss(animated: true, completion: done)
    }

    /// Tells the chat when the creator has really gone (not when the Save page covers it).
    /// Generic so the picker and the Edit Sticker page (`edit`) share it.
    private final class DoorHost<Content: View>: UIHostingController<Content> {
        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            guard isBeingDismissed || presentingViewController == nil else { return }
            if !StickerCreatorDoor.sent, !StickerCreatorDoor.fromViewer {
                NotificationCenter.default.post(name: StickerCreatorDoor.closedWithoutSending, object: nil)
            }
            StickerCreatorDoor.sent = false
            StickerCreatorDoor.fromViewer = false
        }
    }
}

/// The finished art, at most 512 × 512, transparent where there is no subject.
private struct StickerArt {
    let cutout: UIImage?        // the lifted subject with its white outline, nil when none was found
    let rounded: UIImage        // the whole photo as a rounded square
}

/// One photo on its way to the Save page.
private struct StickerEditItem: Identifiable {
    let id = UUID()
    let photo: UIImage          // the picked photo, upright, at most 2048 px
    let cg: CGImage             // the same pixels, for Vision
    let sourceKey: String?      // its tile in `MediaOpenRects` (.sticker); nil = no tile to fly from
    let arrival: EditorArrival
    /// The cutout, started the moment the photo is picked (owner 2026-12-03: "Finding the subject"
    /// took too long). It used to start only once the Save page was up, after the flight.
    let art: Task<StickerArt?, Never>

    init(photo: UIImage, cg: CGImage, sourceKey: String?, arrival: EditorArrival) {
        self.photo = photo
        self.cg = cg
        self.sourceKey = sourceKey
        self.arrival = arrival
        art = Task.detached(priority: .userInitiated) { StickerArtMaker.makeArt(cg) }
    }
}

// MARK: - The picker

private struct StickerCreatorSheet: View {
    @State private var editing: StickerEditItem?
    @State private var opening = false
    @State private var unreadable = false
    // ⛔ VIDEO STICKERS — owner 2026-12-01. With `config/stickers` createVideo on, the picker shows
    // videos too; a picked video (or a Live Photo's moving part) opens the video maker.
    @State private var videoMaker: StickerVideoMakerModel?
    @State private var fetchingVideo = false
    @State private var makerError: String?
    @State private var closeAfterError = false
    @State private var livePick: LivePick?
    @StateObject private var fetch = StickerVideoFetch()
    private var videoOn: Bool { StickerFeatures.createVideo }

    /// A Live Photo was picked: still picture or its moving part.
    private struct LivePick {
        let image: UIImage
        let asset: PHAsset
    }

    var body: some View {
        StoryLibraryPicker(
            onImage: { ui, id in picked(ui, assetID: id) },
            onVideo: { _, _ in },   // videos come back raw through `onVideoAsset`, or not at all
            photosOnly: !videoOn,
            flyScope: .sticker,
            pickLabel: "Make Sticker",
            onVideoAsset: videoOn ? { asset in openVideo(asset) } : nil)
        // Raised from INSIDE the sheet, as the story library raises its editor: the picker stays
        // where it is under it, scroll position and all, and the X lands back on it.
        .fullScreenCover(item: $editing) { item in
            StickerSaveView(item: item, arrival: item.arrival)
                // Clear, so a drag-close fades the page down to the picker, not to black. The page
                // paints its own black once the photo has landed.
                .presentationBackground(.clear)
        }
        .alert("Couldn't Make a Sticker", isPresented: $unreadable) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This photo couldn't be opened. Try another one.")
        }
        .background {
            // The video maker, its own cover (a second cover modifier on the picker itself would
            // fight the photo one).
            Color.clear
                .fullScreenCover(item: $videoMaker) { model in
                    StickerVideoMakerView(model: model)
                }
                .alert("Couldn't Make a Sticker", isPresented: Binding(get: { makerError != nil },
                                                                     set: { if !$0 { makerError = nil } })) {
                    Button("OK", role: .cancel) {
                        if closeAfterError { StickerCreatorDoor.close() }
                    }
                } message: {
                    Text(makerError ?? "")
                }
                .confirmationDialog("Make a sticker from this Live Photo",
                                    isPresented: Binding(get: { livePick != nil },
                                                         set: { if !$0 { livePick = nil } }),
                                    titleVisibility: .visible) {
                    Button("Still") {
                        if let p = livePick { open(p.image, assetID: p.asset.localIdentifier) }
                        livePick = nil
                    }
                    Button("Moving") {
                        if let p = livePick { openLive(p.asset) }
                        livePick = nil
                    }
                    Button("Cancel", role: .cancel) { livePick = nil }
                }
        }
        .overlay { downloadOverlay }
        .onAppear { checkQuota() }
    }

    // MARK: Video

    /// Told when the maker opens, not after the work (SPEC 10 #9).
    private func checkQuota() {
        guard StickerFeatures.library, let q = StickerLibrary.shared.quota else { return }
        let reason: String?
        if q.count >= StickerLimits.library {
            reason = "quota-count"
        } else if q.bytes >= StickerLimits.libraryBytes {
            reason = "quota-bytes"
        } else {
            reason = nil
        }
        guard let reason else { return }
        closeAfterError = true
        makerError = StickerService.words(for: reason)
    }

    private func picked(_ ui: UIImage, assetID: String?) {
        let photoOn = StickerFeatures.createPhoto
        if videoOn, let assetID,
           let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject,
           asset.mediaSubtypes.contains(.photoLive) {
            // Photo stickers off (panel, owner 2026-12-04): a Live Photo goes straight to its video.
            if photoOn { livePick = LivePick(image: ui, asset: asset) } else { openVideo(asset) }
            return
        }
        guard photoOn else { ToastNotice.show("Photo stickers aren't available right now. Pick a video."); return }
        open(ui, assetID: assetID)
    }

    private func openVideo(_ asset: PHAsset) {
        guard videoMaker == nil, editing == nil, !fetchingVideo else { return }
        fetchingVideo = true
        Task {
            defer { fetchingVideo = false }
            do {
                let av = try await fetch.fetch(asset)
                let source = try await StickerVideoSource.open(av, assetId: asset.localIdentifier, origin: .made)
                videoMaker = StickerVideoMakerModel(source: source, fromChat: StickerCreatorDoor.fromChat)
            } catch let e as StickerMakerError {
                if !e.message.isEmpty { makerError = e.message }
            } catch {
                makerError = StickerMakerError.unreadable.message
            }
        }
    }

    private func openLive(_ asset: PHAsset) {
        guard videoMaker == nil, editing == nil, !fetchingVideo else { return }
        fetchingVideo = true
        Task {
            defer { fetchingVideo = false }
            do {
                let url = try await fetch.fetchLiveVideo(asset)
                let source = try await StickerVideoSource.open(AVURLAsset(url: url), assetId: asset.localIdentifier,
                                                               origin: .made, ownedFile: url)
                videoMaker = StickerVideoMakerModel(source: source, fromChat: StickerCreatorDoor.fromChat)
            } catch let e as StickerMakerError {
                if !e.message.isEmpty { makerError = e.message }
            } catch {
                makerError = StickerMakerError.unreadable.message
            }
        }
    }

    /// iCloud: a ring with the progress and Cancel. A plain spinner while a local clip is read.
    @ViewBuilder private var downloadOverlay: some View {
        if fetchingVideo {
            ZStack {
                Color.black.opacity(0.55).ignoresSafeArea()
                VStack(spacing: 14) {
                    if let p = fetch.progress {
                        ZStack {
                            Circle().stroke(Color.white.opacity(0.2), lineWidth: 4)
                            Circle().trim(from: 0, to: max(0.02, p))
                                .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .animation(.linear(duration: 0.2), value: p)
                        }
                        .frame(width: 44, height: 44)
                        Text("Downloading...")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                        Button {
                            fetch.cancel()
                        } label: {
                            Text("Cancel")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: 36)
                                .liquidGlass(Capsule(), interactive: true)
                        }
                        .buttonStyle(.plain)
                    } else {
                        ProgressView().tint(.white)
                    }
                }
            }
        }
    }

    private func open(_ ui: UIImage, assetID: String?) {
        guard editing == nil, !opening else { return }
        opening = true
        Task {
            // Upright and at most 2048 px before anything else: a 48 MP original is ~190 MB, and
            // both the flight and Vision only need this much.
            let cg = await Task.detached(priority: .userInitiated) { StickerArtMaker.normalized(ui) }.value
            guard let cg else { opening = false; unreadable = true; return }
            let photo = UIImage(cgImage: cg)
            let key = assetID.map { MediaOpenRects.key(.sticker, $0) }
            // The rect is read after the hop above, never before it: the grid may have moved.
            guard let key, let from = MediaOpenRects.liveRect(key), let to = StickerSaveView.stageRect() else {
                // No tile to fly from: the plain cover, closed the plain way.
                opening = false
                editing = StickerEditItem(photo: photo, cg: cg, sourceKey: nil, arrival: EditorArrival(landed: true))
                return
            }
            let item = StickerEditItem(photo: photo, cg: cg, sourceKey: key, arrival: EditorArrival(landed: false))
            // The tile is hidden for the flight so the photo is never on screen twice.
            MediaSourceVisibility.shared.hide(key)
            // ⛔ THE ATTACH EDITOR'S OPEN, NUMBER FOR NUMBER (see `ThreadView.openAttachPhoto`): the
            // chat viewer's spring and duration, the 0.15s black, clipped to the grid at the start.
            // Square tile onto the square stage, the corners rounding to the stage's on the way.
            MediaOpen.fly(image: photo, from: from, sourceCornerRadius: 0,
                          clip: MediaOpenRects.liveViewRect(MediaOpenRects.key(.sticker, "grid")),
                          to: to, destinationCornerRadius: StickerSaveView.cornerRadius(to.width),
                          timing: MediaOpen.spring,
                          timingDuration: MediaOpen.duration,
                          backdropFade: MediaOpen.attachBackdropFade,
                          // The page comes up at the start, under the flying copy, its controls
                          // fading in with the black; its photo shows once the copy has landed.
                          onStart: {
                              MediaPresentGate.present {
                                  InstantCover.run { editing = item }   // no system slide
                              }
                          }) {
                item.arrival.landed = true
                opening = false
                // The page is opaque over the tile by now; give it back for the close to find.
                DispatchQueue.main.async { MediaSourceVisibility.shared.reveal() }
            }
        }
    }
}

// MARK: - The Save page

/// ⛔ REDESIGNED — owner 2026-10-18: the old page "looks too basic". Dark like the story editor: a
/// glass X and a title on top, the sticker on a soft checkerboard (so the transparent cutout reads
/// as transparent), a Cutout / Original switch and one white Save capsule at the bottom. The stage
/// sits at a fixed, computable rect (`stageRect`) because the open lands on it and the close lifts
/// off it.
private struct StickerSaveView: View {
    let item: StickerEditItem
    @ObservedObject var arrival: EditorArrival
    /// Set when the page is the door's root (`StickerCreatorDoor.edit`): X runs this instead of
    /// going back to a picker that is not there.
    var onClose: (() -> Void)? = nil
    /// Where the photo came from (nil = made here). From the viewer it is `.chat`.
    var origin: StickerOrigin? = nil
    /// The button sends the new sticker into the chat (the panel's way). False from the photo
    /// viewer: "Create Sticker" only keeps it in my stickers.
    var sends = true
    @Environment(\.dismiss) private var dismiss

    @State private var art: StickerArt?
    @State private var noArt = false            // Vision and the fallback both failed
    @State private var revealed = false         // the cutout has taken over from the flown photo
    @State private var useOriginal = false
    @State private var saving = false
    @State private var saveError: String?
    @State private var dismissing = false       // a close is flying: the copy shows the photo
    @State private var closeToken = 0           // bump: MediaDismissHost flies the X close home
    @State private var chromeShown = false
    // ⛔ THE ORIGINAL IS FRAMED BY HAND — owner 2026-10-19: "I can't put the area I want". A drag
    // moves the photo and a pinch zooms it inside the square; the photo always covers the square.
    // Kept in stage points; `save` turns them into the crop. No drag closes this page any more: X does.
    @State private var cropZoom: CGFloat = 1
    @State private var cropOffset: CGSize = .zero
    @State private var zoomAtStart: CGFloat = 1
    @State private var offsetAtStart: CGSize = .zero
    @State private var stageSide: CGFloat = 1

    // MARK: Geometry (shared by the open, the page and the close)

    private static let topBarH: CGFloat = 60
    private static let bottomChromeH: CGFloat = 176

    private static var window: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    /// Where the sticker stage sits, in window coordinates.
    static func stageRect() -> CGRect? {
        guard let w = window else { return nil }
        return stageRect(in: w.bounds.size, insets: w.safeAreaInsets)
    }

    private static func stageRect(in size: CGSize, insets: UIEdgeInsets) -> CGRect {
        let top = insets.top + topBarH
        let bottom = size.height - insets.bottom - bottomChromeH
        let side = max(120, min(size.width - 48, bottom - top - 24, 440)).rounded()
        return CGRect(x: ((size.width - side) / 2).rounded(), y: ((top + bottom - side) / 2).rounded(),
                      width: side, height: side)
    }

    /// The stage's corners: the saved rounded-square sticker's own proportion (`roundedSquare`).
    static func cornerRadius(_ side: CGFloat) -> CGFloat { side * 0.14 }

    // MARK: Body

    var body: some View {
        GeometryReader { geo in
            let insets = Self.window?.safeAreaInsets ?? .zero
            let stage = Self.stageRect(in: geo.size, insets: insets)
            ZStack {
                // While the copy flies, its own black backdrop (under this cover) is the background.
                Color.black.opacity(arrival.landed ? 1 : 0)
                stageView(stage.width)
                    .position(x: stage.midX, y: stage.midY)
                    .opacity(dismissing || !arrival.landed ? 0 : 1)
                chrome(insets: insets, stage: stage, size: geo.size)
                    // Only the opacity animates (the attach editor's rule): the controls fade in
                    // over 0.15s with the black instead of sliding in with the cover's first layout.
                    .animation(.easeInOut(duration: 0.15)) { $0.opacity(item.sourceKey == nil || chromeShown ? 1 : 0) }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
        // Dark whatever the phone is set to, alerts included (the story surfaces' rule).
        .storyAlwaysDark()
        .overlay { dismissHost }
        // Nothing is tappable until the photo has landed (the attach editor's rule too).
        .allowsHitTesting(arrival.landed)
        .onAppear {
            // One hop, so the fade runs outside the no-animation transaction that presented the cover.
            if item.sourceKey != nil, !chromeShown { DispatchQueue.main.async { chromeShown = true } }
        }
        // The cover is really gone: release a tap on another tile that came in while it was leaving.
        .onDisappear { if item.sourceKey != nil { MediaPresentGate.noteClosed() } }
        .task { await makeArt() }
        .onChange(of: arrival.landed) { _, _ in revealIfReady() }
        .alert("Couldn't Make a Sticker", isPresented: $noArt) {
            Button("OK", role: .cancel) { close() }
        } message: {
            Text("This photo couldn't be made into a sticker. Try another one.")
        }
        .alert("Couldn't Save", isPresented: Binding(get: { saveError != nil },
                                                    set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    /// The checkerboard card, the photo the open landed on, and the cutout that lifts off it.
    private func stageView(_ side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius(side), style: .continuous)
        let cutout = (useOriginal || !revealed) ? nil : art?.cutout
        return ZStack {
            StickerCheckerboard()
            // The same picture, crop and corners the flying copy lands with, so the hand-over at
            // the landing is invisible. It is also the Original sticker, which is this crop.
            Image(uiImage: item.photo)
                .resizable()
                .scaledToFill()
                .frame(width: side, height: side)
                // The hand framing, shown only while the photo itself is the sticker.
                .scaleEffect(framingOn ? cropZoom : 1)
                .offset(framingOn ? cropOffset : .zero)
                .opacity(cutout == nil ? 1 : 0)
            if let cutout {
                Image(uiImage: cutout)
                    .resizable()
                    .scaledToFit()
                    .padding(side * 0.06)
                    .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
                    .transition(.scale(scale: 0.9).combined(with: .opacity))
            }
        }
        .frame(width: side, height: side)
        .clipShape(shape)
        .overlay(shape.strokeBorder(Color.white.opacity(0.08), lineWidth: 1))
        .animation(.spring(response: 0.4, dampingFraction: 0.82), value: cutout != nil)
        .contentShape(shape)
        .gesture(framingGesture(side), including: framingOn ? .all : .subviews)
        .onAppear { stageSide = side }
        .onChange(of: side) { _, s in stageSide = s }
    }

    /// The photo is the sticker (Original, or no subject found), so it can be framed.
    private var framingOn: Bool {
        guard let art, revealed else { return false }
        return useOriginal || art.cutout == nil
    }

    /// The photo's aspect-filled size in the square at zoom 1.
    private func fillSize(_ side: CGFloat) -> CGSize {
        let s = item.photo.size
        guard s.width > 0, s.height > 0 else { return CGSize(width: side, height: side) }
        let k = side / min(s.width, s.height)
        return CGSize(width: s.width * k, height: s.height * k)
    }

    /// Keeps the photo over the whole square: no empty edge at any zoom.
    private func clamped(_ o: CGSize, zoom: CGFloat, side: CGFloat) -> CGSize {
        let f = fillSize(side)
        let maxX = max(0, (f.width * zoom - side) / 2), maxY = max(0, (f.height * zoom - side) / 2)
        return CGSize(width: min(maxX, max(-maxX, o.width)), height: min(maxY, max(-maxY, o.height)))
    }

    private func framingGesture(_ side: CGFloat) -> some Gesture {
        let drag = DragGesture(minimumDistance: 1)
            .onChanged { v in
                cropOffset = clamped(CGSize(width: offsetAtStart.width + v.translation.width,
                                            height: offsetAtStart.height + v.translation.height),
                                     zoom: cropZoom, side: side)
            }
            .onEnded { _ in offsetAtStart = cropOffset }
        let pinch = MagnifyGesture()
            .onChanged { v in
                cropZoom = min(4, max(1, zoomAtStart * v.magnification))
                cropOffset = clamped(cropOffset, zoom: cropZoom, side: side)
            }
            .onEnded { _ in
                zoomAtStart = cropZoom
                offsetAtStart = cropOffset
            }
        return SimultaneousGesture(drag, pinch)
    }

    /// The part of the picture the square shows, in the photo's pixels (its `cg`, same pixels).
    private func framedCrop() -> CGRect {
        let w = CGFloat(item.cg.width), h = CGFloat(item.cg.height)
        let s0 = min(w, h)
        let side = max(1, stageSide)
        let visible = s0 / cropZoom
        let pxPerPt = s0 / (side * cropZoom)
        let cx = w / 2 - cropOffset.width * pxPerPt
        let cy = h / 2 - cropOffset.height * pxPerPt
        return CGRect(x: cx - visible / 2, y: cy - visible / 2, width: visible, height: visible)
    }

    private func chrome(insets: UIEdgeInsets, stage: CGRect, size: CGSize) -> some View {
        ZStack {
            // Top: the glass X (back to the library) and the page's name.
            HStack {
                CloseXButton(diameter: 44) { close() }
                    .accessibilityLabel("Close")
                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 44)
            .overlay { Text("New Sticker").font(.headline).foregroundStyle(.white) }
            .frame(maxHeight: .infinity, alignment: .top)
            .padding(.top, insets.top + 8)

            statusLine
                .position(x: size.width / 2, y: stage.maxY + 28)

            // Bottom: the switch, then Save, standing on the safe area.
            VStack(spacing: 16) {
                modeSwitch
                saveButton
            }
            .padding(.horizontal, 20)
            .padding(.bottom, insets.bottom + 12)
            .frame(maxHeight: .infinity, alignment: .bottom)
        }
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder private var statusLine: some View {
        if art == nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white)
                Text("Finding the subject…")
            }
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.7))
        } else if art?.cutout == nil {
            Text("No subject was found, so the whole photo will be the sticker.")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }

    @ViewBuilder private var modeSwitch: some View {
        if art?.cutout != nil {
            Picker("", selection: $useOriginal) {
                Text("Cutout").tag(false)
                Text("Original").tag(true)
            }
            .pickerStyle(.segmented)
            .frame(width: 240)
        } else {
            // Holds the place, so Save does not move when the switch arrives.
            Color.clear.frame(height: 32)
        }
    }

    private var saveButton: some View {
        Button { save() } label: {
            ZStack {
                if saving {
                    ProgressView().tint(.black)
                } else {
                    Text(sends ? "Send Sticker" : "Create Sticker").font(.body.weight(.semibold))
                }
            }
            .foregroundStyle(.black)
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Color.white, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(art == nil || saving)
        .opacity(art == nil ? 0.45 : 1)
        .animation(.easeInOut(duration: 0.2), value: art == nil)
    }

    /// Flies home into the tile when there is one (the drag's pipeline, `MediaDismissHost`).
    @ViewBuilder private var dismissHost: some View {
        if let key = item.sourceKey {
            MediaDismissHost(
                canBegin: { arrival.landed && !saving },
                // The photo, not the cutout: it goes back into a tile that shows the photo.
                media: {
                    guard let r = Self.stageRect() else { return nil }
                    return (r, art?.rounded ?? item.photo)
                },
                onHideContent: { dismissing = $0 },
                targetRect: { MediaOpenRects.liveRect(key) },
                targetId: { key },
                clipRect: { MediaOpenRects.liveViewRect(MediaOpenRects.key(.sticker, "grid")) },
                closeToken: closeToken,
                allowsDrag: false,   // a drag frames the photo; X closes (owner 2026-10-19)
                onDismiss: { instantDismiss() },
                copyFromMediaFrame: true)
        }
    }

    // MARK: Actions

    /// X (owner 2026-10-17): back to the photo library, not out of the flow.
    private func close() {
        if let onClose { onClose() } else if item.sourceKey != nil { closeToken += 1 } else { dismiss() }
    }

    /// The copy IS the animation, so the cover goes without its own slide.
    private func instantDismiss() {
        MediaPresentGate.noteDismissed()
        withoutPresentationAnimation { dismiss() }
    }

    private func makeArt() async {
        guard art == nil else { return }
        let cg = item.cg
        var made = await item.art.value   // started at the pick, usually done by the landing
        // 2026-10-17 (owner: his sticker came out as the whole photo): when Vision's mask finds
        // nothing, ask VisionKit's subject lift — the one the Photos app uses — before giving up.
        if let a = made, a.cutout == nil, let lifted = await StickerArtMaker.visionKitLift(cg) {
            let outlined = await Task.detached(priority: .userInitiated) { StickerArtMaker.outlined(lifted) }.value
            made = StickerArt(cutout: outlined, rounded: a.rounded)
        }
        guard let made else { noArt = true; return }
        art = made
        revealIfReady()
    }

    /// The cutout lifts off the photo once BOTH the photo has landed and the cutout is ready, a
    /// beat apart, so the landing itself is never a swap.
    private func revealIfReady() {
        guard !revealed, arrival.landed, art != nil else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { revealed = true }
    }

    private func save() {
        guard let art, !saving else { return }
        // The photo as framed by hand when it is the sticker; the cutout otherwise.
        let original = framingOn ? (StickerArtMaker.roundedSquare(item.cg, square: framedCrop()) ?? art.rounded) : art.rounded
        let image = (useOriginal ? nil : art.cutout) ?? original
        guard let png = image.pngData() else {
            saveError = "The sticker couldn't be saved. Try again."
            return
        }
        saving = true
        let picture = image.cgImage
        // ⛔ IN AT ONCE (owner 2026-12-03): the sticker is in my stickers before the page closes; the
        // hidden search words (SPEC 17.4, a second or two of Vision) used to be awaited first. They
        // are made after, and its upload is held until they are on it (`applyTerms`).
        let made: Sticker
        do {
            made = try StickerStore.shared.addMine(png: png, emoji: "🙂", origin: origin, holdUpload: true)
        } catch {
            saving = false
            saveError = "The sticker couldn't be saved. Check your free space and try again."
            return
        }
        Task { @MainActor in
            let words = await StickerAutoTerms.forImage(picture)
            StickerStore.shared.applyTerms(words, to: made.stickerId)
        }
        Task { @MainActor in
            guard sends else {
                // From the photo viewer (SPEC 17.7): kept in my stickers, nothing sent.
                StickerCreatorDoor.close { StickerSavedNote.show("Sticker created") }
                return
            }
            // ⛔ SEND, NOT SAVE — owner 2026-10-19: the button sends the new sticker into the chat it
            // was made from (it is still kept among his own), and the keys stay down after it. It
            // replaces the 2026-10-18 return to the panel with the new one in it.
            StickerCreatorDoor.sent = true
            StickerCreatorDoor.close {
                NotificationCenter.default.post(name: StickerCreatorDoor.created, object: made)
            }
        }
    }
}

/// The transparency backdrop: a quiet dark checkerboard, the convention for "nothing here".
private struct StickerCheckerboard: View {
    var body: some View {
        Canvas { ctx, size in
            let cell: CGFloat = 14
            let cols = Int((size.width / cell).rounded(.up)), rows = Int((size.height / cell).rounded(.up))
            var path = Path()
            for r in 0..<rows {
                for c in 0..<cols where (r + c) % 2 == 0 {
                    path.addRect(CGRect(x: CGFloat(c) * cell, y: CGFloat(r) * cell, width: cell, height: cell))
                }
            }
            ctx.fill(path, with: .color(.white.opacity(0.05)))
        }
        .background(Color(white: 0.1))
    }
}

// MARK: - Making the art (off the main thread, except VisionKit)

private enum StickerArtMaker {
    static let side: CGFloat = 512
    /// The sticker's white outline, in pixels of the 512 art (about 3 pt in a chat).
    static let outline: CGFloat = 12

    /// The photo upright (orientation applied) and at most `maxPixel` on its long side.
    static func normalized(_ image: UIImage, maxPixel: CGFloat = 2048) -> CGImage? {
        let w = image.size.width * image.scale, h = image.size.height * image.scale
        guard w > 0, h > 0 else { return nil }
        let s = min(1, maxPixel / max(w, h))
        let size = CGSize(width: (w * s).rounded(), height: (h * s).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }.cgImage
    }

    /// VisionKit subject lifting (iOS 17+), on the phone. Nil when it finds no subject.
    @MainActor static func visionKitLift(_ cg: CGImage) async -> UIImage? {
        guard ImageAnalyzer.isSupported else { return nil }
        let ui = UIImage(cgImage: cg)
        let analyzer = ImageAnalyzer()
        let config = ImageAnalyzer.Configuration([.visualLookUp])
        guard let analysis = try? await analyzer.analyze(ui, configuration: config) else { return nil }
        let interaction = ImageAnalysisInteraction()
        interaction.analysis = analysis
        let subjects = await interaction.subjects
        guard !subjects.isEmpty else { return nil }
        return try? await interaction.image(for: subjects)
    }

    static func makeArt(_ image: CGImage) -> StickerArt? {
        let rounded = roundedSquare(image)
        guard let rounded else { return nil }
        return StickerArt(cutout: liftSubject(image), rounded: rounded)
    }

    /// The long side the subject is looked for at. The sticker is 512 px (the cutout at most ~484 of
    /// it), so 1536 keeps a subject that fills a third of the photo at full sticker sharpness, while
    /// the mask and the masked copy no longer work on 2048 px (owner 2026-12-03: too slow).
    static let liftMaxPixel = 1536
    /// One for every lift: making a Core Image context is itself slow (it was made per sticker).
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])

    /// Vision's foreground instance mask (iOS 17+), every instance, cropped to them.
    static func liftSubject(_ image: CGImage) -> UIImage? {
        let input = scaled(image, maxPixel: liftMaxPixel) ?? image
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: input, orientation: .up, options: [:])
        do { try handler.perform([request]) } catch { return nil }
        guard let obs = request.results?.first, !obs.allInstances.isEmpty,
              let buffer = try? obs.generateMaskedImage(ofInstances: obs.allInstances, from: handler,
                                                        croppedToInstancesExtent: true)
        else { return nil }
        let ci = CIImage(cvPixelBuffer: buffer)
        guard let cg = ciContext.createCGImage(ci, from: ci.extent) else { return nil }
        return outlined(UIImage(cgImage: cg))
    }

    /// The model loads on its first use (most of the first sticker's wait): run it once on a tiny
    /// picture when the maker opens, so the real photo finds it ready. Once per launch.
    static func prewarm() {
        let side = 64
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return }
        ctx.setFillColor(UIColor.gray.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
        guard let tiny = ctx.makeImage() else { return }
        let request = VNGenerateForegroundInstanceMaskRequest()
        try? VNImageRequestHandler(cgImage: tiny, orientation: .up, options: [:]).perform([request])
    }

    /// A smaller copy when the long side is over `maxPixel`; nil when it is small enough already.
    static func scaled(_ image: CGImage, maxPixel: Int) -> CGImage? {
        let w = image.width, h = image.height
        guard max(w, h) > maxPixel else { return nil }
        let s = CGFloat(maxPixel) / CGFloat(max(w, h))
        let nw = max(1, Int((CGFloat(w) * s).rounded())), nh = max(1, Int((CGFloat(h) * s).rounded()))
        // 8-bit Display P3: wide enough for a P3 photo's colours, and always a valid 8-bit context
        // (the page's copy may be extended-range sRGB, which an 8-bit context refuses).
        let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: nw, height: nh, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: nw, height: nh))
        return ctx.makeImage()
    }

    /// ⛔ THE STICKER OUTLINE — owner 2026-10-18 (Save page redesign): the cutout gets the soft white
    /// edge a sticker has, and what the page shows is what is saved. Scaled to sit inside 512 × 512
    /// with room for the edge, keeping its aspect, transparent around it. The edge is the subject's
    /// own silhouette grown by `outline` (drawn in a ring of offsets, then filled white), under it.
    static func outlined(_ image: UIImage) -> UIImage {
        let w = image.size.width, h = image.size.height
        guard w > 0, h > 0 else { return image }
        let pad = outline + 2
        let inner = side - 2 * pad
        let scale = min(inner / w, inner / h)
        let fitted = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let canvas = CGSize(width: fitted.width + 2 * pad, height: fitted.height + 2 * pad)
        guard fitted.width >= 1, fitted.height >= 1 else { return image }
        let at = CGRect(origin: CGPoint(x: pad, y: pad), size: fitted)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        // The cutout at its final size ONCE: the ring below draws it 37 times, and each draw of the
        // full-size cutout was a fresh downscale of up to 2048 px (most of the old wait after the mask).
        let small = UIGraphicsImageRenderer(size: fitted, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: fitted))
        }
        let renderer = UIGraphicsImageRenderer(size: canvas, format: format)
        let silhouette = renderer.image { ctx in
            small.draw(in: at)
            for (count, radius) in [(24, outline), (12, outline / 2)] {
                for k in 0..<count {
                    let a = CGFloat(k) / CGFloat(count) * 2 * .pi
                    small.draw(in: at.offsetBy(dx: cos(a) * radius, dy: sin(a) * radius))
                }
            }
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: canvas), blendMode: .sourceIn)
        }
        return renderer.image { _ in
            silhouette.draw(at: .zero)
            small.draw(in: at)
        }
    }

    /// The middle square of the photo, 512 px, with rounded corners (transparent outside them).
    /// `square`: the part to keep, in the image's pixels (the Save page's hand framing); nil = the middle.
    static func roundedSquare(_ image: CGImage, square: CGRect? = nil) -> UIImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let s = min(w, h)
        let area = (square ?? CGRect(x: (w - s) / 2, y: (h - s) / 2, width: s, height: s))
            .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        guard s > 0, !area.isEmpty, let crop = image.cropping(to: area) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        let rect = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(size: rect.size, format: format).image { _ in
            UIBezierPath(roundedRect: rect, cornerRadius: side * 0.14).addClip()
            UIImage(cgImage: crop).draw(in: rect)
        }
    }
}

/// "Sticker saved": a glass pill under the status bar for a moment, then gone. Not a banner and not
/// a sound; it only confirms the tap did something.
@MainActor enum StickerSavedNote {
    static func show(_ text: String = "Sticker saved") {
        guard let window = UIApplication.shared.connectedScenes
            .compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first else { return }
        let pill = UIVisualEffectView(effect: UIGlassEffect(style: .regular))
        pill.isUserInteractionEnabled = false
        pill.clipsToBounds = true
        let icon = UIImageView(image: UIImage(systemName: "checkmark.circle.fill",
                                              withConfiguration: UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)))
        icon.tintColor = .systemGreen
        let label = UILabel()
        label.text = text
        label.font = .systemFont(ofSize: 15, weight: .semibold)
        label.textColor = .label
        let row = UIStackView(arrangedSubviews: [icon, label])
        row.spacing = 8
        row.alignment = .center
        row.translatesAutoresizingMaskIntoConstraints = false
        pill.contentView.addSubview(row)
        NSLayoutConstraint.activate([
            row.centerXAnchor.constraint(equalTo: pill.contentView.centerXAnchor),
            row.centerYAnchor.constraint(equalTo: pill.contentView.centerYAnchor),
        ])
        let size = row.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize)
        let w = size.width + 32, h: CGFloat = 44
        pill.frame = CGRect(x: (window.bounds.width - w) / 2, y: window.safeAreaInsets.top + 8, width: w, height: h)
        pill.layer.cornerRadius = h / 2
        window.addSubview(pill)
        pill.alpha = 0
        pill.transform = CGAffineTransform(translationX: 0, y: -12)
        UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            pill.alpha = 1
            pill.transform = .identity
        }
        UIView.animate(withDuration: 0.25, delay: 1.8, options: [.curveEaseIn], animations: {
            pill.alpha = 0
            pill.transform = CGAffineTransform(translationX: 0, y: -12)
        }, completion: { _ in pill.removeFromSuperview() })
    }
}

// MARK: - Picking a video for a sticker

/// Claims a PhotoKit callback once (it can be called more than once: degraded, then final).
private final class StickerOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}

/// THE CLIP AS PHOTOKIT'S CURRENT VERSION (SPEC 7.2, R28). A clip on the phone is read in place, no
/// copy. An iCloud clip comes down with a progress ring and Cancel, after a check that there is room
/// for it; 30 seconds with no progress at all means it is not coming ("This video isn't on your phone
/// right now."). Edited and slow-motion clips come back as the rendered composition, which the
/// reader takes as it is.
@MainActor
final class StickerVideoFetch: ObservableObject {
    /// 0...1 while an iCloud clip comes down; nil otherwise.
    @Published private(set) var progress: Double?
    private var requestID: PHImageRequestID?
    private var lastChange = Date()
    private var cancelled = false
    private var stalled = false
    private var watchdog: Task<Void, Never>?

    func cancel() {
        cancelled = true
        if let id = requestID { PHImageManager.default().cancelImageRequest(id) }
    }

    func fetch(_ asset: PHAsset) async throws -> AVAsset {
        cancelled = false
        stalled = false
        let local = await request(asset, network: false)
        if let av = local.asset { return av }
        if cancelled { throw StickerMakerError.cancelled }
        // Not on the phone: room for the whole file first, plus 200 MB.
        if let need = Self.videoBytes(asset), let free = StickerMakerError.freeBytes(),
           need + 200 * 1024 * 1024 > free {
            throw StickerMakerError.lowDisk
        }
        progress = 0
        lastChange = Date()
        startWatchdog()
        defer {
            watchdog?.cancel()
            watchdog = nil
            progress = nil
            requestID = nil
        }
        let remote = await request(asset, network: true)
        if let av = remote.asset { return av }
        if stalled { throw StickerMakerError.notOnPhone }
        if cancelled { throw StickerMakerError.cancelled }
        throw StickerMakerError.notOnPhone
    }

    private func request(_ asset: PHAsset, network: Bool) async -> (asset: AVAsset?, inCloud: Bool) {
        let opts = PHVideoRequestOptions()
        opts.version = .current
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = network
        if network {
            opts.progressHandler = { [weak self] p, _, _, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.noteProgress(p) }
                }
            }
        }
        let once = StickerOnce()
        return await withCheckedContinuation { (cont: CheckedContinuation<(asset: AVAsset?, inCloud: Bool), Never>) in
            requestID = PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { av, _, info in
                guard once.claim() else { return }
                let inCloud = (info?[PHImageResultIsInCloudKey] as? NSNumber)?.boolValue ?? false
                cont.resume(returning: (av, inCloud))
            }
        }
    }

    private func noteProgress(_ p: Double) {
        if progress != p { lastChange = Date() }
        progress = p
    }

    private func startWatchdog() {
        watchdog?.cancel()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if Date().timeIntervalSince(self.lastChange) > 30 {
                    self.stalled = true
                    self.cancel()
                    return
                }
            }
        }
    }

    /// The video file's size as PhotoKit reports it (nil when it does not say).
    private static func videoBytes(_ asset: PHAsset) -> Int64? {
        let res = PHAssetResource.assetResources(for: asset)
        let r = res.first(where: { $0.type == .fullSizeVideo }) ?? res.first(where: { $0.type == .video })
        return (r?.value(forKey: "fileSize") as? NSNumber)?.int64Value
    }

    /// A Live Photo's moving part, copied to a temp file (the source removes it when done).
    func fetchLiveVideo(_ asset: PHAsset) async throws -> URL {
        let res = PHAssetResource.assetResources(for: asset)
        guard let r = res.first(where: { $0.type == .fullSizePairedVideo })
                ?? res.first(where: { $0.type == .pairedVideo }) else { throw StickerMakerError.noVideo }
        if let free = StickerMakerError.freeBytes(), free < 250 * 1024 * 1024 { throw StickerMakerError.lowDisk }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("vsticker-live-\(UUID().uuidString).mov")
        let opts = PHAssetResourceRequestOptions()
        opts.isNetworkAccessAllowed = true
        opts.progressHandler = { [weak self] p in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.noteProgress(p) }
            }
        }
        defer { progress = nil }
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: r, toFile: url, options: opts) { err in
                    if let err { cont.resume(throwing: err) } else { cont.resume() }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw StickerMakerError.notOnPhone
        }
        return url
    }
}

/// Edit of a video sticker I made: fetches its source clip, then the maker opens on Screen B with
/// the saved trim, square and text.
private struct StickerVideoEditOpener: View {
    let asset: PHAsset
    let recipe: StickerVideoRecipe
    let stickerId: String
    @StateObject private var fetch = StickerVideoFetch()
    @State private var model: StickerVideoMakerModel?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                StickerVideoMakerView(model: model, onClose: { StickerCreatorDoor.close() })
            } else {
                VStack(spacing: 14) {
                    if let p = fetch.progress {
                        ProgressView(value: p).tint(.white).frame(width: 160)
                        Text("Downloading...").font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    } else {
                        ProgressView().tint(.white)
                    }
                    Button {
                        fetch.cancel()
                        StickerCreatorDoor.close()
                    } label: {
                        Text("Cancel")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 18)
                            .frame(height: 36)
                            .liquidGlass(Capsule(), interactive: true)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .storyAlwaysDark()
        .task { await load() }
        .alert("Couldn't Edit the Sticker", isPresented: Binding(get: { failure != nil },
                                                                set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { StickerCreatorDoor.close() }
        } message: {
            Text(failure ?? "")
        }
    }

    private func load() async {
        guard model == nil else { return }
        do {
            let source: StickerVideoSource
            if asset.mediaType == .image {
                let url = try await fetch.fetchLiveVideo(asset)
                source = try await StickerVideoSource.open(AVURLAsset(url: url), assetId: asset.localIdentifier,
                                                           origin: .made, ownedFile: url)
            } else {
                let av = try await fetch.fetch(asset)
                source = try await StickerVideoSource.open(av, assetId: asset.localIdentifier, origin: .made)
            }
            let m = StickerVideoMakerModel(source: source, fromChat: StickerCreatorDoor.fromChat,
                                           recipe: recipe, editingSid: stickerId)
            m.player.loop(m.trimRange)
            model = m
        } catch let e as StickerMakerError {
            if e.message.isEmpty { StickerCreatorDoor.close() } else { failure = e.message }
        } catch {
            failure = StickerMakerError.unreadable.message
        }
    }
}

/// A chat video already on the phone: checked, then the maker on Screen A.
private struct StickerVideoURLOpener: View {
    let url: URL
    let origin: StickerOrigin
    @State private var model: StickerVideoMakerModel?
    @State private var failure: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let model {
                StickerVideoMakerView(model: model, onClose: { StickerCreatorDoor.close() })
            } else {
                ProgressView().tint(.white)
            }
        }
        .storyAlwaysDark()
        .task { await load() }
        .alert("Couldn't Make a Sticker", isPresented: Binding(get: { failure != nil },
                                                              set: { if !$0 { failure = nil } })) {
            Button("OK", role: .cancel) { StickerCreatorDoor.close() }
        } message: {
            Text(failure ?? "")
        }
    }

    private func load() async {
        guard model == nil else { return }
        do {
            let source = try await StickerVideoSource.open(AVURLAsset(url: url), assetId: nil, origin: origin)
            model = StickerVideoMakerModel(source: source, fromChat: StickerCreatorDoor.fromChat)
        } catch let e as StickerMakerError {
            failure = e.message.isEmpty ? StickerMakerError.unreadable.message : e.message
        } catch {
            failure = StickerMakerError.unreadable.message
        }
    }
}
