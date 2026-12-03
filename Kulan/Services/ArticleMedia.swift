import Foundation
import UIKit
import ImageIO

// ARTICLE PICTURES (SPEC.md 4.3.6, 3.6, R9, R14).
//
// Prepare: ImageIO decodes straight to at most 2,048 px on the long side with the orientation applied,
// then re-encodes as JPEG q 0.8 (PNG only when the picture really has see-through parts). Re-encoding
// from pixels drops EXIF, GPS and the owner's camera data. A 4x3 blurhash and the average tint are made
// from a tiny copy. A GIF gives its first frame.
//
// Upload: the server issues every file name (`articleMediaSlot`), bound to the admin it was issued to.
//   • Body pictures ALWAYS go to R2, through `mediaSign put` called DIRECTLY (`R2Media.upload`), never
//     through `R2Media.takes`: their reads must pass the draft-privacy check in `mediaSign get` (R9).
//   • The cover goes through the SAME backend switch a channel photo uses (`ChatService.uploadEncrypted`
//     -> `R2Media.takes`), so every build that draws today's channel photos draws the card's cover.
// Channels are plain (not end-to-end), so the bytes go up as they are (`EncMeta.plain`).
//
// Display: bytes from the disk cache or the network (r2: through a signed link), decoded with ImageIO
// at the size they are drawn; the 12 newest decoded pictures stay in memory.

struct ArticlePreparedPicture {
    /// The bytes to upload (JPEG, or PNG with real transparency).
    let data: Data
    let width: Int
    let height: Int
    let blurhash: String?
    /// "#RRGGBB" average colour (placeholder, cover `tint`).
    let tint: String?
    let isPNG: Bool
    /// The source had more than one frame (a GIF): only the first is used (toast in the editor).
    let firstFrameOnly: Bool
    /// A small decoded copy for the editor's at-once preview.
    let preview: UIImage?
}

enum ArticleMediaError: LocalizedError {
    case unreadable
    case tooBig
    var errorDescription: String? {
        switch self {
        case .unreadable: return "That picture could not be read."
        case .tooBig: return "That picture is too big."
        }
    }
}

final class ArticleMedia {
    static let shared = ArticleMedia()

    /// Long side of an uploaded picture, cover included. 2,048 (was 2,560, owner 2026-12-03 "upload is
    /// taking more time"): ~40% fewer bytes to send, still sharper than any phone screen draws a body
    /// picture (a Pro Max column is 1,290 px) and fine for the zoomed viewer.
    static let maxPixel = 2_048
    static let jpegQuality: CGFloat = 0.8

    private let memory: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 12
        // By bytes too: twelve tall pictures at a Pro Max's width are ~90 MB of bitmaps.
        c.totalCostLimit = 48 * 1024 * 1024
        return c
    }()
    private let gate = ArticleUploadGate(limit: 3)

    private init() {
        // A memory warning while a long article is open drops the decoded pictures; cells on screen
        // keep theirs, and the rest decode again from the disk cache when scrolled back.
        NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                               object: nil, queue: nil) { [weak self] _ in
            self?.clearMemory()
            ArticleLayoutCache.shared.clear()
        }
    }

    private static func cost(_ img: UIImage) -> Int {
        guard let cg = img.cgImage else { return 0 }
        return cg.bytesPerRow * cg.height
    }

    // MARK: - Prepare (call off the main thread)

    static func prepare(_ source: Data, maxPixel: Int = ArticleMedia.maxPixel) throws -> ArticlePreparedPicture {
        guard let src = CGImageSourceCreateWithData(source as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(src) > 0 else { throw ArticleMediaError.unreadable }
        let frames = CGImageSourceGetCount(src)
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
            throw ArticleMediaError.unreadable
        }
        let alpha = hasRealAlpha(cg)
        var data = encode(cg, png: alpha, quality: jpegQuality)
        var isPNG = alpha && data != nil
        // Over the per-picture cap (a huge PNG): JPEG instead, then lower quality.
        if let d = data, d.count > ArticleLimits.imgBytesMax {
            data = encode(cg, png: false, quality: jpegQuality)
            isPNG = false
        }
        for q in [0.7, 0.6, 0.5] as [CGFloat] {
            guard let d = data, d.count > ArticleLimits.imgBytesMax else { break }
            data = encode(cg, png: false, quality: q)
        }
        guard let out = data else { throw ArticleMediaError.unreadable }
        guard out.count <= ArticleLimits.imgBytesMax else { throw ArticleMediaError.tooBig }
        let small = scaled(cg, maxSide: 32)
        let blurhash = small.flatMap { BlurHash.encode(UIImage(cgImage: $0), componentsX: 4, componentsY: 3) }
        let tint = averageTint(cg)
        // The server requires cover.bh, so a picture whose own hash failed gets a flat one in its tint.
        let validHash = blurhash.flatMap { ArticleCoding.blurhash($0) } ?? flatBlurhash(tint: tint)
        let preview = scaled(cg, maxSide: 1_024).map { UIImage(cgImage: $0) }
        return ArticlePreparedPicture(data: out, width: cg.width, height: cg.height, blurhash: validHash,
                                      tint: tint, isPNG: isPNG, firstFrameOnly: frames > 1, preview: preview)
    }

    /// A valid 4x3 BlurHash of one flat colour ("#RRGGBB", mid grey when nil): size flag "L"
    /// (4x3), max-AC "0", the colour as the 4-digit base-83 DC, then eleven zero ACs ("fQ" = 9/9/9).
    static func flatBlurhash(tint: String?) -> String {
        var rgb = 0x808080
        if let t = ArticleCoding.tint(tint), let v = Int(t.dropFirst(), radix: 16) { rgb = v }
        let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz#$%*+,-.:;=?@[]^_{|}~")
        var dc = ""
        for _ in 0..<4 {
            dc = String(alphabet[rgb % 83]) + dc
            rgb /= 83
        }
        return "L0" + dc + String(repeating: "fQ", count: 11)
    }

    private static func encode(_ cg: CGImage, png: Bool, quality: CGFloat) -> Data? {
        let out = NSMutableData()
        let type = (png ? "public.png" : "public.jpeg") as CFString
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, type, 1, nil) else { return nil }
        // No source properties are copied: EXIF, GPS and maker notes stay behind.
        let props: [CFString: Any] = png ? [:] : [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, cg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// True only when some pixel is not fully opaque (an alpha channel alone is not enough).
    private static func hasRealAlpha(_ cg: CGImage) -> Bool {
        switch cg.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: return false
        default: break
        }
        let side = 48
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.clear(CGRect(x: 0, y: 0, width: side, height: side))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard drawn else { return false }
        var i = 3
        while i < pixels.count {
            if pixels[i] < 250 { return true }
            i += 4
        }
        return false
    }

    private static func scaled(_ cg: CGImage, maxSide: Int) -> CGImage? {
        let longSide = max(cg.width, cg.height)
        guard longSide > 0 else { return nil }
        let f = min(1, CGFloat(maxSide) / CGFloat(longSide))
        let w = max(1, Int((CGFloat(cg.width) * f).rounded())), h = max(1, Int((CGFloat(cg.height) * f).rounded()))
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    private static func averageTint(_ cg: CGImage) -> String? {
        var px = [UInt8](repeating: 0, count: 4)
        let ok: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard ok else { return nil }
        return String(format: "#%02X%02X%02X", px[0], px[1], px[2])
    }

    // MARK: - Upload

    /// Uploads a body picture under a freshly issued name. Returns the `r2:` reference for `img.k`.
    func uploadBody(_ data: Data, cid: String, aid: String, progressId: String? = nil) async throws -> (ref: String, name: String) {
        await gate.acquire()
        // The bytes keep going for a while after the writer leaves the app (the cover path has the
        // same hold inside `ChatService.uploadEncrypted`). Killed anyway: the kept file goes up on the
        // next open. The ring starts from empty on every try and is dropped when this one ends.
        let hold = await Self.beginHold()
        if let progressId { await MainActor.run { UploadProgress.shared.finish(progressId) } }
        defer {
            Task { await gate.release() }
            Task { @MainActor in
                Self.endHold(hold)
                if let progressId { UploadProgress.shared.finish(progressId) }
            }
        }
        let slot = try await ArticleService.mediaSlot(cid: cid, aid: aid, cover: false)
        let ref = try await R2Media.upload(data, path: slot.path, contentType: "application/octet-stream",
                                           progressId: progressId)
        DiskImageCache.shared.storeBytes(data, for: ref)   // this phone already has it
        DiagLog.add("ARTICLE# picture up cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) name=\(slot.name) bytes=\(data.count)")
        return (ref, slot.name)
    }

    /// Uploads a cover under a freshly issued name, always to R2 like the body pictures (bug hunt
    /// 2026-12-03 M4: a Storage cover was readable by any signed-in account). Returns the `r2:` ref
    /// for `cover.k`. Old Storage covers keep loading through their download URL.
    func uploadCover(_ data: Data, cid: String, aid: String, progressId: String? = nil) async throws -> (ref: String, name: String) {
        await gate.acquire()
        defer { Task { await gate.release() } }
        let slot = try await ArticleService.mediaSlot(cid: cid, aid: aid, cover: true)
        let ref = try await R2Media.upload(data, path: slot.path, contentType: "application/octet-stream",
                                           progressId: progressId)
        DiskImageCache.shared.storeBytes(data, for: ref)
        DiagLog.add("ARTICLE# cover up cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) name=\(slot.name) bytes=\(data.count)")
        return (ref, slot.name)
    }

    @MainActor private static func beginHold() -> UIBackgroundTaskIdentifier {
        var id: UIBackgroundTaskIdentifier = .invalid
        id = UIApplication.shared.beginBackgroundTask(withName: "articlePictureUpload") {
            if id != .invalid { UIApplication.shared.endBackgroundTask(id); id = .invalid }
        }
        return id
    }

    @MainActor private static func endHold(_ id: UIBackgroundTaskIdentifier) {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - Display

    private static func memoryKey(_ ref: String, _ maxPixel: Int) -> NSString { "\(ref)|\(maxPixel)" as NSString }

    /// Synchronous memory hit only (a cell's first frame).
    func memoryImage(ref: String, maxPixel: Int) -> UIImage? {
        memory.object(forKey: Self.memoryKey(ref, maxPixel))
    }

    /// A picture decoded at `maxPixel` (the drawn size x screen scale). Disk cache first, then the
    /// network (`r2:` through a signed link, https as it is). nil = could not load (offline, removed).
    func image(ref: String, maxPixel: Int) async -> UIImage? {
        let key = Self.memoryKey(ref, maxPixel)
        if let m = memory.object(forKey: key) { return m }
        var bytes = DiskImageCache.shared.bytesSync(ref)
        if bytes == nil {
            do {
                let data = try await MediaSession.fieldData(ref)
                DiskImageCache.shared.storeBytes(data, for: ref)
                bytes = data
            } catch {
                DiagLog.add("ARTICLE# picture load failed ref=\(ref.suffix(18)) \(error.localizedDescription)")
                return nil
            }
        }
        guard let bytes, let img = Self.decode(bytes, maxPixel: maxPixel) else { return nil }
        memory.setObject(img, forKey: key, cost: Self.cost(img))
        return img
    }

    /// A picture still on this phone (the editor's kept upload file).
    func image(localFile url: URL, maxPixel: Int) async -> UIImage? {
        let key = Self.memoryKey(url.path, maxPixel)
        if let m = memory.object(forKey: key) { return m }
        guard let data = try? Data(contentsOf: url), let img = Self.decode(data, maxPixel: maxPixel) else { return nil }
        memory.setObject(img, forKey: key, cost: Self.cost(img))
        return img
    }

    /// ImageIO thumbnail decode at a pixel size (never the full bitmap of a big file).
    static func decode(_ data: Data, maxPixel: Int) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(16, maxPixel),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    /// Drops every decoded picture (memory warning, sign-out). Disk copies stay with DiskImageCache.
    func clearMemory() { memory.removeAllObjects() }
}

/// At most `limit` uploads at once; the rest wait their turn in order.
actor ArticleUploadGate {
    private let limit: Int
    private var running = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    func acquire() async {
        if running < limit {
            running += 1
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func release() {
        if waiting.isEmpty {
            running = max(0, running - 1)
        } else {
            waiting.removeFirst().resume()   // the slot passes straight to the next upload
        }
    }
}
