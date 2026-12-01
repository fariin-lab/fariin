import UIKit
import AVFoundation
import CoreMedia

// ⛔ ONE VIDEO STICKER PLAYING, THE CHEAP WAY — owner 2026-12-01 ("it plays, no lag"; vsticker SPEC D11,
// 7.1 StickerStreamLayer, 13.6).
//
// Not an AVPlayer per sticker (each one is a whole pipeline: item, looper, audio session checks,
// KVO). A video sticker is at most 3 s, 90 frames, ~300 KB, H.264 with no B-frames and a key frame
// at 0. So:
//   • `StickerClip`: the COMPRESSED samples of the file, read once into memory with AVAssetReader
//     (no decode), kept in a small LRU (`StickerClipStore`, 12 MB) so a sticker seen again starts at
//     once and two tiles of one sticker share it;
//   • `StickerStreamPlayer`: an AVSampleBufferDisplayLayer (hardware decode) with its own timebase,
//     fed retimed COPIES of those samples loop after loop (`CMSampleBufferCreateCopyWithNewTiming`
//     shares the data, copies only the timing). The loop point is seamless because the next loop's
//     first frame is already queued when the last one shows. Players are POOLED by the engine.
// The poster (frame 0 of the same file) sits UNDER the layer, so before the first decoded frame and
// after `stop()` the still is what shows: no blank, no black frame.

/// The compressed samples of one sticker MP4.
final class StickerClip: @unchecked Sendable {
    let samples: [CMSampleBuffer]
    /// Presentation time of each sample, from 0.
    let times: [CMTime]
    let frameDuration: CMTime
    let duration: CMTime
    let bytes: Int

    private init(samples: [CMSampleBuffer], times: [CMTime], frameDuration: CMTime, duration: CMTime, bytes: Int) {
        self.samples = samples; self.times = times; self.frameDuration = frameDuration
        self.duration = duration; self.bytes = bytes
    }

    /// Reads `url` (an MP4 already checked by StickerMediaCache). nil = not one video track, too
    /// many frames, too big, or unreadable: the caller keeps the poster.
    static func load(_ url: URL) async -> StickerClip? {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        guard size > 0, size <= 1_200_000 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), tracks.count == 1,
              let track = tracks.first else { return nil }
        if let natural = try? await track.load(.naturalSize),
           abs(natural.width) > 2048 || abs(natural.height) > 2048 { return nil }
        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)   // compressed, no decode
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var samples: [CMSampleBuffer] = []
        var bytes = 0
        while let sb = output.copyNextSampleBuffer() {
            guard CMSampleBufferGetNumSamples(sb) > 0 else { continue }
            samples.append(sb)
            bytes += CMSampleBufferGetTotalSampleSize(sb)
            if samples.count > 200 { reader.cancelReading(); return nil }
        }
        guard reader.status == .completed, !samples.isEmpty else { return nil }
        // DECODE ORDER IS FEED ORDER (deep check L3). The spec is no B-frames, so decode order and
        // presentation order are the same. A file that reorders frames (a private sticker another
        // encoder made with B-frames; the server never re-encodes those) would decode garbled if fed
        // in presentation order, and the retiming below has no decode times for it: such a file is
        // refused and the sticker stays its poster.
        for i in 1..<samples.count {
            let prev = CMSampleBufferGetPresentationTimeStamp(samples[i - 1])
            let cur = CMSampleBufferGetPresentationTimeStamp(samples[i])
            guard CMTimeCompare(prev, cur) < 0 else { return nil }
        }
        let first = CMSampleBufferGetPresentationTimeStamp(samples[0])
        var times: [CMTime] = []
        for sb in samples { times.append(CMTimeSubtract(CMSampleBufferGetPresentationTimeStamp(sb), first)) }
        var frame = CMSampleBufferGetDuration(samples[0])
        if !frame.isValid || frame.seconds <= 0 || frame.seconds > 0.2 {
            frame = CMTime(value: 1, timescale: VideoStickerSpec.fps)
        }
        let lastEnd = CMTimeAdd(times[times.count - 1], frame)
        guard lastEnd.seconds > 0, lastEnd.seconds <= 3.5 else { return nil }
        return StickerClip(samples: samples, times: times, frameDuration: frame, duration: lastEnd, bytes: bytes)
    }
}

/// The clips in memory, newest use last; 12 MB (SPEC 7.1). Off-main loads, one per file at a time.
final class StickerClipStore: @unchecked Sendable {
    static let shared = StickerClipStore()
    private init() {}

    private let lock = NSLock()
    private var clips: [URL: StickerClip] = [:]
    private var order: [URL] = []
    private var total = 0
    private var loading: [URL: Task<StickerClip?, Never>] = [:]
    private var bad: Set<URL> = []
    private static let budget = 12 * 1024 * 1024

    func cached(_ url: URL) -> StickerClip? {
        lock.withLock {
            guard let c = clips[url] else { return nil }
            order.removeAll { $0 == url }
            order.append(url)
            return c
        }
    }

    func clip(_ url: URL) async -> StickerClip? {
        if let c = cached(url) { return c }
        let task: Task<StickerClip?, Never>? = lock.withLock {
            if bad.contains(url) { return nil }
            if let t = loading[url] { return t }
            let t = Task<StickerClip?, Never>(priority: .userInitiated) { await StickerClip.load(url) }
            loading[url] = t
            return t
        }
        guard let task else { return nil }
        let c = await task.value
        lock.withLock {
            loading[url] = nil
            guard let c else { bad.insert(url); return }
            if clips[url] == nil {
                clips[url] = c
                order.append(url)
                total += c.bytes
                while total > Self.budget, order.count > 1 {
                    let old = order.removeFirst()
                    if let o = clips.removeValue(forKey: old) { total -= o.bytes }
                }
            }
        }
        return c
    }

    /// Memory warning / sign-out.
    func removeAll() {
        lock.withLock { clips = [:]; order = []; total = 0; bad = [] }
    }
}

/// One hardware-decoded sticker layer. Created and pooled by `VideoStickerEngine`; everything that
/// touches the feed runs on one shared serial queue.
final class StickerStreamPlayer: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()
    private static let feedQueue = DispatchQueue(label: "VideoSticker.feed", qos: .userInitiated)

    // Feed state: only on `feedQueue`.
    private var timebase: CMTimebase?
    private var clip: StickerClip?
    private var loops = true
    private var index = 0
    private var loopIndex: Int64 = 0
    private var running = false
    private var token = 0
    private var paused = false
    /// The layer's "ready for more" callback is armed. It must be DISARMED whenever the feed stops
    /// short while the layer is still ready (far enough ahead, paused, a play-once clip at its end):
    /// the layer calls a ready callback again and again while it stays ready, a busy loop that
    /// burns a core per sticker (perf check 2026-12-01).
    private var requesting = false
    /// A look-again is scheduled (far enough ahead).
    private var retryPending = false

    init() {
        layer.videoGravity = .resizeAspectFill
        layer.isOpaque = false
        layer.backgroundColor = UIColor.clear.cgColor
        var tb: CMTimebase?
        CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &tb)
        timebase = tb
        layer.controlTimebase = tb
    }

    /// Plays `clip` from frame 0. `loops` false = once, then back to the poster (Loop stickers off).
    func play(_ clip: StickerClip, loops: Bool) {
        Self.feedQueue.async { [self] in
            token += 1
            let myToken = token
            self.clip = clip
            self.loops = loops
            index = 0
            loopIndex = 0
            running = true
            paused = false
            retryPending = false
            disarm()
            layer.flush()
            if let tb = timebase {
                CMTimebaseSetRate(tb, rate: 0)
                CMTimebaseSetTime(tb, time: .zero)
            }
            // A few frames queued before the clock runs, so the first one shows on time.
            feed(limit: 4)
            if let tb = timebase { CMTimebaseSetRate(tb, rate: 1) }
            arm()
            if !loops {
                let after = clip.duration.seconds + 0.05
                Self.feedQueue.asyncAfter(deadline: .now() + after) { [weak self] in
                    guard let self, self.token == myToken, !self.loops else { return }
                    self.stopOnQueue()   // the poster under it is frame 0
                }
            }
        }
    }

    /// Holds the frame on screen (fling, a sheet over it).
    func pause() {
        Self.feedQueue.async { [self] in
            guard running, !paused, let tb = timebase else { return }
            paused = true
            CMTimebaseSetRate(tb, rate: 0)
            disarm()   // the clock is still: nothing to feed until resume
        }
    }

    func resume() {
        Self.feedQueue.async { [self] in
            guard running, paused, let tb = timebase else { return }
            paused = false
            CMTimebaseSetRate(tb, rate: 1)
            feed(limit: nil)
            if !retryPending { arm() }
        }
    }

    /// Stops and clears the picture (the poster under it shows). The layer can be reused.
    /// `then` runs on the feed queue once the picture is gone (the pool takes it back only then, so a
    /// tile never shows another sticker's last frame for a beat).
    func stop(then: (@Sendable () -> Void)? = nil) {
        Self.feedQueue.async { [self] in
            stopOnQueue()
            then?()
        }
    }

    private func stopOnQueue() {
        token += 1
        running = false
        paused = false
        retryPending = false
        clip = nil
        disarm()
        if let tb = timebase { CMTimebaseSetRate(tb, rate: 0) }
        layer.flushAndRemoveImage()
    }

    private func arm() {
        guard running, !paused, !requesting else { return }
        requesting = true
        let myToken = token
        layer.requestMediaDataWhenReady(on: Self.feedQueue) { [weak self] in
            guard let self else { return }
            guard self.token == myToken else { self.disarm(); return }
            self.feed(limit: nil)
        }
    }

    private func disarm() {
        guard requesting else { return }
        requesting = false
        layer.stopRequestingMediaData()
    }

    /// Queues retimed copies while the layer takes them, at most ~1.5 s ahead of the clock.
    /// Called from the ready callback: every early return while the layer is still ready disarms it.
    private func feed(limit: Int?) {
        guard running, !paused, let clip, let tb = timebase else { disarm(); return }
        if layer.status == .failed || layer.requiresFlushToResumeDecoding {
            // Decoder lost (background, media services reset): restart cleanly from frame 0 of the
            // current loop; the key frame at 0 makes that always decodable.
            layer.flush()
            index = 0
            let now = CMTimebaseGetTime(tb)
            loopIndex = clip.duration.seconds > 0 ? Int64(now.seconds / clip.duration.seconds) : 0
        }
        var queued = 0
        while layer.isReadyForMoreMediaData {
            if let limit, queued >= limit { return }
            if index >= clip.samples.count {
                guard loops else { disarm(); return }   // played once: the stop timer takes it down
                index = 0
                loopIndex += 1
            }
            let pts = CMTimeAdd(CMTimeMultiply(clip.duration, multiplier: Int32(truncatingIfNeeded: loopIndex)),
                                clip.times[index])
            let ahead = CMTimeSubtract(pts, CMTimebaseGetTime(tb)).seconds
            if ahead > 1.5 {
                // Far enough ahead: stop the ready callback and look again shortly (ONE timer, not
                // one per callback), then arm it again if that look filled the layer.
                disarm()
                guard !retryPending else { return }
                retryPending = true
                let myToken = token
                Self.feedQueue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    guard let self, self.token == myToken else { return }
                    self.retryPending = false
                    guard self.running, !self.paused else { return }
                    self.feed(limit: nil)
                    if !self.retryPending { self.arm() }
                }
                return
            }
            guard let copy = Self.retimed(clip.samples[index], pts: pts, duration: clip.frameDuration) else {
                index += 1
                continue
            }
            layer.enqueue(copy)
            index += 1
            queued += 1
        }
    }

    private static func retimed(_ sb: CMSampleBuffer, pts: CMTime, duration: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(allocator: kCFAllocatorDefault, sampleBuffer: sb,
                                                           sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                           sampleBufferOut: &out)
        return status == noErr ? out : nil
    }
}
