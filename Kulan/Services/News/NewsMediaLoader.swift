import Foundation
import UIKit
import ImageIO
import CryptoKit
import FirebaseAuth

/// Thumbnails and gallery images for News rows (newsfeed SPEC 6.1, 6.9): the signed URL while it is
/// fresh, else the app's own loader for `ref` (an "r2:" file through `mediaSign`, an https one as it
/// is); a memory cache, plus a disk cache keyed by ref under `News/<uid>/media/`. A copy-protected
/// channel (`noSaving`) never reaches the disk. Thumbnails always load; stage 1 loads nothing else.
/// (Batched `newsSign` for For you comes with stage 3.)
@MainActor final class NewsMediaLoader {
    static let shared = NewsMediaLoader()
    private init() {
        memory.countLimit = 300
        memory.totalCostLimit = 48 * 1024 * 1024
    }

    private let memory = NSCache<NSString, UIImage>()
    private var inFlight: [String: Task<UIImage?, Never>] = [:]
    /// Bumped by `reset()`: a load that began for the previous account is not kept.
    private var generation = 0

    /// The picture a row shows for `media` (its thumbnail; a photo's own file when it has none),
    /// drawn to fit `size` points. nil when there is nothing to show (a video without a poster) or the
    /// file cannot be had.
    func image(for media: NewsMedia, size: CGSize, cid: String, mid: String) async -> UIImage? {
        let ref: String? = media.thumbRef ?? (media.kind == .video ? nil : media.ref)
        guard let ref, !ref.isEmpty else { return nil }
        let direct: URL? = media.thumbRef != nil ? media.thumbUrl : (media.exp.map { $0 > NewsTime.nowMs() + 60_000 } == true ? media.url : nil)
        return await load(ref: ref, direct: direct, size: size, cid: cid, mid: mid)
    }

    /// A channel's photo (`photoRef`) for a row's avatar.
    func avatar(ref: String?, size: CGSize, cid: String) async -> UIImage? {
        guard let ref, !ref.isEmpty else { return nil }
        return await load(ref: ref, direct: nil, size: size, cid: cid, mid: nil)
    }

    /// Already in memory (for a first frame with no flash), nil otherwise.
    func cached(ref: String, size: CGSize) -> UIImage? {
        memory.object(forKey: key(ref, size) as NSString)
    }

    func reset() {
        generation &+= 1
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        memory.removeAllObjects()
    }

    private static var screenScale: CGFloat {
        let s = UITraitCollection.current.displayScale
        return s > 0 ? s : 3
    }

    private func key(_ ref: String, _ size: CGSize) -> String {
        let px = Int((max(size.width, size.height) * Self.screenScale).rounded(.up))
        return "\(ref)|\(max(px, 1))"
    }

    private func load(ref: String, direct: URL?, size: CGSize, cid: String, mid: String?) async -> UIImage? {
        let k = key(ref, size)
        if let hit = memory.object(forKey: k as NSString) { return hit }
        let direct = direct ?? NewsCoverLinks.fresh(ref)
        if let running = inFlight[k] { return await running.value }
        guard let uid = Auth.auth().currentUser?.uid else { return nil }
        let px = CGFloat(max(1, Int((max(size.width, size.height) * Self.screenScale).rounded(.up))))
        let toDisk = !NewsRestrictions.lookup(cid: cid).noSaving
        let dir = toDisk ? NewsFiles.folder(uid: uid, create: true)?.appendingPathComponent("media", isDirectory: true) : nil
        let gen = generation
        let task = Task.detached(priority: .utility) { () -> UIImage? in
            await Self.fetch(ref: ref, direct: direct, px: px, cid: cid, mid: mid, dir: dir)
        }
        inFlight[k] = task
        let img = await task.value
        if gen == generation { inFlight[k] = nil }
        guard gen == generation, Auth.auth().currentUser?.uid == uid else { return nil }
        if let img {
            let cost = Int(img.size.width * img.size.height * img.scale * img.scale * 4)
            memory.setObject(img, forKey: k as NSString, cost: cost)
        }
        return img
    }

    private nonisolated static func diskName(_ ref: String) -> String {
        SHA256.hash(data: Data(ref.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Off the main thread: the disk copy, else the bytes (signed link / app loader), stored and
    /// downsampled.
    private nonisolated static func fetch(ref: String, direct: URL?, px: CGFloat, cid: String, mid: String?,
                                          dir: URL?) async -> UIImage? {
        // One file per ref and size, holding the downsampled picture (not the original bytes).
        let file = dir?.appendingPathComponent(diskName("\(ref)|\(Int(px))"))
        if let file, let data = try? Data(contentsOf: file), let img = downsample(data, px: px) { return img }
        var bytes: Data? = nil
        if let direct, let answer = try? await MediaSession.shared.data(from: direct),
           let code = (answer.1 as? HTTPURLResponse)?.statusCode, (200..<300).contains(code), !answer.0.isEmpty {
            bytes = answer.0
        }
        if bytes == nil {
            let via: (cid: String, mid: String)? = mid.map { (cid: cid, mid: $0) }
            bytes = try? await MediaSession.fieldData(ref, via: via)
        }
        guard !Task.isCancelled, let bytes, let img = downsample(bytes, px: px) else { return nil }
        if let dir, let file, let small = encoded(img) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? small.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
        return img
    }

    /// The drawn picture as stored on disk: JPEG, or PNG when it has transparency (a round avatar).
    private nonisolated static func encoded(_ img: UIImage) -> Data? {
        guard let cg = img.cgImage else { return nil }
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return img.jpegData(compressionQuality: 0.85)
        default: return img.pngData()
        }
    }

    /// The picture drawn no larger than `px` on its long side (ImageIO, no full decode).
    nonisolated static func downsample(_ data: Data, px: CGFloat) -> UIImage? {
        let srcOpts = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let src = CGImageSourceCreateWithData(data as CFData, srcOpts) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, px),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}
