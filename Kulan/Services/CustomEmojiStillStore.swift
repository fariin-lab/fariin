import UIKit
import ImageIO

/// ⛔ CUSTOM EMOJI ON THE FIRST FRAME AFTER A COLD START (owner 2026-11-30: after killing and
/// reopening the app, the chat list showed the stand-in / alt emoji for about a second, then the
/// real custom emoji).
///
/// The stills (`CustomEmojiText.cachedStill`, `cachedCanvasStill`) lived in memory only, and the
/// main thread never runs rlottie (3a45ec980, 7b164baf1), so after a cold start every row and bubble
/// showed its stand-in until a render queue drew the picture again.
///
/// The reference app's way: each small decoded still is also kept on disk as a PNG. A memory miss
/// reads it right there (a few KB, decoded at once: cheap enough for the main thread), so the first
/// frame already has the real picture; the animation takes over later with the same frame. Only a
/// still never drawn on this phone (first time ever) still shows the stand-in.
///
///   • written off the main thread, whenever a still is drawn (`save`);
///   • one folder per app build (the art, its zoom and the shipped files can change with a build);
///     older folders are removed;
///   • bounded: past `maxFiles` the folder is emptied and fills again from what is drawn;
///   • a name known to be missing is not looked up again until it is saved (`misses`);
///   • keys must be real custom emoji keys (`NotifEmoji.isKey`), so a name is always a safe file name.
enum CustomEmojiStillStore {
    enum Kind: String {
        /// The words' still for a box of `side` (`CustomEmojiText.cachedStill`).
        case fit
        /// The whole canvas at `side` (a moving view's still, `CustomEmojiText.cachedCanvasStill`).
        case canvas
    }

    private static let maxFiles = 1500
    private static let io = DispatchQueue(label: "CustomEmojiStillStore", qos: .utility)
    private static let lock = NSLock()
    /// File names checked and not on disk (this launch).
    private static var misses = Set<String>()

    private static let folder: URL? = {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let root = caches.appendingPathComponent("CustomEmojiStills", isDirectory: true)
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0")
            .filter { $0.isNumber || $0 == "." }
        let dir = root.appendingPathComponent("b" + (build.isEmpty ? "0" : build), isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        io.async { tidy(root: root, keep: dir) }
        return dir
    }()

    /// Removes other builds' folders, and empties this one when it holds too many files.
    private static func tidy(root: URL, keep: URL) {
        let fm = FileManager.default
        for old in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        where old.lastPathComponent != keep.lastPathComponent {
            try? fm.removeItem(at: old)
        }
        let files = (try? fm.contentsOfDirectory(atPath: keep.path)) ?? []
        if files.count > maxFiles {
            for f in files { try? fm.removeItem(at: keep.appendingPathComponent(f)) }
        }
    }

    private static func name(_ key: String, side: CGFloat, scale: CGFloat, kind: Kind) -> String? {
        guard NotifEmoji.isKey(key), side > 0, scale > 0 else { return nil }
        return "\(key)-\(Int(side))-\(Int(scale.rounded()))-\(kind.rawValue).png"
    }

    /// The still from disk, decoded now, or nil. Any thread (the chat list row and the bubble plan
    /// call it on main on a memory miss; the file is a few KB).
    static func load(_ key: String, side: CGFloat, kind: Kind) -> UIImage? {
        let scale = TGSSticker.screenScale
        guard let n = name(key, side: side, scale: scale, kind: kind), let dir = folder else { return nil }
        lock.lock()
        let known = misses.contains(n)
        lock.unlock()
        if known { return nil }
        let url = dir.appendingPathComponent(n)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else {
            lock.lock(); misses.insert(n); lock.unlock()
            return nil
        }
        return UIImage(cgImage: cg, scale: scale, orientation: .up)
    }

    /// Keeps `img` on disk for the next launch. The PNG is made and written off the main thread.
    /// Named with the same scale `load` looks for (`TGSSticker.screenScale`). A still drawn at another
    /// scale (a queue that drew before the screen's scale was known) is not kept: `load` would give
    /// it the wrong size.
    static func save(_ img: UIImage, key: String, side: CGFloat, kind: Kind) {
        let scale = TGSSticker.screenScale
        guard Int(img.scale.rounded()) == Int(scale.rounded()),
              let n = name(key, side: side, scale: scale, kind: kind), let dir = folder else { return }
        io.async {
            let url = dir.appendingPathComponent(n)
            if FileManager.default.fileExists(atPath: url.path) { return }
            guard let data = img.pngData() else { return }
            try? data.write(to: url, options: .atomic)
            lock.lock(); misses.remove(n); lock.unlock()
        }
    }
}
