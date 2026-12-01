import AVFoundation
import SwiftUI
import UIKit

// ⛔ SCREEN A: TRIM — owner 2026-12-01, his screenshot: the video full screen, a "3.0s selected"
// pill, a filmstrip with two handles, Confirm. A sticker is at most 3 seconds (SPEC D1), so the
// window is 0.5 to 3.0 s: dragging a handle past 3 s pushes the other one along, the middle slides
// the whole window. The first 3 seconds are already chosen, so one tap on Confirm is enough.
//
// Its own strip, not `VideoTrimStrip`: that one is shared by four editors (story, chat video,
// avatar, approval) with a different look and no maximum, and a change for stickers there would
// move all four. Nothing here touches them.

// MARK: - The looping player (one for the trim screen and the editor)

/// ONE `AVQueuePlayer` + `AVPlayerLooper` over the chosen part, muted. While a handle is dragged the
/// looper is put away and a plain item is scrubbed with exact seeks, only the newest pending seek
/// running; on release the looper is built again for the new range.
@MainActor
final class StickerLoopPlayer {
    let player = AVQueuePlayer()
    private let asset: AVAsset
    private var looper: AVPlayerLooper?
    private var scrubbing = false
    private var seeking = false
    private var pendingSeek: CMTime?

    init(asset: AVAsset) {
        self.asset = asset
        player.isMuted = true
        player.preventsDisplaySleepDuringVideoPlayback = false
    }

    /// Loops `range` from its start.
    func loop(_ range: CMTimeRange) {
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
        scrubbing = false
        pendingSeek = nil
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset), timeRange: range)
        player.play()
    }

    /// Loops the whole file (the finish sheet's preview of the made sticker).
    func loopWhole() {
        looper?.disableLooping()
        player.removeAllItems()
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
        player.play()
    }

    func beginScrub() {
        guard !scrubbing else { return }
        scrubbing = true
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
        player.insert(AVPlayerItem(asset: asset), after: nil)
    }

    /// Coalesced exact seek: while one runs, only the newest request waits.
    func scrub(to seconds: Double) {
        if !scrubbing { beginScrub() }
        let t = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        guard !seeking else { pendingSeek = t; return }
        seeking = true
        player.seek(to: t, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.seekFinished() } }
        }
    }

    private func seekFinished() {
        seeking = false
        guard scrubbing, let next = pendingSeek else { return }
        pendingSeek = nil
        scrub(to: next.seconds)
    }

    func pause() { player.pause() }
    func resume() { if !scrubbing { player.play() } }

    func stop() {
        looper?.disableLooping()
        looper = nil
        player.pause()
        player.removeAllItems()
    }
}

/// An `AVPlayerLayer` as a SwiftUI view. Two of these may show the same player (the editor's dimmed
/// frame and its square).
struct StickerPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect

    final class LayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> LayerView {
        let v = LayerView()
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        v.playerLayer.player = player
        v.playerLayer.videoGravity = gravity
        return v
    }

    func updateUIView(_ v: LayerView, context: Context) {
        if v.playerLayer.player !== player { v.playerLayer.player = player }
        if v.playerLayer.videoGravity != gravity { v.playerLayer.videoGravity = gravity }
    }
}

// MARK: - Filmstrip pictures

/// Pictures for the filmstrip, made off the main thread at the nearest key frame and kept by time
/// (0.1 s steps), so a strip that scrolls back asks for nothing twice.
@MainActor
final class StickerThumbCache: ObservableObject {
    @Published private(set) var images: [Int: UIImage] = [:]
    private let generator: AVAssetImageGenerator
    private var inFlight = Set<Int>()

    init(asset: AVAsset) {
        let g = AVAssetImageGenerator(asset: asset)
        g.appliesPreferredTrackTransform = true
        g.maximumSize = CGSize(width: 192, height: 192)
        generator = g
    }

    static func key(_ t: Double) -> Int { Int((t * 10).rounded()) }

    func image(at t: Double) -> UIImage? { images[Self.key(t)] }

    func request(_ times: [Double]) {
        // A very long clip zoomed and scrolled a lot. Each picture is up to 192 x 192 decoded (~150 KB):
        // 400 of them was a ~60 MB spike on top of the video decoder (perf check 2026-12-01); 120 is
        // ~18 MB, ten strips' worth.
        if images.count > 120 { images.removeAll() }
        for t in times {
            let k = Self.key(t)
            guard images[k] == nil, !inFlight.contains(k) else { continue }
            inFlight.insert(k)
            let gen = generator
            let time = CMTime(seconds: max(0, t), preferredTimescale: 600)
            Task.detached(priority: .userInitiated) { [weak self] in
                let cg = try? await gen.image(at: time).image
                await MainActor.run {
                    guard let self else { return }
                    self.inFlight.remove(k)
                    if let cg { self.images[k] = UIImage(cgImage: cg) }
                }
            }
        }
    }
}

// MARK: - The strip

struct StickerTrimStrip: View {
    let duration: Double
    @Binding var start: Double
    @Binding var end: Double
    @ObservedObject var thumbs: StickerThumbCache
    var onBegin: () -> Void
    var onScrub: (Double) -> Void
    var onEnd: () -> Void

    private let height: CGFloat = 56
    private let handleW: CGFloat = 14
    private let tiles = 12
    private var maxLen: Double { VideoStickerSpec.maxDuration }
    private var minLen: Double { min(VideoStickerSpec.minDuration, duration) }

    private enum Grab { case startHandle, endHandle, window, film }

    /// Seconds shown across the strip, and the first of them. A clip up to 60 s fits whole; a longer
    /// one is scaled so 3 s is at least 44 pt, and the film scrolls under a window kept centred.
    @State private var span: Double = 0
    @State private var viewStart: Double = 0
    @State private var grab: Grab?
    @State private var grabOffset: CGFloat = 0
    @State private var atDrag: (start: Double, end: Double, view: Double) = (0, 0, 0)
    @State private var spanAtPinch: Double?
    @State private var edges: Set<String> = []
    @State private var width: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let sx = x(start, w), ex = x(end, w)
            ZStack(alignment: .topLeading) {
                film(w)
                // Dimmed outside the window.
                Color.black.opacity(0.5)
                    .frame(width: max(0, sx), height: height)
                Color.black.opacity(0.5)
                    .frame(width: max(0, w - ex), height: height)
                    .offset(x: max(0, ex))
                // The window's frame.
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white, lineWidth: 2)
                    .frame(width: max(handleW * 2, ex - sx + handleW * 2), height: height)
                    .offset(x: sx - handleW)
                handle(left: true)
                    .offset(x: sx - handleW)
                    .accessibilityElement()
                    .accessibilityLabel("Start")
                    .accessibilityValue(String(format: "%.1f seconds", start))
                    .accessibilityAdjustableAction { dir in adjust(startHandle: true, up: dir == .increment) }
                handle(left: false)
                    .offset(x: ex)
                    .accessibilityElement()
                    .accessibilityLabel("End")
                    .accessibilityValue(String(format: "%.1f seconds", end))
                    .accessibilityAdjustableAction { dir in adjust(startHandle: false, up: dir == .increment) }
            }
            .frame(width: w, height: height)
            .contentShape(Rectangle())
            .gesture(drag(w))
            .simultaneousGesture(pinch, including: duration > 6 ? .all : .subviews)
            .onAppear { setUp(w) }
            .onChange(of: w) { _, nw in setUp(nw) }
        }
        .frame(height: height)
    }

    // MARK: Drawing

    private func x(_ t: Double, _ w: CGFloat) -> CGFloat {
        guard span > 0 else { return 0 }
        return CGFloat((t - viewStart) / span) * w
    }

    /// Tiles sit at fixed times (`k * step`), so a long clip's film scrolls instead of changing.
    private func film(_ w: CGFloat) -> some View {
        let step = max(0.001, span / Double(tiles))
        let first = max(0, Int(floor(viewStart / step)))
        let last = max(first, Int(ceil((viewStart + span) / step)))
        let tileW = w / CGFloat(tiles)
        return ZStack(alignment: .topLeading) {
            Color.white.opacity(0.08)
            ForEach(first..<last, id: \.self) { k in
                let t = min(duration, Double(k) * step + step / 2)
                Group {
                    if let img = thumbs.image(at: t) {
                        Image(uiImage: img).resizable().scaledToFill()
                    } else {
                        Color.white.opacity(0.12)   // still loading
                    }
                }
                .frame(width: tileW + 0.5, height: height)
                .clipped()
                .offset(x: x(Double(k) * step, w))
            }
        }
        .frame(width: w, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onAppear { requestTiles(first: first, last: last, step: step) }
        .onChange(of: first) { _, f in requestTiles(first: f, last: last, step: step) }
        .onChange(of: span) { _, _ in requestTiles(first: first, last: last, step: step) }
    }

    private func requestTiles(first: Int, last: Int, step: Double) {
        guard step > 0.001 else { return }
        // A screen's worth either side, so a scroll finds them ready.
        let lo = max(0, first - tiles), hi = last + tiles
        let times = (lo..<hi).map { min(duration, Double($0) * step + step / 2) }.filter { $0 <= duration }
        thumbs.request(times)
    }

    private func handle(left: Bool) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.white)
            .frame(width: handleW, height: height)
            .overlay(
                Path { p in
                    // Our own chevron, drawn: points outward on each side.
                    let cx: CGFloat = handleW / 2, cy = height / 2
                    let dx: CGFloat = 2.5, dy: CGFloat = 5
                    if left {
                        p.move(to: CGPoint(x: cx + dx, y: cy - dy))
                        p.addLine(to: CGPoint(x: cx - dx, y: cy))
                        p.addLine(to: CGPoint(x: cx + dx, y: cy + dy))
                    } else {
                        p.move(to: CGPoint(x: cx - dx, y: cy - dy))
                        p.addLine(to: CGPoint(x: cx + dx, y: cy))
                        p.addLine(to: CGPoint(x: cx - dx, y: cy + dy))
                    }
                }
                .stroke(Color.black, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            )
    }

    // MARK: Gestures

    private func setUp(_ w: CGFloat) {
        guard w > 0, duration > 0 else { return }
        width = w
        if duration <= 60 {
            span = duration
            viewStart = 0
        } else {
            span = min(duration, max(maxLen * 2, maxLen * Double(w) / 44))
            centre()
        }
    }

    private func centre() {
        let mid = (start + end) / 2
        viewStart = min(max(0, duration - span), max(0, mid - span / 2))
    }

    private func drag(_ w: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { g in
                if grab == nil { begin(g.startLocation, w) }
                move(g.translation.width, g.location.x, w)
            }
            .onEnded { _ in
                grab = nil
                if span < duration { withAnimation(.easeOut(duration: 0.25)) { centre() } }
                onEnd()
            }
    }

    private var pinch: some Gesture {
        MagnifyGesture()
            .onChanged { v in
                if spanAtPinch == nil { spanAtPinch = span }
                let lo = min(duration, max(maxLen * 1.5, 4))
                span = min(duration, max(lo, (spanAtPinch ?? span) / Double(v.magnification)))
                centre()
            }
            .onEnded { _ in spanAtPinch = nil }
    }

    private func begin(_ p: CGPoint, _ w: CGFloat) {
        let sx = x(start, w), ex = x(end, w)
        let reach: CGFloat = 22
        if abs(p.x - (sx - handleW / 2)) <= reach, p.x < (sx + ex) / 2 {
            grab = .startHandle
            grabOffset = p.x - sx
        } else if abs(p.x - (ex + handleW / 2)) <= reach {
            grab = .endHandle
            grabOffset = p.x - ex
        } else if p.x > sx, p.x < ex, span >= duration {
            grab = .window
        } else if span < duration {
            grab = .film
        } else {
            grab = .window
        }
        atDrag = (start, end, viewStart)
        onBegin()
    }

    private func move(_ dx: CGFloat, _ px: CGFloat, _ w: CGFloat) {
        guard let grab, w > 0, span > 0 else { return }
        let len = atDrag.end - atDrag.start
        switch grab {
        case .startHandle:
            let t = viewStart + Double((px - grabOffset) / w) * span
            let s = min(max(0, t), end - minLen)
            var e = end
            if e - s > maxLen { e = s + maxLen }   // pushes the end along
            start = s
            end = min(duration, e)
            onScrub(start)
        case .endHandle:
            let t = viewStart + Double((px - grabOffset) / w) * span
            let e = max(min(duration, t), start + minLen)
            var s = start
            if e - s > maxLen { s = e - maxLen }   // pulls the start along
            end = e
            start = max(0, s)
            onScrub(end)
        case .window:
            let delta = Double(dx / w) * span
            let s = min(max(0, atDrag.start + delta), duration - len)
            start = s
            end = s + len
            onScrub(start)
        case .film:
            // The film moves under the window: dragging left shows later seconds.
            let delta = -Double(dx / w) * span
            let v = min(max(0, atDrag.view + delta), max(0, duration - span))
            let moved = v - atDrag.view
            viewStart = v
            let s = min(max(0, atDrag.start + moved), duration - len)
            start = s
            end = s + len
            onScrub(start)
        }
        tick()
    }

    /// A light tick at 3.0 s, at 0.5 s and at either end of the clip, once each time it is reached.
    private func tick() {
        var now = Set<String>()
        let len = end - start
        if len >= maxLen - 0.001 { now.insert("max") }
        if len <= minLen + 0.001 { now.insert("min") }
        if start <= 0.001 { now.insert("head") }
        if end >= duration - 0.001 { now.insert("tail") }
        if !now.subtracting(edges).isEmpty { UISelectionFeedbackGenerator().selectionChanged() }
        edges = now
    }

    /// VoiceOver: 0.1 s steps.
    private func adjust(startHandle: Bool, up: Bool) {
        let d = up ? 0.1 : -0.1
        if startHandle {
            start = min(max(0, start + d), end - minLen)
            if end - start > maxLen { end = start + maxLen }
        } else {
            end = max(min(duration, end + d), start + minLen)
            if end - start > maxLen { start = end - maxLen }
        }
        onEnd()
    }
}

// MARK: - Screen A

struct StickerTrimView: View {
    @ObservedObject var model: StickerVideoMakerModel
    /// X: back to the picker on the first visit, back to the editor (trim undone) after.
    let onClose: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CloseXButton(diameter: 44) { onClose() }
                    .accessibilityLabel("Close")
                Spacer()
                Button { onConfirm() } label: {
                    Text("Confirm")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .frame(height: 36)
                        .liquidGlass(Capsule(), interactive: true)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .frame(height: 52)

            StickerPlayerLayerView(player: model.player.player, gravity: .resizeAspect)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.vertical, 12)

            Text(String(format: "%.1fs selected", model.trimEnd - model.trimStart))
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .liquidGlass(Capsule())
                .padding(.bottom, 12)

            StickerTrimStrip(duration: model.source.duration,
                             start: $model.trimStart, end: $model.trimEnd,
                             thumbs: model.thumbs,
                             onBegin: { model.player.beginScrub() },
                             onScrub: { model.player.scrub(to: $0) },
                             onEnd: { model.player.loop(model.trimRange) })
                .padding(.horizontal, 16)
                .padding(.bottom, 20)
        }
        .background(Color.black.ignoresSafeArea())
        .onAppear { model.player.loop(model.trimRange) }
    }
}
