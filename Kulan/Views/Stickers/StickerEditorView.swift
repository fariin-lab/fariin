import AVFoundation
import Photos
import SwiftUI
import UIKit

// ⛔ SCREEN B: CREATE STICKER — owner 2026-12-01, his screenshot: a "Create sticker" screen with Trim
// and Add text. The square shows the trimmed part looping; a pinch and a drag move the VIDEO under
// the fixed square (that is "set the area he wants" and "zoom in or zoom out"), a double tap goes
// between the whole picture and 2x. Text: up to 3. Next starts the encode and opens the finish
// sheet (StickerFinishSheet), so the file is usually ready before Create.
//
// ⛔ NO ZOOM CONTROL (owner 2026-12-01, SPEC 17.2): no "Zoom: Still | In | Out" and no moving zoom.
// The fingers choose the square, and the sticker always holds that one square (cropStart == cropEnd).
//
// Every number lives in the clip's DISPLAY space (upright, mirrored as shown, pixels, top-left), the
// same space VideoStickerEncoder crops in, so what the square shows is what the sticker holds.

/// Kept only so a recipe saved by an older build still decodes; the maker always writes `.still`
/// and ignores the rest.
enum StickerZoomMode: String, Codable {
    case still, zoomIn = "in", zoomOut = "out"
}

/// The words the maker shows when a video cannot become a sticker (SPEC 7.2).
struct StickerMakerError: Error {
    let message: String

    static let noVideo = StickerMakerError(message: "This file has no video.")
    static let tooShort = StickerMakerError(message: "Pick a video at least half a second long.")
    static let tooSmall = StickerMakerError(message: "This video is too small to make a sticker.")
    static let lowDisk = StickerMakerError(message: "Your phone is almost full.")
    static let notOnPhone = StickerMakerError(message: "This video isn't on your phone right now.")
    static let unreadable = StickerMakerError(message: "This video couldn't be opened. Try another one.")
    static let encode = StickerMakerError(message: "Couldn't make this sticker. Try a shorter part or another video.")
    static let cancelled = StickerMakerError(message: "")

    /// Free bytes on the phone for things the user asked for (nil when the system will not say).
    static func freeBytes() -> Int64? {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
        return (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
    }
}

/// The picked clip, checked once: it has video, is long enough, big enough, and there is room.
final class StickerVideoSource {
    let asset: AVAsset
    let assetId: String?
    /// Upright size in pixels (the composition transform applied).
    let display: CGSize
    let duration: Double
    let origin: StickerOrigin
    /// A file this source made (a Live Photo's moving part copied out), removed with it.
    private let ownedFile: URL?

    private init(asset: AVAsset, assetId: String?, display: CGSize, duration: Double,
                 origin: StickerOrigin, ownedFile: URL?) {
        self.asset = asset
        self.assetId = assetId
        self.display = display
        self.duration = duration
        self.origin = origin
        self.ownedFile = ownedFile
    }

    deinit {
        if let ownedFile { try? FileManager.default.removeItem(at: ownedFile) }
    }

    static func open(_ asset: AVAsset, assetId: String?, origin: StickerOrigin,
                     ownedFile: URL? = nil) async throws -> StickerVideoSource {
        func fail(_ e: StickerMakerError) -> StickerMakerError {
            if let ownedFile { try? FileManager.default.removeItem(at: ownedFile) }
            return e
        }
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let track = tracks.first else { throw fail(.noVideo) }
        guard let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform),
              let length = try? await asset.load(.duration) else { throw fail(.unreadable) }
        let seconds = length.seconds
        guard seconds.isFinite, seconds > 0 else { throw fail(.unreadable) }
        guard seconds >= VideoStickerSpec.minDuration - 0.02 else { throw fail(.tooShort) }
        let display = StickerVideoGeometry.displaySize(natural: natural, transform: transform)
        guard min(display.width, display.height) >= 64 else { throw fail(.tooSmall) }
        if let free = StickerMakerError.freeBytes(), free < 50 * 1024 * 1024 { throw fail(.lowDisk) }
        return StickerVideoSource(asset: asset, assetId: assetId, display: display, duration: seconds,
                                  origin: origin, ownedFile: ownedFile)
    }
}

/// How a sticker was made, kept next to it as `<id>.recipe.json` for Edit. Never uploaded.
struct StickerVideoRecipe: Codable {
    var recipeVersion = 1
    var assetId: String?
    var trimStart: Double
    var trimEnd: Double
    var crop: CGRect
    var zoom: StickerZoomMode
    var texts: [StickerTextItem]

    static func load(stickerId: String) -> StickerVideoRecipe? {
        guard let d = try? Data(contentsOf: StickerStore.recipeFile(stickerId)) else { return nil }
        return try? JSONDecoder().decode(StickerVideoRecipe.self, from: d)
    }
}

// MARK: - The maker's state (Screens A, B and C share it)

@MainActor
final class StickerVideoMakerModel: ObservableObject, Identifiable {
    enum Screen { case trim, edit }
    struct Encoded {
        let version: Int
        let output: VideoStickerEncoder.Output
    }

    let id = UUID()
    let source: StickerVideoSource
    /// Opened from a chat: the finish sheet also offers "Create and send".
    let fromChat: Bool
    /// Edit of a sticker I made: the new one replaces it (`sourceSid`, SPEC R6).
    let editingSid: String?
    let player: StickerLoopPlayer
    let thumbs: StickerThumbCache

    @Published var screen: Screen
    @Published private(set) var confirmedOnce: Bool
    @Published var trimStart: Double { didSet { if trimStart != oldValue { changed() } } }
    @Published var trimEnd: Double { didSet { if trimEnd != oldValue { changed() } } }
    @Published var crop: CGRect { didSet { if crop != oldValue { changed() } } }
    @Published var texts: [StickerTextItem] { didSet { if texts != oldValue { changed() } } }
    /// Bumped by every edit. An encode carries the number it was started for; a result for an older
    /// number is thrown away and Create waits for the newest (SPEC R32).
    @Published private(set) var recipeVersion = 0
    @Published private(set) var encoded: Encoded?
    @Published private(set) var encodeFailed = false

    private var encodeTask: Task<VideoStickerEncoder.Output, Error>?
    private var encodeVersion = -1
    private var trimBeforeReopen: (Double, Double)?
    private var finished = false

    init(source: StickerVideoSource, fromChat: Bool, recipe: StickerVideoRecipe? = nil, editingSid: String? = nil) {
        self.source = source
        self.fromChat = fromChat
        self.editingSid = editingSid
        player = StickerLoopPlayer(asset: source.asset)
        thumbs = StickerThumbCache(asset: source.asset)
        let d = source.duration
        let minLen = min(VideoStickerSpec.minDuration, d)
        var s = 0.0, e = min(VideoStickerSpec.maxDuration, d)
        if let recipe, recipe.trimStart >= 0, recipe.trimEnd <= d + 0.05,
           recipe.trimEnd - recipe.trimStart >= minLen - 0.01,
           recipe.trimEnd - recipe.trimStart <= VideoStickerSpec.maxDuration + 0.01 {
            s = recipe.trimStart
            e = min(d, recipe.trimEnd)
        }
        _trimStart = Published(initialValue: s)
        _trimEnd = Published(initialValue: e)
        let fit = StickerVideoGeometry.fit(source.display)
        let canZoom = min(source.display.width, source.display.height) >= 160
        let startCrop = (canZoom ? recipe.map { StickerVideoGeometry.clamp($0.crop, in: source.display) } : nil) ?? fit
        _crop = Published(initialValue: startCrop)
        _texts = Published(initialValue: Array((recipe?.texts ?? []).prefix(StickerTextRender.maxItems)))
        _screen = Published(initialValue: recipe == nil ? .trim : .edit)
        _confirmedOnce = Published(initialValue: recipe != nil)
    }

    // MARK: Derived

    var trimRange: CMTimeRange {
        CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                    duration: CMTime(seconds: max(0.1, trimEnd - trimStart), preferredTimescale: 600))
    }

    /// A clip whose short side is under 160 px has no zoom: the square is the whole short side (R30).
    var canZoom: Bool { min(source.display.width, source.display.height) >= 160 }

    /// The square at the start and at the end of the loop: always the same one (Still, SPEC 17.2).
    var cropPair: (start: CGRect, end: CGRect) {
        guard canZoom else {
            let f = StickerVideoGeometry.fit(source.display)
            return (f, f)
        }
        return (crop, crop)
    }

    var recipe: StickerVideoRecipe {
        StickerVideoRecipe(assetId: source.assetId, trimStart: trimStart, trimEnd: trimEnd,
                           crop: crop, zoom: .still, texts: texts)
    }

    // MARK: Screens

    func confirmTrim() {
        confirmedOnce = true
        trimBeforeReopen = nil
        screen = .edit
        player.loop(trimRange)
    }

    /// The Trim chip: Screen A again, the current trim kept so X can put it back.
    func openTrim() {
        trimBeforeReopen = (trimStart, trimEnd)
        screen = .trim
    }

    func cancelTrim() {
        if let t = trimBeforeReopen {
            trimStart = t.0
            trimEnd = t.1
        }
        trimBeforeReopen = nil
        screen = .edit
        player.loop(trimRange)
    }

    /// Reset: the whole picture. Trim and text stay.
    func reset() {
        crop = StickerVideoGeometry.fit(source.display)
    }

    // MARK: Encoding

    private func changed() {
        recipeVersion += 1
        // Back from the finish sheet and an edit: the running encode is stale, stop it.
        encodeTask?.cancel()
        encodeTask = nil
        if let e = encoded { try? FileManager.default.removeItem(at: e.output.mp4) }
        encoded = nil
        encodeFailed = false
    }

    /// Next: the encode starts at once, off the main thread, inside a background task (the hardware
    /// encoder is not there in the background, R32).
    func startEncode() {
        if encodeVersion == recipeVersion, encodeTask != nil || encoded != nil { return }
        encodeTask?.cancel()
        let version = recipeVersion
        encodeVersion = version
        encodeFailed = false
        let pair = cropPair
        let cut = VideoStickerCut(range: trimRange, cropStart: pair.start, cropEnd: pair.end,
                                  overlay: StickerTextRender.overlay(texts))
        let asset = source.asset
        let bg = StickerBackgroundTask.begin()
        let task = Task.detached(priority: .utility) {
            try await VideoStickerEncoder.make(asset: asset, cut: cut)
        }
        encodeTask = task
        Task { [weak self] in
            let result = await task.result
            bg.end()
            // A result for older edits (or a cancelled one) is thrown away, never shown as a failure.
            guard let self, self.encodeVersion == version, version == self.recipeVersion else {
                if case .success(let out) = result { try? FileManager.default.removeItem(at: out.mp4) }
                return
            }
            self.encodeTask = nil
            switch result {
            case .success(let out): self.encoded = Encoded(version: version, output: out)
            case .failure: self.encodeFailed = true
            }
        }
    }

    /// The file for the newest edits: ready now, or the running encode, or a new one. A failure
    /// while the app was in the background is tried once more when it is back (R32).
    func awaitNewest() async throws -> VideoStickerEncoder.Output {
        for attempt in 0..<2 {
            if let e = encoded, e.version == recipeVersion { return e.output }
            startEncode()
            guard let task = encodeTask else {
                if let e = encoded, e.version == recipeVersion { return e.output }
                continue
            }
            let version = recipeVersion
            do {
                let out = try await task.value
                if version == recipeVersion { return out }
            } catch {
                if attempt == 0, UIApplication.shared.applicationState != .active {
                    await Self.waitUntilActive()
                    continue
                }
                throw error
            }
        }
        throw VideoStickerEncoder.Failure.failed
    }

    private static func waitUntilActive() async {
        if UIApplication.shared.applicationState == .active { return }
        for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
            return
        }
    }

    // MARK: Create

    /// Create: the sheet and the editor close at once; a toast says "Making sticker..." while the
    /// encode still runs, then "Sticker ready". The sticker is first in my stickers and plays from
    /// the local file at once; the upload to our server runs behind it (StickerOutbox).
    ///
    /// No emoji or words are asked for (SPEC 17.3): the emoji is the first one typed on the sticker
    /// (the default otherwise), and the hidden search words are made on this phone from the finished
    /// file (StickerAutoTerms, SPEC 17.4). Nothing is shared anywhere (SPEC 17.6).
    func create(send: Bool) {
        guard !finished else { return }
        finished = true
        let readyOut = encoded?.version == recipeVersion ? encoded?.output : nil
        let toast = StickerMakingToast.show(making: readyOut == nil)
        StickerCreatorDoor.sent = send
        let typed = texts.map(\.text)
        // ⛔ IN AT ONCE (owner 2026-12-03: the new sticker took seconds to reach the panel). The
        // finished file goes into my stickers BEFORE the door closes, so the panel it goes back to
        // already has it, with its upload ring. The search words are made after (they used to be
        // awaited first, a second or two of Vision); the upload is held until they are on it.
        let early = readyOut.flatMap { self.insertMade($0) }
        StickerCreatorDoor.close()
        player.stop()
        Task { @MainActor in
            let out: VideoStickerEncoder.Output
            let made: Sticker
            if let readyOut, let early {
                out = readyOut
                made = early
            } else {
                do {
                    out = try await self.awaitNewest()
                } catch {
                    self.failedCreate(toast, StickerMakerError.encode.message)
                    return
                }
                guard let m = self.insertMade(out) else {
                    self.failedCreate(toast, "The sticker couldn't be saved. Check your free space and try again.")
                    return
                }
                made = m
            }
            try? FileManager.default.removeItem(at: out.mp4)
            self.encoded = nil
            // Edit: the new sticker takes the old one's place (SPEC 7.2); copies already sent stay.
            if let old = self.editingSid {
                let oldId = StickerLibrary.shared.currentId(old)
                let gone = StickerStore.shared.favorites
                    .filter { $0.source == .mine && $0.stickerId == oldId && $0.id != made.id }
                    .map(\.id)
                if !gone.isEmpty { StickerStore.shared.removeFavorites(Set(gone)) }
            }
            Self.saveRecipe(self.recipe, for: made)
            StickerMakerRecovery.clear()
            toast.ready(poster: out.posterImage)
            if send { NotificationCenter.default.post(name: StickerCreatorDoor.created, object: made) }
            // The hidden search words, from the saved copy (the encoder's file is gone); the held
            // upload starts once they are on the sticker.
            let keywords = await StickerAutoTerms.forVideo(StickerStore.mp4File(made.stickerId), typed: typed)
            StickerStore.shared.applyTerms(keywords, to: made.stickerId)
        }
    }

    /// The finished file into my stickers (first in Saved), its upload held for the search words.
    /// Nil when it could not be written.
    private func insertMade(_ out: VideoStickerEncoder.Output) -> Sticker? {
        let emojis = StickerTextRender.firstEmoji(texts).map { [$0] } ?? []
        guard let mp4 = try? Data(contentsOf: out.mp4) else { return nil }
        return try? StickerStore.shared.addMade(kind: .video, main: mp4, poster: out.poster,
                                                thumb: out.thumb, mini: out.mini, durMs: out.durMs,
                                                emojis: emojis, keywords: [],
                                                origin: source.origin, sourceSid: editingSid,
                                                holdUpload: true)
    }

    /// Kept 2 minutes: a tap on the toast opens the editor where it was.
    private func failedCreate(_ toast: StickerMakingToast, _ words: String) {
        finished = false
        StickerMakerRecovery.keep(self)
        toast.fail(words) { StickerCreatorDoor.reopen() }
    }

    /// X / Discard: nothing kept.
    func discard() {
        finished = true
        encodeTask?.cancel()
        encodeTask = nil
        if let e = encoded { try? FileManager.default.removeItem(at: e.output.mp4) }
        encoded = nil
        player.stop()
    }

    /// Reopened after a failure: playing again.
    func resumeAfterReopen() {
        finished = false
        screen = .edit
        player.loop(trimRange)
    }

    private static func saveRecipe(_ r: StickerVideoRecipe, for s: Sticker) {
        guard let d = try? JSONEncoder().encode(r) else { return }
        try? d.write(to: StickerStore.recipeFile(s.stickerId), options: .atomic)
    }
}

/// One `beginBackgroundTask` per encode, ended when the encode ends or time runs out.
final class StickerBackgroundTask: @unchecked Sendable {
    private var id: UIBackgroundTaskIdentifier = .invalid

    @MainActor static func begin() -> StickerBackgroundTask {
        let t = StickerBackgroundTask()
        t.id = UIApplication.shared.beginBackgroundTask(withName: "vsticker.encode") {
            MainActor.assumeIsolated { t.end() }
        }
        return t
    }

    @MainActor func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

/// A sticker whose Create failed stays openable for 2 minutes (SPEC 7.2).
@MainActor
enum StickerMakerRecovery {
    private static var kept: (model: StickerVideoMakerModel, until: Date)?

    static func keep(_ m: StickerVideoMakerModel) {
        let until = Date().addingTimeInterval(120)
        kept = (m, until)
        DispatchQueue.main.asyncAfter(deadline: .now() + 121) {
            MainActor.assumeIsolated {
                if let k = kept, k.model === m, k.until <= Date() {
                    kept = nil
                    m.discard()
                }
            }
        }
    }

    static func take() -> StickerVideoMakerModel? {
        guard let k = kept else { return nil }
        kept = nil
        guard k.until > Date() else { k.model.discard(); return nil }
        return k.model
    }

    static func clear() { kept = nil }
}

// MARK: - The maker (Screens A and B, and the finish sheet over them)

struct StickerVideoMakerView: View {
    @ObservedObject var model: StickerVideoMakerModel
    /// Set when the maker is the door's own root (reopened, Edit): X closes the door. Nil: the maker
    /// is a cover over the picker and X goes back to it.
    var onClose: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var finishing = false
    @State private var confirmDiscard = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if model.screen == .trim {
                StickerTrimView(model: model, onClose: { closeTrim() }, onConfirm: { model.confirmTrim() })
            } else {
                StickerEditorView(model: model,
                                  onClose: { confirmDiscard = true },
                                  onNext: {
                                      model.startEncode()
                                      finishing = true
                                  })
            }
        }
        .storyAlwaysDark()
        .sheet(isPresented: $finishing) {
            StickerFinishSheet(model: model)
        }
        .darkConfirm("Discard this sticker?", isPresented: $confirmDiscard, destructive: "Discard",
                     onDestructive: { leave() })
    }

    private func closeTrim() {
        if model.confirmedOnce { model.cancelTrim() } else { leave() }
    }

    private func leave() {
        model.discard()
        if let onClose { onClose() } else { dismiss() }
    }
}

// MARK: - Screen B

struct StickerEditorView: View {
    @ObservedObject var model: StickerVideoMakerModel
    let onClose: () -> Void
    let onNext: () -> Void

    @Environment(\.displayScale) private var displayScale

    // The area gesture: the square at the start, and the finger's pan / pinch since then.
    @State private var gestureStart: CGRect?
    @State private var pan: CGSize = .zero
    @State private var mag: CGFloat = 1
    @State private var anchor = CGPoint(x: 0.5, y: 0.5)
    @State private var panning = false
    @State private var pinching = false

    // Text.
    @State private var canvasSide: CGFloat = 0
    @State private var textImage: UIImage?
    @State private var editingText: UUID?
    @State private var textMenuFor: UUID?
    @State private var textStart: StickerTextItem?
    @State private var textDragging = false
    @State private var textPinching = false
    @State private var textRotating = false
    @State private var snapped = false

    private static let settle = Animation.spring(response: 0.3, dampingFraction: 0.8)

    var body: some View {
        VStack(spacing: 0) {
            navBar
            GeometryReader { area in
                let side = max(120, min(area.size.width - 48, 360))
                let origin = CGPoint(x: (area.size.width - side) / 2, y: (area.size.height - side) / 2)
                canvas(side)
                    .position(x: area.size.width / 2, y: area.size.height / 2)
                    .frame(width: area.size.width, height: area.size.height)
                    .contentShape(Rectangle())
                    .gesture(areaGesture(side: side, origin: origin), including: model.canZoom ? .all : .subviews)
                    .onAppear { setSide(side) }
                    .onChange(of: side) { _, s in setSide(s) }
            }
            .clipped()
            toolRow
                .padding(.bottom, 12)
        }
        .background(Color.black.ignoresSafeArea())
        .overlay { textEditor }
        .onChange(of: model.texts) { _, _ in renderText() }
        .confirmationDialog("", isPresented: Binding(get: { textMenuFor != nil },
                                                     set: { if !$0 { textMenuFor = nil } })) {
            Button("Edit") {
                editingText = textMenuFor
                textMenuFor = nil
            }
            Button("Delete", role: .destructive) {
                if let id = textMenuFor { model.texts.removeAll { $0.id == id } }
                textMenuFor = nil
            }
        }
    }

    // MARK: Bars

    private var navBar: some View {
        HStack {
            CloseXButton(diameter: 44) { onClose() }
                .accessibilityLabel("Close")
            Spacer()
            Button { onNext() } label: {
                Text("Next")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 20)
                    .frame(height: 36)
                    .background(Color.white, in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .overlay { Text("Create sticker").font(.headline).foregroundStyle(.white) }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    private var toolRow: some View {
        HStack(spacing: 10) {
            chip("Trim") { model.openTrim() }
            chip("Aa  Text") { addText() }
                .disabled(model.texts.count >= StickerTextRender.maxItems)
                .opacity(model.texts.count >= StickerTextRender.maxItems ? 0.45 : 1)
            chip("Reset") {
                withAnimation(Self.settle) { model.reset() }
            }
        }
        .frame(height: 44)
    }

    private func chip(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { chipLabel(title) }
            .buttonStyle(.plain)
    }

    private func chipLabel(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .liquidGlass(Capsule(), interactive: true)
            .contentShape(Capsule())
    }

    // MARK: Canvas

    private func canvas(_ side: CGFloat) -> some View {
        let shape = RoundedRectangle(cornerRadius: side * VideoStickerSpec.cornerFraction, style: .continuous)
        return ZStack(alignment: .topLeading) {
            let r = model.crop
            let k = side / max(1, r.width)
            let w = model.source.display.width * k, h = model.source.display.height * k
            ZStack(alignment: .topLeading) {
                // The rest of the frame, dimmed, so the square reads as a choice.
                StickerPlayerLayerView(player: model.player.player, gravity: .resize)
                    .frame(width: w, height: h)
                    .offset(x: -r.minX * k, y: -r.minY * k)
                    .opacity(0.35)
                StickerPlayerLayerView(player: model.player.player, gravity: .resize)
                    .frame(width: w, height: h)
                    .offset(x: -r.minX * k, y: -r.minY * k)
                    .frame(width: side, height: side, alignment: .topLeading)
                    .clipShape(shape)
            }
            .frame(width: side, height: side, alignment: .topLeading)
            if let textImage {
                Image(uiImage: textImage)
                    .resizable()
                    .frame(width: side, height: side)
                    .clipShape(shape)
                    .allowsHitTesting(false)
            }
            if textDragging || textPinching || textRotating {
                let inset = side * StickerTextRender.inset
                RoundedRectangle(cornerRadius: side * VideoStickerSpec.cornerFraction - inset, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .frame(width: side - 2 * inset, height: side - 2 * inset)
                    .offset(x: inset, y: inset)
                    .allowsHitTesting(false)
            }
            ForEach(model.texts) { item in
                textHandle(item, side: side)
            }
        }
        .frame(width: side, height: side, alignment: .topLeading)
        .overlay(shape.strokeBorder(Color.white.opacity(0.18), lineWidth: 1).allowsHitTesting(false))
    }

    // MARK: Area (pinch and pan, one gesture)

    private func areaGesture(side: CGFloat, origin: CGPoint) -> some Gesture {
        let drag = DragGesture(minimumDistance: 4)
            .onChanged { v in
                beginArea()
                panning = true
                pan = v.translation
                applyArea(side: side)
            }
            .onEnded { _ in
                panning = false
                endArea()
            }
        let pinch = MagnifyGesture()
            .onChanged { v in
                beginArea()
                if !pinching {
                    // Where the fingers started, as a share of the square (zoom holds that point).
                    let ax = (v.startLocation.x - origin.x) / side
                    let ay = (v.startLocation.y - origin.y) / side
                    anchor = CGPoint(x: min(1, max(0, ax)), y: min(1, max(0, ay)))
                }
                pinching = true
                mag = v.magnification
                applyArea(side: side)
            }
            .onEnded { _ in
                pinching = false
                endArea()
            }
        let doubleTap = SpatialTapGesture(count: 2)
            .onEnded { v in
                doubleTapped(at: CGPoint(x: (v.location.x - origin.x) / side, y: (v.location.y - origin.y) / side))
            }
        return SimultaneousGesture(SimultaneousGesture(drag, pinch), doubleTap)
    }

    private func beginArea() {
        if gestureStart == nil {
            gestureStart = model.crop
            pan = .zero
            mag = 1
        }
    }

    private func applyArea(side: CGFloat) {
        guard let start = gestureStart else { return }
        let s = start.width / max(0.05, mag)
        let pivot = CGPoint(x: start.minX + anchor.x * start.width, y: start.minY + anchor.y * start.height)
        let k = side / max(1, s)   // points per pixel at the new size
        let r = CGRect(x: pivot.x - anchor.x * s - pan.width / k,
                       y: pivot.y - anchor.y * s - pan.height / k,
                       width: s, height: s)
        model.crop = StickerVideoGeometry.rubberBand(r, in: model.source.display)
    }

    private func endArea() {
        guard !panning, !pinching else { return }
        gestureStart = nil
        pan = .zero
        mag = 1
        anchor = CGPoint(x: 0.5, y: 0.5)
        withAnimation(Self.settle) {
            model.crop = StickerVideoGeometry.clamp(model.crop, in: model.source.display)
        }
    }

    /// Whole picture <-> 2x at the tapped point.
    private func doubleTapped(at u: CGPoint) {
        let display = model.source.display
        let fit = StickerVideoGeometry.fit(display)
        withAnimation(Self.settle) {
            if model.crop.width < fit.width * 0.95 {
                model.crop = fit
            } else {
                let c = model.crop
                let p = CGPoint(x: c.minX + u.x * c.width, y: c.minY + u.y * c.height)
                let s = max(StickerVideoGeometry.minSide(display), fit.width / 2)
                model.crop = StickerVideoGeometry.clamp(CGRect(x: p.x - s / 2, y: p.y - s / 2, width: s, height: s),
                                                        in: display)
            }
        }
    }

    // MARK: Text

    private func setSide(_ s: CGFloat) {
        guard abs(s - canvasSide) > 0.5 else { return }
        canvasSide = s
        renderText()
    }

    private func renderText() {
        guard canvasSide > 1 else { return }
        textImage = StickerTextRender.image(model.texts, side: canvasSide, scale: displayScale)
    }

    private func addText() {
        guard model.texts.count < StickerTextRender.maxItems else { return }
        var item = StickerTextItem()
        item.y = [0.78, 0.22, 0.5][model.texts.count]
        model.texts.append(item)
        editingText = item.id
    }

    @ViewBuilder private var textEditor: some View {
        if let id = editingText, model.texts.contains(where: { $0.id == id }) {
            StickerTextEditorOverlay(
                item: Binding(get: { model.texts.first(where: { $0.id == id }) ?? StickerTextItem() },
                              set: { new in
                                  if let i = model.texts.firstIndex(where: { $0.id == id }) { model.texts[i] = new }
                              }),
                onDone: { finishEditing(id) },
                onDelete: {
                    model.texts.removeAll { $0.id == id }
                    editingText = nil
                })
        }
    }

    private func finishEditing(_ id: UUID) {
        editingText = nil
        guard let i = model.texts.firstIndex(where: { $0.id == id }) else { return }
        if model.texts[i].isBlank {
            model.texts.remove(at: i)
            return
        }
        guard canvasSide > 1 else { return }
        var it = model.texts[i]
        let c = StickerTextRender.clampedCentre(it, side: canvasSide)
        it.x = c.x
        it.y = c.y
        model.texts[i] = it
    }

    /// An invisible box over each text: tap = edit, hold = Edit / Delete, drag / pinch / turn.
    private func textHandle(_ item: StickerTextItem, side: CGFloat) -> some View {
        let b = StickerTextRender.box(item, side: side)
        return Color.clear
            .frame(width: max(44, b.width), height: max(44, b.height))
            .contentShape(Rectangle())
            .rotationEffect(.radians(item.rotation))
            .position(x: item.x * side, y: item.y * side)
            .onTapGesture { editingText = item.id }
            .onLongPressGesture(minimumDuration: 0.5) { textMenuFor = item.id }
            .simultaneousGesture(textGesture(item.id, side: side))
            .accessibilityElement()
            .accessibilityLabel(item.text)
            .accessibilityHint("Double tap to edit")
    }

    private func textGesture(_ id: UUID, side: CGFloat) -> some Gesture {
        let drag = DragGesture(minimumDistance: 2)
            .onChanged { v in
                guard let s0 = beginText(id), let i = model.texts.firstIndex(where: { $0.id == id }) else { return }
                textDragging = true
                var it = model.texts[i]
                var nx = s0.x + v.translation.width / side
                let ny = s0.y + v.translation.height / side
                // Centre snap with a tap of the phone.
                if abs(nx - 0.5) < 0.02 {
                    nx = 0.5
                    if !snapped {
                        snapped = true
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                } else {
                    snapped = false
                }
                it.x = nx
                it.y = ny
                let c = StickerTextRender.clampedCentre(it, side: side)
                it.x = c.x
                it.y = c.y
                model.texts[i] = it
            }
            .onEnded { _ in
                textDragging = false
                endText()
            }
        let pinch = MagnifyGesture()
            .onChanged { v in
                guard let s0 = beginText(id), let i = model.texts.firstIndex(where: { $0.id == id }) else { return }
                textPinching = true
                var it = model.texts[i]
                it.size = min(StickerTextRender.maxSize, max(StickerTextRender.minSize, s0.size * v.magnification))
                let c = StickerTextRender.clampedCentre(it, side: side)
                it.x = c.x
                it.y = c.y
                model.texts[i] = it
            }
            .onEnded { _ in
                textPinching = false
                endText()
            }
        let rotate = RotateGesture()
            .onChanged { v in
                guard let s0 = beginText(id), let i = model.texts.firstIndex(where: { $0.id == id }) else { return }
                textRotating = true
                model.texts[i].rotation = s0.rotation + v.rotation.radians
            }
            .onEnded { _ in
                textRotating = false
                endText()
            }
        return SimultaneousGesture(drag, SimultaneousGesture(pinch, rotate))
    }

    /// The item as it was when the first of its gestures began.
    private func beginText(_ id: UUID) -> StickerTextItem? {
        if let s = textStart, s.id == id { return s }
        textStart = model.texts.first(where: { $0.id == id })
        return textStart
    }

    private func endText() {
        guard !textDragging, !textPinching, !textRotating else { return }
        textStart = nil
        snapped = false
    }
}
