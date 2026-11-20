import SwiftUI
import UIKit
import AVFoundation

/// FARIIN PLUS `animatedAvatar`: CHOOSE THE PART OF THE VIDEO THAT BECOMES THE PICTURE
/// (owner 2026-11-20: "it just sets it with a centre crop, I want to choose the area").
///
/// After a video is picked in Edit Profile > Edit Photo > Choose Video, this full-screen page shows it
/// inside a circle, dimmed outside. Drag to move it and pinch to zoom; the picture always covers the
/// circle (zoom 1 = the short side just fills it). The strip at the bottom picks the time window, at
/// most `AvatarVideo.maxSeconds`, and the preview loops that window, muted.
///
/// Done hands back the window (source seconds) and the circle's square as fractions of the picture as
/// it is shown, rotation applied. `AvatarVideoMaker.make` cuts exactly that on the phone; the server
/// stores the finished clip as it arrives.
///
/// No cover-frame choice: the still is always the clip's first frame, which is the start handle.
struct AvatarVideoEditor: View {
    let url: URL
    var onDone: (CMTimeRange, CGRect) -> Void
    var onCancel: () -> Void

    @State private var playback = AvatarEditorPlayback()

    // The source, once read.
    @State private var duration: Double = 0
    /// The picture as it is shown (rotation applied), in pixels.
    @State private var shown: CGSize = .zero
    @State private var thumbnails: [UIImage] = []
    @State private var failed = false

    // Time window.
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double = 0
    @State private var scrubTime: Double?
    @State private var playing = true
    @State private var draggingPlayhead = false

    // Framing. `zoom` 1...maxZoom over the size that just fills the circle; `center` is the point of
    // the picture (fractions 0...1) under the middle of the circle.
    @State private var zoom: CGFloat = 1
    @State private var center = CGPoint(x: 0.5, y: 0.5)
    @GestureState private var pinch: CGFloat = 1
    @GestureState private var drag: CGSize = .zero

    private static let maxZoom: CGFloat = 4
    private static let minLength: Double = 0.5

    private var ready: Bool { duration > 0 && shown.width > 0 && shown.height > 0 }
    private var canFinish: Bool { ready && trimEnd - trimStart >= Self.minLength - 0.001 }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                GeometryReader { geo in
                    canvas(size: geo.size)
                }
                .clipped()
                bottomBar
            }
        }
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .task { await load() }
        .onDisappear { playback.tearDown() }
        .onChange(of: trimStart) { _, s in
            // The window is never longer than the limit: the other handle follows.
            if trimEnd - s > AvatarVideo.maxSeconds + 0.001 { trimEnd = min(duration, s + AvatarVideo.maxSeconds) }
            playback.loop(start: s, end: trimEnd)
        }
        .onChange(of: trimEnd) { _, e in
            if e - trimStart > AvatarVideo.maxSeconds + 0.001 { trimStart = max(0, e - AvatarVideo.maxSeconds) }
            playback.loop(start: trimStart, end: e)
        }
        .onChange(of: scrubTime) { _, t in
            if let t {
                playback.pause()
                playback.seek(t, precise: false)
            } else {
                // A handle or the playhead was let go: the exact frame, then play on. `play` starts
                // the window over when the picture sits on its end (the end handle was moved).
                playback.seek(playback.playhead, precise: true)
                if playing { playback.play() } else { playing = true }
            }
        }
        .onChange(of: playing) { _, on in
            if on { playback.play() } else { playback.pause() }
        }
    }

    // MARK: Bars

    private var topBar: some View {
        HStack {
            CloseXButton(diameter: 44) {
                playback.tearDown()
                onCancel()
            }
            .accessibilityLabel("Cancel")
            Spacer()
            Button("Done") { finish() }
                .fontWeight(.semibold)
                .buttonStyle(.glassProminent)
                .tint(Color.fariinAction)
                .foregroundStyle(Color.onFariinAction)
                .disabled(!canFinish)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .frame(height: 60)
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if ready {
                AvatarTrimStripHost(playback: playback, duration: duration, thumbnails: thumbnails,
                                    trimStart: $trimStart, trimEnd: $trimEnd, scrubTime: $scrubTime,
                                    playing: $playing, draggingPlayhead: $draggingPlayhead)
                    .padding(.horizontal, 16)
                Text(Self.lengthLabel(trimEnd - trimStart))
                    .font(.footnote.monospacedDigit().weight(.medium))
                    .foregroundStyle(.white.opacity(0.75))
            } else if failed {
                Text("This video can\u{2019}t be used. Try another one.")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.8))
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(height: 96)
        .padding(.bottom, 12)
    }

    private static func lengthLabel(_ seconds: Double) -> String {
        let s = max(0, seconds)
        return String(format: "%.1f s", s)
    }

    // MARK: Canvas

    /// The picture's size on screen and the clamped centre, for a zoom and a wanted centre.
    private func placement(diameter d: CGFloat, zoom z: CGFloat, center c: CGPoint)
        -> (size: CGSize, center: CGPoint) {
        let short = min(shown.width, shown.height)
        guard short > 0, d > 0 else { return (.zero, CGPoint(x: 0.5, y: 0.5)) }
        let scale = d / short * z
        let size = CGSize(width: shown.width * scale, height: shown.height * scale)
        // Half the circle as a fraction of the picture, per axis: the centre may not come nearer an
        // edge than that, so the circle is always covered.
        let hw = min(0.5, d / size.width / 2)
        let hh = min(0.5, d / size.height / 2)
        let cx = min(max(c.x, hw), 1 - hw)
        let cy = min(max(c.y, hh), 1 - hh)
        return (size, CGPoint(x: cx, y: cy))
    }

    private func clampZoom(_ z: CGFloat) -> CGFloat { min(max(z, 1), Self.maxZoom) }

    /// The wanted centre after a drag of `t` points over a picture `size` big.
    private func dragged(_ c: CGPoint, by t: CGSize, size: CGSize) -> CGPoint {
        guard size.width > 0, size.height > 0 else { return c }
        return CGPoint(x: c.x - t.width / size.width, y: c.y - t.height / size.height)
    }

    @ViewBuilder
    private func canvas(size: CGSize) -> some View {
        let d = max(0, min(size.width, size.height) - 32)
        let liveZoom = clampZoom(zoom * pinch)
        let base = placement(diameter: d, zoom: liveZoom, center: center)
        let live = placement(diameter: d, zoom: liveZoom, center: dragged(center, by: drag, size: base.size))
        let mid = CGPoint(x: size.width / 2, y: size.height / 2)
        let circleRect = CGRect(x: mid.x - d / 2, y: mid.y - d / 2, width: d, height: d)

        ZStack {
            if ready {
                AvatarEditorPlayerLayer(player: playback.player)
                    .frame(width: live.size.width, height: live.size.height)
                    .position(x: mid.x + (0.5 - live.center.x) * live.size.width,
                              y: mid.y + (0.5 - live.center.y) * live.size.height)
                    .allowsHitTesting(false)
            }
            // Dimmed outside the circle, with a thin ring on its edge.
            Path { p in
                p.addRect(CGRect(origin: .zero, size: size))
                p.addEllipse(in: circleRect)
            }
            .fill(Color.black.opacity(0.6), style: FillStyle(eoFill: true))
            .allowsHitTesting(false)
            Circle()
                .stroke(Color.white.opacity(0.55), lineWidth: 1)
                .frame(width: d, height: d)
                .position(mid)
                .allowsHitTesting(false)
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(framingGesture(diameter: d))
        .onTapGesture { if ready { playing.toggle() } }
        .accessibilityElement()
        .accessibilityLabel("Video framing. Drag to move, pinch to zoom.")
    }

    private func framingGesture(diameter d: CGFloat) -> some Gesture {
        let magnify = MagnifyGesture()
            .updating($pinch) { v, state, _ in state = v.magnification }
            .onEnded { v in
                let z = clampZoom(zoom * v.magnification)
                zoom = z
                center = placement(diameter: d, zoom: z, center: center).center
            }
        let pan = DragGesture(minimumDistance: 1)
            .updating($drag) { v, state, _ in state = v.translation }
            .onEnded { v in
                let z = clampZoom(zoom * pinch)
                let size = placement(diameter: d, zoom: z, center: center).size
                center = placement(diameter: d, zoom: z, center: dragged(center, by: v.translation, size: size)).center
            }
        return SimultaneousGesture(magnify, pan)
    }

    // MARK: Loading and finishing

    private func load() async {
        let asset = AVURLAsset(url: url)
        do {
            guard let track = try await asset.loadTracks(withMediaType: .video).first else { failed = true; return }
            let (natural, transform) = try await track.load(.naturalSize, .preferredTransform)
            let total = try await asset.load(.duration).seconds
            let rect = CGRect(origin: .zero, size: natural).applying(transform)
            guard total.isFinite, total > 0, abs(rect.width) > 0, abs(rect.height) > 0 else { failed = true; return }
            shown = CGSize(width: abs(rect.width), height: abs(rect.height))
            duration = total
            trimStart = 0
            trimEnd = min(total, AvatarVideo.maxSeconds)
            playback.start(url: url, loopStart: trimStart, loopEnd: trimEnd)
        } catch {
            debugLog("avatar editor load failed:", error)
            failed = true
            return
        }
        // The strip's frames, filled in as they come.
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 160, height: 160)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let count = 10
        var frames: [UIImage] = []
        for i in 0..<count {
            if Task.isCancelled { return }
            let t = CMTime(seconds: duration * (Double(i) + 0.5) / Double(count), preferredTimescale: 600)
            if let got = try? await gen.image(at: t) {
                frames.append(UIImage(cgImage: got.image))
                thumbnails = frames
            }
        }
    }

    private func finish() {
        guard canFinish else { return }
        // The committed framing (no finger is down when Done can be pressed).
        let short = min(shown.width, shown.height)
        let scale = short > 0 ? 1 / zoom : 1
        // The circle's side as a fraction of each axis at this zoom.
        let side = short * scale
        let w = min(1, side / shown.width)
        let h = min(1, side / shown.height)
        let cx = min(max(center.x, w / 2), 1 - w / 2)
        let cy = min(max(center.y, h / 2), 1 - h / 2)
        let crop = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h)
        let range = CMTimeRange(start: CMTime(seconds: trimStart, preferredTimescale: 600),
                                end: CMTime(seconds: trimEnd, preferredTimescale: 600))
        playback.tearDown()
        onDone(range, crop)
    }
}

// MARK: - Playback

/// The looping, muted preview. Only `playhead` is observed, and only the strip reads it, so the
/// 20-a-second time updates never redraw the canvas.
@Observable
final class AvatarEditorPlayback {
    var playhead: Double = 0

    /// Observed: the canvas shows the picture once it exists.
    private(set) var player: AVPlayer?
    @ObservationIgnored private var token: Any?
    @ObservationIgnored private var loopStart: Double = 0
    @ObservationIgnored private var loopEnd: Double = 0
    @ObservationIgnored private var wantsPlay = true

    func start(url: URL, loopStart s: Double, loopEnd e: Double) {
        tearDown()
        let p = AVPlayer(playerItem: AVPlayerItem(url: url))
        p.isMuted = true
        p.actionAtItemEnd = .pause
        p.preventsDisplaySleepDuringVideoPlayback = false
        p.allowsExternalPlayback = false
        player = p
        loopStart = s
        loopEnd = e
        wantsPlay = true
        token = p.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.05, preferredTimescale: 600),
                                          queue: .main) { [weak self] t in
            guard let self, let p = self.player else { return }
            let now = t.seconds
            guard now.isFinite else { return }
            self.playhead = now
            // The end of the window (or of the file): back to its start.
            if self.wantsPlay, now >= self.loopEnd - 0.03 {
                p.seek(to: CMTime(seconds: self.loopStart, preferredTimescale: 600),
                       toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                    guard let self, self.wantsPlay else { return }
                    self.player?.play()
                }
            }
        }
        p.play()
    }

    func loop(start s: Double, end e: Double) {
        loopStart = s
        loopEnd = e
    }

    func play() {
        wantsPlay = true
        guard let p = player else { return }
        let now = p.currentTime().seconds
        if !now.isFinite || now < loopStart || now >= loopEnd - 0.03 {
            p.seek(to: CMTime(seconds: loopStart, preferredTimescale: 600),
                   toleranceBefore: .zero, toleranceAfter: .zero)
        }
        p.play()
    }

    func pause() {
        wantsPlay = false
        player?.pause()
    }

    func seek(_ seconds: Double, precise: Bool) {
        let tol = precise ? CMTime.zero : CMTime(seconds: 0.1, preferredTimescale: 600)
        player?.seek(to: CMTime(seconds: seconds, preferredTimescale: 600),
                     toleranceBefore: tol, toleranceAfter: tol)
        playhead = seconds
    }

    func tearDown() {
        if let token, let player { player.removeTimeObserver(token) }
        token = nil
        player?.pause()
        player = nil
    }

    deinit {
        if let token, let player { player.removeTimeObserver(token) }
    }
}

/// The strip in its own view, so the playhead's updates redraw only the strip.
private struct AvatarTrimStripHost: View {
    @Bindable var playback: AvatarEditorPlayback
    let duration: Double
    let thumbnails: [UIImage]
    @Binding var trimStart: Double
    @Binding var trimEnd: Double
    @Binding var scrubTime: Double?
    @Binding var playing: Bool
    @Binding var draggingPlayhead: Bool

    var body: some View {
        VideoTrimStrip(duration: duration, thumbnails: thumbnails,
                       trimStart: $trimStart, trimEnd: $trimEnd,
                       playhead: $playback.playhead, scrubTime: $scrubTime,
                       playing: $playing, draggingPlayhead: $draggingPlayhead,
                       stripHeight: 48)
    }
}

/// The player's picture, drawn to fill exactly the frame it is given (the frame has the video's own
/// shape, so nothing is cut here; the framing is the frame's size and place).
private struct AvatarEditorPlayerLayer: UIViewRepresentable {
    let player: AVPlayer?

    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        v.backgroundColor = .clear
        v.isUserInteractionEnabled = false
        v.playerLayer.videoGravity = .resizeAspectFill
        v.playerLayer.player = player
        return v
    }

    func updateUIView(_ view: PlayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
    }
}
