import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

// ⛔ VIDEO STICKERS ARE MADE HERE — owner 2026-12-01: "user picks a video, trims it, can add text,
// zoom in or out, set the area he wants, then creates it". A sibling of StoryVideoEncoder: the same
// reader -> one Core Image composition -> AVAssetWriter shape, and the same orientation test, so a
// portrait, rotated or front-camera (mirrored) clip comes out the way the editor showed it.
//
// The file is the sticker contract (SPEC D1): MP4, H.264 Main 3.1, 512 x 512, constant 30 fps, no
// audio, no B-frames, a key frame at 0 and at most every 30 frames, faststart, BT.709 SDR, no
// metadata. About 300 KB; over that it is made once more at a lower rate; over 400 KB it is refused.
//
// HDR: the composition is told BT.709, so AVFoundation tone-maps HLG / PQ / Dolby Vision to SDR
// BEFORE our handler sees the frame (StoryVideoEncoder does the same for stories). Writer colour
// tags alone would only label the pixels.

/// The part of the clip, the square (start and end differ for a zoom) and the text picture.
struct VideoStickerCut: @unchecked Sendable {
    var range: CMTimeRange
    /// In the clip's DISPLAY space (upright, mirrored as shown), pixels, origin top-left, square.
    var cropStart: CGRect
    var cropEnd: CGRect
    /// 512 x 512 with transparency, drawn over every frame. nil = no text.
    var overlay: CGImage?
}

/// Shared by the editor (what it shows) and the encoder (what it writes), so the two cannot drift.
enum StickerVideoGeometry {
    /// The upright size of a track in pixels (the composition transform applied, abs on both sides).
    static func displaySize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
        let d = natural.applying(transform)
        return CGSize(width: abs(d.width), height: abs(d.height))
    }

    /// Ease in and out (smoothstep), 0...1.
    static func eased(_ p: Double) -> Double {
        let x = min(1, max(0, p))
        return x * x * (3 - 2 * x)
    }

    static func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
        let k = CGFloat(t)
        return CGRect(x: a.minX + (b.minX - a.minX) * k, y: a.minY + (b.minY - a.minY) * k,
                      width: a.width + (b.width - a.width) * k, height: a.height + (b.height - a.height) * k)
    }

    /// The smallest square side the area may shrink to (zoomed all the way in). SPEC 7.2:
    /// `min(max(160, short / 6), short)`.
    static func minSide(_ display: CGSize) -> CGFloat {
        let short = min(display.width, display.height)
        return min(max(160, short / 6), short)
    }

    /// The whole short side, centred: zoomed all the way out, never black bars.
    static func fit(_ display: CGSize) -> CGRect {
        let s = min(display.width, display.height)
        return CGRect(x: (display.width - s) / 2, y: (display.height - s) / 2, width: s, height: s)
    }

    /// The square held inside the frame and between the zoom limits.
    static func clamp(_ r: CGRect, in display: CGSize) -> CGRect {
        let short = min(display.width, display.height)
        guard short > 0 else { return r }
        let s = min(short, max(minSide(display), r.width))
        let x = min(display.width - s, max(0, r.midX - s / 2))
        let y = min(display.height - s, max(0, r.midY - s / 2))
        return CGRect(x: x, y: y, width: s, height: s)
    }

    /// Past the limits a finger still moves the square a little (0.15), then it springs back.
    static func rubberBand(_ r: CGRect, in display: CGSize) -> CGRect {
        let hard = clamp(r, in: display)
        let k: CGFloat = 0.15
        let s = hard.width + (r.width - hard.width) * k
        let cx = hard.midX + (r.midX - hard.midX) * k
        let cy = hard.midY + (r.midY - hard.midY) * k
        return CGRect(x: cx - s / 2, y: cy - s / 2, width: s, height: s)
    }

    /// `r` zoomed into its own centre by `factor` (1.6 for Zoom In / Out), held to the limits.
    static func zoomed(_ r: CGRect, by factor: CGFloat, in display: CGSize) -> CGRect {
        let s = r.width / factor
        return clamp(CGRect(x: r.midX - s / 2, y: r.midY - s / 2, width: s, height: s), in: display)
    }
}

enum VideoStickerEncoder {

    enum Failure: Error {
        case noVideo, tooBig, cancelled, failed
    }

    struct Output {
        let mp4: URL          // a temp file; the maker reads it into the store, then removes it
        let bytes: Int
        let poster: Data      // 512 JPEG of frame 0 of the FINISHED file
        let posterImage: UIImage
        let thumb: Data       // 160 JPEG
        let mini: String?     // 24 px JPEG, base64
        let durMs: Int
    }

    /// One shared context for every sticker frame (Metal backed), sRGB working space.
    private static let ciContext: CIContext = {
        var opts: [CIContextOption: Any] = [.cacheIntermediates: false]
        if let srgb = CGColorSpace(name: CGColorSpace.sRGB) { opts[.workingColorSpace] = srgb }
        return CIContext(options: opts)
    }()

    static let averageBitRate = 650_000

    // MARK: Entry

    /// The finished sticker: the MP4 (re-made once at a lower rate when over the target), then
    /// poster, thumb and mini from its frame 0. Throws `Failure`; a cancelled task throws `.cancelled`.
    static func make(asset: AVAsset, cut: VideoStickerCut) async throws -> Output {
        var url = try await encode(asset: asset, cut: cut, bitRate: averageBitRate)
        var size = fileSize(url)
        if size > VideoStickerSpec.targetBytes {
            // SPEC 7.2 size gate: one more pass at 650 * 290 / actualKB kbps.
            let kb = Double(size) / 1024
            let rate = Int(Double(averageBitRate) * 290 / max(1, kb))
            let second: URL
            do {
                second = try await encode(asset: asset, cut: cut, bitRate: max(120_000, rate))
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw error
            }
            try? FileManager.default.removeItem(at: url)
            url = second
            size = fileSize(url)
        }
        guard size > 0, size <= VideoStickerSpec.maxBytes else {
            try? FileManager.default.removeItem(at: url)
            throw size > 0 ? Failure.tooBig : Failure.failed
        }
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: url)
            throw Failure.cancelled
        }
        guard let frame0 = await firstFrame(of: url) else {
            try? FileManager.default.removeItem(at: url)
            throw Failure.failed
        }
        let posterImage = UIImage(cgImage: frame0)
        guard let poster = jpeg(frame0, side: CGFloat(VideoStickerSpec.side), quality: 0.82,
                                maxBytes: VideoStickerSpec.maxPosterBytes),
              let thumb = jpeg(frame0, side: 160, quality: 0.8, maxBytes: VideoStickerSpec.maxThumbBytes) else {
            try? FileManager.default.removeItem(at: url)
            throw Failure.failed
        }
        let mini = jpeg(frame0, side: 24, quality: 0.6, maxBytes: nil)
            .map { $0.base64EncodedString() }
            .flatMap { $0.count <= VideoStickerSpec.maxMiniChars ? $0 : nil }
        let ms = Int((cut.range.duration.seconds * 1000).rounded())
        let durMs = min(VideoStickerSpec.maxDurMs, max(VideoStickerSpec.minDurMs, ms))
        return Output(mp4: url, bytes: size, poster: poster, posterImage: posterImage, thumb: thumb,
                      mini: mini, durMs: durMs)
    }

    // MARK: One pass

    private static func encode(asset: AVAsset, cut: VideoStickerCut, bitRate: Int) async throws -> URL {
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        guard let track = tracks.first,
              let natural = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { throw Failure.noVideo }
        let shown = StickerVideoGeometry.displaySize(natural: natural, transform: transform)
        guard shown.width > 1, shown.height > 1 else { throw Failure.noVideo }

        let side = CGFloat(VideoStickerSpec.side)
        let square = CGRect(x: 0, y: 0, width: side, height: side)
        let start = cut.range.start.seconds
        let length = max(0.001, cut.range.duration.seconds)
        let cropStart = cut.cropStart, cropEnd = cut.cropEnd
        let still = cropStart == cropEnd
        let overlay: CIImage? = cut.overlay.map { CIImage(cgImage: $0) }
        let backdrop = CIImage(color: .black).cropped(to: square)
        let context = ciContext

        let comp: AVMutableVideoComposition
        do {
            comp = try await AVMutableVideoComposition.videoComposition(with: asset) { request in
                var f = request.sourceImage
                // Some OS versions hand the frame over already rotated and some do not; the size
                // says which (StoryVideoEncoder's test, kept the same on purpose).
                let ext = f.extent.size
                let alreadyRotated = abs(ext.width - shown.width) < 2 && abs(ext.height - shown.height) < 2
                if !alreadyRotated { f = f.transformed(by: transform) }
                f = f.transformed(by: CGAffineTransform(translationX: -f.extent.minX, y: -f.extent.minY))
                let r: CGRect
                if still {
                    r = cropStart
                } else {
                    let p = (request.compositionTime.seconds - start) / length
                    r = StickerVideoGeometry.lerp(cropStart, cropEnd, StickerVideoGeometry.eased(p))
                }
                // Display space is top-left; Core Image is bottom-left.
                let ci = CGRect(x: r.minX, y: shown.height - r.maxY, width: r.width, height: r.height)
                f = f.cropped(to: ci)
                f = f.transformed(by: CGAffineTransform(translationX: -ci.minX, y: -ci.minY))
                let s = side / max(1, r.width)
                // A shrink goes through Lanczos (StoryVideoEncoder's reason: bilinear blurs on 2:1).
                if s < 0.999 {
                    let lz = CIFilter.lanczosScaleTransform()
                    lz.inputImage = f
                    lz.scale = Float(s)
                    lz.aspectRatio = 1
                    f = lz.outputImage ?? f.transformed(by: CGAffineTransform(scaleX: s, y: s))
                } else {
                    f = f.transformed(by: CGAffineTransform(scaleX: s, y: s))
                }
                var out = f.cropped(to: square).composited(over: backdrop)
                if let overlay { out = overlay.composited(over: out) }
                request.finish(with: out.cropped(to: square), context: context)
            }
        } catch {
            throw Failure.failed
        }
        comp.renderSize = CGSize(width: side, height: side)
        comp.frameDuration = CMTime(value: 1, timescale: VideoStickerSpec.fps)   // constant 30 fps
        comp.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        comp.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        comp.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vsticker-\(UUID().uuidString).mp4")
        let ok = await write(asset: asset, tracks: tracks, composition: comp, range: cut.range,
                                 bitRate: bitRate, to: url)
        guard ok else {
            try? FileManager.default.removeItem(at: url)
            throw Task.isCancelled ? Failure.cancelled : Failure.failed
        }
        return url
    }

    private static func write(asset: AVAsset, tracks: [AVAssetTrack], composition: AVVideoComposition,
                              range: CMTimeRange, bitRate: Int, to url: URL) async -> Bool {
        guard let reader = try? AVAssetReader(asset: asset),
              let writer = try? AVAssetWriter(outputURL: url, fileType: .mp4) else { return false }
        reader.timeRange = range
        writer.shouldOptimizeForNetworkUse = true   // faststart
        writer.metadata = []                         // no place, device or date

        let vOut = AVAssetReaderVideoCompositionOutput(videoTracks: tracks, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange])
        vOut.videoComposition = composition
        vOut.alwaysCopiesSampleData = false
        guard reader.canAdd(vOut) else { return false }
        reader.add(vOut)

        let side = VideoStickerSpec.side
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: side,
            AVVideoHeightKey: side,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ] as [String: Any],
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: bitRate,
                AVVideoExpectedSourceFrameRateKey: Int(VideoStickerSpec.fps),
                AVVideoMaxKeyFrameIntervalKey: Int(VideoStickerSpec.fps),
                AVVideoAllowFrameReorderingKey: false,          // no B-frames
                AVVideoProfileLevelKey: AVVideoProfileLevelH264Main31,
            ] as [String: Any],
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else { return false }
        let vIn = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        vIn.expectsMediaDataInRealTime = false
        guard writer.canAdd(vIn) else { return false }
        writer.add(vIn)

        guard writer.startWriting(), reader.startReading() else {
            reader.cancelReading(); writer.cancelWriting(); return false
        }
        writer.startSession(atSourceTime: range.start)

        final class ReaderBox: @unchecked Sendable {
            let reader: AVAssetReader
            init(_ r: AVAssetReader) { reader = r }
        }
        let box = ReaderBox(reader)
        await withTaskCancellationHandler {
            await Self.pump(vOut, into: vIn)
        } onCancel: {
            box.reader.cancelReading()   // the pump then reads nil and the status check fails
        }
        guard reader.status == .completed, !Task.isCancelled else {
            reader.cancelReading(); writer.cancelWriting(); return false
        }
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// Feeds the reader into the writer until the reader runs dry (StoryVideoEncoder's pump shape).
    private static func pump(_ output: AVAssetReaderOutput, into input: AVAssetWriterInput) async {
        final class Flag: @unchecked Sendable { var done = false }
        let queue = DispatchQueue(label: "vsticker.encode")
        let flag = Flag()
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            input.requestMediaDataWhenReady(on: queue) {
                guard !flag.done else { return }
                while input.isReadyForMoreMediaData {
                    guard let sample = output.copyNextSampleBuffer(), input.append(sample) else {
                        flag.done = true
                        input.markAsFinished()
                        cont.resume()
                        return
                    }
                }
            }
        }
    }

    // MARK: Pictures from the finished file

    /// Frame 0 of the written MP4 (not of the source): no colour or framing jump at the swap.
    private static func firstFrame(of url: URL) async -> CGImage? {
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = .zero
        return try? await gen.image(at: .zero).image
    }

    /// A square JPEG `side` px; the quality steps down until it fits `maxBytes`.
    private static func jpeg(_ image: CGImage, side: CGFloat, quality: CGFloat, maxBytes: Int?) -> Data? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: side, height: side)
        let img = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: image).draw(in: CGRect(origin: .zero, size: size))
        }
        var q = quality
        while true {
            guard let d = img.jpegData(compressionQuality: q) else { return nil }
            guard let maxBytes, d.count > maxBytes else { return d }
            if q <= 0.35 { return nil }
            q -= 0.1
        }
    }

    private static func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}
