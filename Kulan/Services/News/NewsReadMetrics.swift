import Foundation
import UIKit

/// Read metrics for the rows on screen (newsfeed SPEC 6.7). The list (L2) calls `visible` after every
/// scroll and list pass. A read runs while a post is in view (at least half of it, or half the
/// viewport for a taller post); it ends 300 ms after the post leaves (coming back within 300 ms
/// continues it), at 5 min, on a mode change, or when the screen stops (`stop`). Reads under 300 ms
/// are not sent. Active time counts only with input in the last 15 s: a scroll, a drag or a touch on
/// the list, the page coming on screen, or the app becoming active (`noteInput`). A list pass with no
/// finger on it (a load, a live change) is not input. Finished reads go into the `NewsEvents` outbox.
@MainActor final class NewsReadMetrics {
    static let shared = NewsReadMetrics()
    /// Shorter reads are not sent (ms).
    static let minMs: Double = 300
    /// A post out of view this long ends its read (s).
    static let leaveGrace: Double = 0.3
    /// Time counts as active only this long after the last input (s).
    static let activeWindow: Double = 15
    /// A read ends at this length (s).
    static let cap: Double = 300

    private struct Phase {
        let post: NewsPost
        let role: String
        let surface: NewsSurface
        let start: Double
        var lastTick: Double
        var timeMs: Double = 0
        var activeMs: Double = 0
        var heightPm: Int
        /// The part of the post seen so far, as fractions of its height from its top (0...1): the
        /// union over every frame, so a post taller than the screen read top to bottom counts whole.
        var seenTop: Double
        var seenBottom: Double
        var leftAt: Double?

        var seenPm: Int { Int((min(max(seenBottom - seenTop, 0), 1) * 1000).rounded()) }
    }

    private var phases: [String: Phase] = [:]
    private var lastInput: Double = 0
    private var mode: NewsDisplayMode?
    private var ticker: Task<Void, Never>?

    private init() {
        // Coming back to the app is input (the person is looking at the screen again).
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.noteInput() }
        }
    }

    /// In view, and the part seen in permille of the post's height (pure, tested).
    static func inView(frame: CGRect, viewport: CGRect) -> (inView: Bool, seenPm: Int, heightPm: Int) {
        guard frame.height > 0, viewport.height > 0 else { return (false, 0, 0) }
        let vis = max(0, min(frame.maxY, viewport.maxY) - max(frame.minY, viewport.minY))
        let isIn = vis > 0 && (vis >= frame.height * 0.5 - 0.5 || vis >= viewport.height * 0.5)
        let seen = Int((vis / frame.height * 1000).rounded())
        let height = Int((min(frame.height / viewport.height, 100) * 1000).rounded())
        return (isIn, min(max(seen, 0), 1000), height)
    }

    /// The visible part of the post as fractions of its height from its top; nil when none shows
    /// (pure, tested).
    static func seenSpan(frame: CGRect, viewport: CGRect) -> (top: Double, bottom: Double)? {
        guard frame.height > 0 else { return nil }
        let lo = max(frame.minY, viewport.minY), hi = min(frame.maxY, viewport.maxY)
        guard hi > lo else { return nil }
        let top = Double((lo - frame.minY) / frame.height), bottom = Double((hi - frame.minY) / frame.height)
        return (min(max(top, 0), 1), min(max(bottom, 0), 1))
    }

    func visible(rows: [NewsVisibleRow], viewport: CGRect, surface: NewsSurface, mode: NewsDisplayMode) {
        guard NewsFeature.isOn else { return }
        let now = CACurrentMediaTime()
        if let m = self.mode, m != mode { endAll(now) }
        self.mode = mode
        tick(now)
        var inViewIds = Set<String>()
        for row in rows {
            let v = NewsReadMetrics.inView(frame: row.frame, viewport: viewport)
            guard v.inView, let span = NewsReadMetrics.seenSpan(frame: row.frame, viewport: viewport) else { continue }
            let id = row.post.id
            if let p = phases[id], p.surface != surface || p.role != row.role { end(id, now) }
            inViewIds.insert(id)
            if var p = phases[id] {
                p.leftAt = nil
                p.seenTop = min(p.seenTop, span.top)
                p.seenBottom = max(p.seenBottom, span.bottom)
                p.heightPm = v.heightPm
                phases[id] = p
            } else {
                phases[id] = Phase(post: row.post, role: row.role, surface: surface, start: now, lastTick: now,
                                   heightPm: v.heightPm, seenTop: span.top, seenBottom: span.bottom, leftAt: nil)
            }
        }
        for (id, p) in phases where p.leftAt == nil && !inViewIds.contains(id) {
            phases[id]?.leftAt = now
        }
        runTicker()
    }

    /// Real input: a scroll or drag, a touch that did not scroll (a tap, a long press), the page
    /// appearing, the app becoming active. `visible` itself is not input.
    func noteInput() {
        lastInput = CACurrentMediaTime()
    }

    /// The screen stopped being active (News left, app in the background): every read ends now.
    func stop() {
        endAll(CACurrentMediaTime())
        mode = nil
    }

    /// The long-press card counts as a `whole` read of its post (SPEC 6.7 [m24]).
    func cardRead(_ post: NewsPost, surface: NewsSurface, durationMs: Int) {
        guard NewsFeature.isOn, Double(durationMs) >= NewsReadMetrics.minMs else { return }
        let ms = min(durationMs, Int(NewsReadMetrics.cap * 1000))
        NewsEvents.shared.addRead(NewsRead(cid: post.channel.cid, mid: post.pos.mid, timeMs: ms, activeMs: ms,
                                           heightPm: 1000, seenPm: 1000, role: "whole", surface: surface,
                                           recId: post.rec?.recId, rank: post.rec?.rank, t: NewsTime.nowMs()))
    }

    func reset() {
        ticker?.cancel()
        ticker = nil
        phases = [:]
        mode = nil
    }

    // MARK: Private

    private func tick(_ now: Double) {
        for id in Array(phases.keys) {
            guard var p = phases[id] else { continue }
            if let left = p.leftAt {
                if now - left >= NewsReadMetrics.leaveGrace { end(id, now) }
                continue
            }
            let dt = max(0, now - p.lastTick)
            p.timeMs += dt * 1000
            if now - lastInput <= NewsReadMetrics.activeWindow { p.activeMs += dt * 1000 }
            p.lastTick = now
            phases[id] = p
            if now - p.start >= NewsReadMetrics.cap { end(id, now) }
        }
    }

    private func end(_ id: String, _ now: Double) {
        guard let p = phases.removeValue(forKey: id) else { return }
        guard p.timeMs >= NewsReadMetrics.minMs else { return }
        let capMs = NewsReadMetrics.cap * 1000
        let time = Int(min(p.timeMs, capMs).rounded())
        let active = Int(min(p.activeMs, p.timeMs, capMs).rounded())
        NewsEvents.shared.addRead(NewsRead(cid: p.post.channel.cid, mid: p.post.pos.mid, timeMs: time,
                                           activeMs: active, heightPm: p.heightPm, seenPm: p.seenPm, role: p.role,
                                           surface: p.surface, recId: p.post.rec?.recId, rank: p.post.rec?.rank,
                                           t: NewsTime.nowMs()))
    }

    private func endAll(_ now: Double) {
        tick(now)
        for id in Array(phases.keys) { end(id, now) }
    }

    /// Ticks every 0.25 s while any read runs (so a still screen keeps counting and leavers end).
    private func runTicker() {
        guard ticker == nil, !phases.isEmpty else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self, !Task.isCancelled else { return }
                self.tick(CACurrentMediaTime())
                if self.phases.isEmpty {
                    self.ticker = nil
                    return
                }
            }
        }
    }
}
