import AVFoundation
import CoreGraphics
import Foundation
import Vision

// ⛔ SEARCH WORDS ARE MADE BY THE PHONE (owner 2026-12-01, SPEC 17.4). The maker has no "Words to
// find it" field any more. At create time the phone looks at the sticker itself, on this phone only
// (free, nothing is sent anywhere): Vision's image classifier on a few frames, and text recognition
// for any words drawn on it. The result is stored as the sticker's `keywords`, which are hidden from
// the user and sealed with the sticker key like before (R1), so a search like "laughing" or "cat"
// finds it among the user's own stickers.
//
// Never throws and never blocks a create: on any failure the list is simply shorter or empty.

enum StickerAutoTerms {
    /// A label counts only at this confidence or more (Vision's classifier scores 0...1).
    static let minConfidence: Float = 0.35
    /// Labels kept from the classifier (the rest of the slots go to words seen on the sticker).
    static let maxLabels = 6

    /// A video sticker: about 3 frames of the finished file (start, middle, near the end), plus the
    /// words the maker typed on it (`typed`), which are certain and go first.
    static func forVideo(_ url: URL, typed: [String] = []) async -> [String] {
        let frames = await videoFrames(url, count: 3)
        return await Task.detached(priority: .utility) { terms(frames, typed: typed) }.value
    }

    /// An image sticker: the picture itself.
    static func forImage(_ image: CGImage?) async -> [String] {
        guard let image else { return [] }
        return await Task.detached(priority: .utility) { terms([image], typed: []) }.value
    }

    // MARK: Work (off the main thread)

    static func terms(_ images: [CGImage], typed: [String]) -> [String] {
        var out: [String] = []
        func add(_ raw: String) {
            guard out.count < VideoStickerSpec.maxKeywords else { return }
            let w = clean(raw)
            guard (2...24).contains(w.count), !out.contains(w) else { return }
            out.append(w)
        }
        for t in typed { words(in: t).forEach(add) }
        for t in recognizedText(images) { words(in: t).forEach(add) }
        for l in labels(images).prefix(maxLabels) { add(l) }
        return out
    }

    /// Classifier labels over all frames, best score per label, best first. Vision names use
    /// underscores ("hot_dog"); they become spaces.
    static func labels(_ images: [CGImage]) -> [String] {
        var best: [String: Float] = [:]
        for image in images {
            let req = VNClassifyImageRequest()
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([req])) != nil, let obs = req.results else { continue }
            for o in obs where o.confidence >= minConfidence {
                let name = o.identifier.replacingOccurrences(of: "_", with: " ")
                best[name] = max(best[name] ?? 0, o.confidence)
            }
        }
        return best.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }.map(\.key)
    }

    /// Any words drawn on the sticker, the top candidate of each line.
    static func recognizedText(_ images: [CGImage]) -> [String] {
        var lines: [String] = []
        for image in images {
            let req = VNRecognizeTextRequest()
            req.recognitionLevel = .accurate
            req.usesLanguageCorrection = true
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            guard (try? handler.perform([req])) != nil, let obs = req.results else { continue }
            for o in obs {
                guard let c = o.topCandidates(1).first, c.confidence >= 0.4 else { continue }
                if !lines.contains(c.string) { lines.append(c.string) }
            }
        }
        return lines
    }

    // MARK: Words

    /// Lowercased, spaces collapsed, punctuation off the ends.
    static func clean(_ s: String) -> String {
        s.lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    /// The single words of a line of text (letters and digits only).
    static func words(in line: String) -> [String] {
        line.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    }

    // MARK: Frames

    private static func videoFrames(_ url: URL, count: Int) async -> [CGImage] {
        let asset = AVURLAsset(url: url)
        guard let length = try? await asset.load(.duration), length.seconds.isFinite, length.seconds > 0 else {
            return []
        }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 512, height: 512)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.1, preferredTimescale: 600)
        var out: [CGImage] = []
        let n = max(1, count)
        for i in 0..<n {
            // 0, the middle, 90 %: the last frame of a loop is often the same as the first.
            let share = n == 1 ? 0 : Double(i) / Double(n - 1) * 0.9
            let t = CMTime(seconds: length.seconds * share, preferredTimescale: 600)
            if let img = try? await gen.image(at: t).image { out.append(img) }
        }
        return out
    }
}
