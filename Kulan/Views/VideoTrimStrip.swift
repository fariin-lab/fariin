import SwiftUI
import UIKit

// THE video trimmer — the ONE shared implementation used by every editor (single video editor AND the
// multi/mixed media pager). Photos-style: filmstrip with a yellow selection frame + two draggable
// handles, dimmed outside, and a white playhead that tracks playback and can be dragged to scrub.
//
// Behavior contract (user-spec, fixed once HERE and inherited everywhere):
//   • Dragging a handle or the playhead NEVER auto-plays — the video stays paused until Play is tapped.
//   • Handle drags clamp the playhead into the new range (left → trimStart, right → trimEnd).
//   • The playhead is clamped INSIDE the yellow frame against the handles' DRAWN edges (it can never
//     overlap a grip, even at the very start/end where the grips are clamped to the strip bounds).
//   • The playhead's visual is a thin 3pt line; its touch target is a 32pt-wide invisible strip.
struct VideoTrimStrip: View {
    let duration: Double
    let thumbnails: [UIImage]
    @Binding var trimStart: Double
    @Binding var trimEnd: Double
    @Binding var playhead: Double
    @Binding var scrubTime: Double?     // non-nil while dragging → the player previews this frame
    @Binding var playing: Bool
    @Binding var draggingPlayhead: Bool // pass .constant(false) if the host doesn't need it

    var stripHeight: CGFloat = 40
    var handleW: CGFloat = 12
    var minDuration: Double = 0.5

    /// The finger's distance from the handle's value position at touch-down, per handle. The drag
    /// keeps it, so a touch off the handle's centre no longer jumps the handle under the finger.
    /// Keyed by the drag's start point: a new drag (or one after a cancelled drag, which never
    /// reaches onEnded) measures afresh.
    @State private var startGrab: (from: CGPoint, grab: CGFloat)?
    @State private var endGrab: (from: CGPoint, grab: CGFloat)?

    // Photos-app logic (user spec): the frame + handles are GREY while the video is untouched, and turn
    // YELLOW only once the user has actually cut something (moved a handle off the ends).
    private var isTrimmed: Bool { trimStart > 0.05 || trimEnd < duration - 0.05 }
    private var frameColor: Color { isTrimmed ? .yellow : Color(.systemGray) }

    var body: some View {
        GeometryReader { geo in
            let W = geo.size.width
            let dur = max(0.01, duration)
            let startX = CGFloat(trimStart / dur) * W
            let endX = CGFloat(trimEnd / dur) * W
            ZStack(alignment: .leading) {
                // Thumbnails + the dimmed end sections share ONE rounded clip so the strip's outer
                // corners (including the dimmed parts) are rounded, not square.
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        ForEach(thumbnails.indices, id: \.self) { i in
                            Image(uiImage: thumbnails[i]).resizable().scaledToFill()
                                .frame(width: W / CGFloat(max(1, thumbnails.count)), height: stripHeight).clipped()
                        }
                    }
                    .frame(width: W, height: stripHeight)
                    Rectangle().fill(.black.opacity(0.55)).frame(width: startX, height: stripHeight)
                    Rectangle().fill(.black.opacity(0.55)).frame(width: max(0, W - endX), height: stripHeight).offset(x: endX)
                }
                .frame(width: W, height: stripHeight)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                // Selection frame (rounded to match the handle caps): grey untouched → yellow once cut.
                RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(frameColor, lineWidth: 3)
                    .frame(width: max(0, endX - startX), height: stripHeight).offset(x: startX)
                    .animation(.easeInOut(duration: 0.2), value: isTrimmed)
                // PLAYHEAD scrubber, clamped INSIDE the yellow frame against the handles' DRAWN edges.
                let phX = CGFloat((min(max(playhead, trimStart), trimEnd)) / dur) * W
                if trimEnd > trimStart {
                    let leftHandleInner = max(0, startX - handleW / 2) + handleW + 3.5   // right edge of left grip
                    let rightHandleInner = min(W - handleW, endX - handleW / 2) - 3.5    // left edge of right grip
                    Capsule().fill(.white)
                        .frame(width: 3, height: stripHeight + 8)
                        .shadow(color: .black.opacity(0.4), radius: 1.5)
                        .frame(width: 32, height: stripHeight + 16)   // big invisible hit area
                        .contentShape(Rectangle())
                        .offset(x: min(max(leftHandleInner, phX), max(leftHandleInner, rightHandleInner)) - 16)
                        .gesture(playheadDrag(width: W))
                }
                // Rounded trim handles.
                trimHandle.offset(x: max(0, startX - handleW / 2))
                    .gesture(handleDrag(isStart: true, width: W))
                trimHandle.offset(x: min(W - handleW, endX - handleW / 2))
                    .gesture(handleDrag(isStart: false, width: W))
            }
            .coordinateSpace(name: "trim")
        }
        .frame(height: stripHeight)
    }

    // Fully-rounded grip (premium/native look) with a darker notch — grey untouched, yellow once cut.
    private var trimHandle: some View {
        RoundedRectangle(cornerRadius: handleW / 2, style: .continuous).fill(frameColor)
            .frame(width: handleW, height: stripHeight)
            .overlay(Capsule().fill(.black.opacity(0.55)).frame(width: 2.5, height: 18))
            .animation(.easeInOut(duration: 0.2), value: isTrimmed)
    }

    // Drag the playhead: seek-only; the video stays PAUSED on release.
    private func playheadDrag(width W: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("trim"))
            .onChanged { g in
                draggingPlayhead = true; playing = false
                let dur = max(0.01, duration)
                let t = Double(min(max(0, g.location.x), W) / W) * dur
                playhead = min(max(t, trimStart), trimEnd)
                scrubTime = playhead
            }
            .onEnded { _ in scrubTime = nil; draggingPlayhead = false }   // stays paused — no auto-play
    }

    // Drag a trim handle: adjusts only the range, previewing the boundary frame; stays paused on release.
    private func handleDrag(isStart: Bool, width W: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("trim"))
            .onChanged { g in
                playing = false
                let dur = max(0.01, duration)
                let valueX = CGFloat((isStart ? trimStart : trimEnd) / dur) * W
                let grab: CGFloat
                if let held = isStart ? startGrab : endGrab, held.from == g.startLocation {
                    grab = held.grab
                } else {
                    grab = g.startLocation.x - valueX
                    if isStart { startGrab = (g.startLocation, grab) } else { endGrab = (g.startLocation, grab) }
                }
                let t = Double(min(max(0, g.location.x - grab), W) / W) * dur
                // A clip SHORTER than the minimum pushed the start below 0 or the end past the video
                // (trimEnd - 0.5 on a 0.3s clip), and that range went to the export. The gap can never
                // be wider than the clip, and neither end can leave it.
                let gap = min(minDuration, dur)
                if isStart {
                    trimStart = max(0, min(t, trimEnd - gap)); scrubTime = trimStart
                    if playhead < trimStart { playhead = trimStart }   // playback position can't precede the start
                } else {
                    trimEnd = min(dur, max(t, trimStart + gap)); scrubTime = trimEnd
                    if playhead > trimEnd { playhead = trimEnd }       // ...or exceed the end
                }
            }
            .onEnded { _ in
                scrubTime = nil   // stays paused — no auto-play
                if isStart { startGrab = nil } else { endGrab = nil }
            }
    }
}
