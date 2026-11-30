import Foundation
import UIKit
import SwiftUI
import PencilKit
import CryptoKit

// ⛔ EDIT STORY'S LAYERS, KEPT ON THE PHONE THAT POSTED (owner 2026-11-20, spec phase 2).
//
// A posted story is one flat picture or clip: the text, pen and stickers are burned in when it is
// sent. To make them movable again under "Edit Story", the editor writes what it had BEFORE the burn
// (the original picture or clip, the crop, the filter, the drawing, the texts, the stickers, the
// caption, the framing and the trim) to Application Support, `storySource/{storyId}/`.
//
// The story id is not known when the editor hands a post over (the uploader makes it, and a retry
// can change it), so the record is STAGED under a hash of the exact bytes the editor handed over
// (`stage`), and the uploader BINDS it to the id once that story has landed (`bind`). A post that never
// lands leaves a staged record that is purged after a day. A record is deleted once its story's
// expiry has passed. A story with no record (another phone, a repost, an older build) opens in the
// editor as its flat media, which is the fallback the spec asks for.
//
// Nothing here leaves the phone: no server field, no upload. Stories are not end-to-end encrypted;
// this is only the author's own working copy.
enum StorySourceStore {

    /// One item's editable state, read back for the editor.
    struct Restored {
        var item: StoryEditorView.DraftItem
        /// The editor card the positions were measured on.
        var canvas: CGSize

        /// The same item for a card of another size (a rotated or resized window): positions and
        /// the drawing scale with the card. Same size, unchanged.
        func fitted(to card: CGSize) -> StoryEditorView.DraftItem {
            guard canvas.width > 1, canvas.height > 1, card.width > 1, card.height > 1,
                  abs(card.width - canvas.width) > 0.5 || abs(card.height - canvas.height) > 0.5 else { return item }
            let sx = card.width / canvas.width, sy = card.height / canvas.height
            var it = item
            it.overlays = it.overlays.map { (old: TextOverlay) -> TextOverlay in
                var o = old; o.center = CGPoint(x: o.center.x * sx, y: o.center.y * sy); return o
            }
            it.stickers = it.stickers.map { (old: StickerOverlay) -> StickerOverlay in
                var s = old; s.center = CGPoint(x: s.center.x * sx, y: s.center.y * sy); return s
            }
            it.drawing = it.drawing.transformed(using: CGAffineTransform(scaleX: sx, y: sy))
            it.offset = CGSize(width: it.offset.width * sx, height: it.offset.height * sy)
            return it
        }
    }

    // MARK: - On disk

    private struct TextLayer: Codable {
        var text: String
        var x: Double, y: Double, scale: Double, rotation: Double
        var r: Double, g: Double, b: Double, a: Double
        var phase: Double
        var align: Int
        var font: String
        var bg: String
        var size: Double
    }

    private struct StickerLayer: Codable {
        var file: String
        var x: Double, y: Double, scale: Double, rotation: Double, width: Double
        var link: String?
        var place: String?
        var lat: Double?
        var lon: Double?
        var chipSymbol: String?
        var chipText: String?
        var style: Int
        var lockX: Bool
        // 2026-11-30, optional so older records still decode: the reaction and weather stickers.
        var reactionEmoji: String?
        var reactionDark: Bool?
        var reactionFlipped: Bool?
        var weatherEmoji: String?
        var weatherTempC: Double?
        var weatherFahrenheit: Bool?
        var weatherStyle: Int?
        var weatherNatural: Double?
    }

    private struct Record: Codable {
        var v = 1
        var owner: String
        var isVideo: Bool
        var duration: Double
        var canvasW: Double
        var canvasH: Double
        var hasCropped: Bool
        var cropRect: CGRect?
        var filterIndex: Int
        var caption: String
        var zoom: Double
        var offsetW: Double
        var offsetH: Double
        var muted: Bool
        var brightness: Double
        var trimStart: Double
        var trimEnd: Double
        var texts: [TextLayer]
        var stickers: [StickerLayer]
        var expiresAt: Date?
    }

    private static let queue = DispatchQueue(label: "fariin.storySource", qos: .userInitiated)
    /// A clip bigger than this is not kept: the phone's room matters more than editing layers again.
    private static let maxVideoBytes = 300 * 1024 * 1024

    private static var base: URL? {
        guard let dir = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true) else { return nil }
        let u = dir.appendingPathComponent("storySource", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }

    private static func stagedDir(_ key: String) -> URL? {
        base?.appendingPathComponent("_staged", isDirectory: true).appendingPathComponent(key, isDirectory: true)
    }

    private static func storyDir(_ storyId: String) -> URL? {
        // Ids are ours (10 letters and digits); anything else is refused rather than used as a path.
        guard !storyId.isEmpty, storyId.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return base?.appendingPathComponent(storyId, isDirectory: true)
    }

    /// The key a post's bytes are staged under: the first 16 bytes of their SHA-256, as hex.
    private static func key(_ posted: Data) -> String {
        SHA256.hash(data: posted).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Writing

    /// At post time, off the main thread: keep this item's layers under the bytes being posted.
    static func stage(_ item: StoryEditorView.DraftItem, canvas: CGSize, posted: Data, owner: String) {
        guard !posted.isEmpty, !owner.isEmpty else { return }
        let k = key(posted)
        queue.async {
            purgeOld()
            guard let dir = stagedDir(k) else { return }
            _ = write(item, canvas: canvas, owner: owner, expiresAt: nil, to: dir)
        }
    }

    /// The uploader, once the story is live: the staged record becomes the story's. Waits a little
    /// for a stage still being written (the post can land first on a fast network).
    static func bind(posted: Data, storyId: String, expiresAt: Date) {
        guard !posted.isEmpty, let target = storyDir(storyId) else { return }
        let k = key(posted)
        queue.async { bindNow(k, target: target, expiresAt: expiresAt, tries: 0) }
    }

    private static func bindNow(_ k: String, target: URL, expiresAt: Date, tries: Int) {
        let fm = FileManager.default
        guard let src = stagedDir(k) else { return }
        let rec = src.appendingPathComponent("record.json")
        guard fm.fileExists(atPath: rec.path) else {
            // Not staged (yet). Ten looks, a second apart, then the post simply has no record.
            if tries < 10 {
                queue.asyncAfter(deadline: .now() + 1) { bindNow(k, target: target, expiresAt: expiresAt, tries: tries + 1) }
            }
            return
        }
        guard var r = readRecord(src) else { try? fm.removeItem(at: src); return }
        r.expiresAt = expiresAt
        writeRecord(r, to: src)
        try? fm.removeItem(at: target)
        do { try fm.moveItem(at: src, to: target) } catch { try? fm.removeItem(at: src) }
    }

    /// After an Edit Story save on a story that had a record: the edited item is its record from now
    /// on, so the next edit opens these layers. (A story edited from its flat media keeps no record:
    /// its old link taps belong to that flat picture, see `StoryEditorView.editTaps`.)
    static func replace(storyId: String, item: StoryEditorView.DraftItem, canvas: CGSize,
                        owner: String, expiresAt: Date) {
        guard let target = storyDir(storyId), !owner.isEmpty else { return }
        queue.async {
            let fm = FileManager.default
            guard let tmp = base?.appendingPathComponent("_tmp-\(UUID().uuidString)", isDirectory: true) else { return }
            // Written whole beside the old one first: the item's clip may BE the old record's file.
            guard write(item, canvas: canvas, owner: owner, expiresAt: expiresAt, to: tmp) else {
                try? fm.removeItem(at: tmp); return
            }
            try? fm.removeItem(at: target)
            if (try? fm.moveItem(at: tmp, to: target)) == nil { try? fm.removeItem(at: tmp) }
        }
    }

    /// The story is gone (deleted by its author): its record goes too.
    static func forget(_ storyId: String) {
        guard let dir = storyDir(storyId) else { return }
        queue.async { try? FileManager.default.removeItem(at: dir) }
    }

    @discardableResult
    private static func write(_ item: StoryEditorView.DraftItem, canvas: CGSize, owner: String,
                              expiresAt: Date?, to dir: URL) -> Bool {
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) } catch { return false }
        guard let original = item.image.jpegData(compressionQuality: 0.92) else { return false }
        do { try original.write(to: dir.appendingPathComponent("image.jpg"), options: .atomic) } catch { return false }
        if let c = item.cropped, let d = c.jpegData(compressionQuality: 0.92) {
            try? d.write(to: dir.appendingPathComponent("cropped.jpg"), options: .atomic)
        }
        if let v = item.videoURL {
            let size = (try? fm.attributesOfItem(atPath: v.path)[.size] as? NSNumber)?.intValue ?? 0
            guard size > 0, size <= maxVideoBytes,
                  (try? fm.copyItem(at: v, to: dir.appendingPathComponent("video.mp4"))) != nil else { return false }
        }
        if !item.drawing.strokes.isEmpty {
            try? item.drawing.dataRepresentation().write(to: dir.appendingPathComponent("drawing.bin"), options: .atomic)
        }
        var stickers: [StickerLayer] = []
        for (i, s) in item.stickers.enumerated() {
            let name = "sticker\(i).png"
            guard let d = s.image.pngData(),
                  (try? d.write(to: dir.appendingPathComponent(name), options: .atomic)) != nil else { continue }
            var link: String?, place: String?, lat: Double?, lon: Double?
            switch s.action {
            case .link(let u): link = u.absoluteString
            case .place(let n, let la, let lo): place = n; lat = la; lon = lo
            case nil: break
            }
            stickers.append(StickerLayer(file: name, x: Double(s.center.x), y: Double(s.center.y),
                                         scale: Double(s.scale), rotation: s.rotation.radians,
                                         width: Double(s.baseWidth), link: link, place: place,
                                         lat: lat, lon: lon, chipSymbol: s.chip?.symbol, chipText: s.chip?.text,
                                         style: s.chipStyle.rawValue, lockX: s.lockX,
                                         reactionEmoji: s.reaction?.emoji, reactionDark: s.reaction?.dark,
                                         reactionFlipped: s.reaction?.flipped,
                                         weatherEmoji: s.weather?.emoji, weatherTempC: s.weather?.tempC,
                                         weatherFahrenheit: s.weather?.fahrenheit,
                                         weatherStyle: s.weather?.style.rawValue,
                                         weatherNatural: s.weather.map { Double($0.naturalWidth) }))
        }
        let texts: [TextLayer] = item.overlays.map { o in
            var r: CGFloat = 1, g: CGFloat = 1, b: CGFloat = 1, a: CGFloat = 1
            _ = UIColor(o.color).getRed(&r, green: &g, blue: &b, alpha: &a)
            let align: Int = o.alignment == .leading ? 0 : (o.alignment == .trailing ? 2 : 1)
            return TextLayer(text: o.text, x: Double(o.center.x), y: Double(o.center.y),
                             scale: Double(o.scale), rotation: o.rotation.radians,
                             r: Double(r), g: Double(g), b: Double(b), a: Double(a),
                             phase: Double(o.colorPhase), align: align,
                             font: o.font.rawValue, bg: o.background.rawValue, size: Double(o.baseSize))
        }
        let rec = Record(owner: owner, isVideo: item.isVideo, duration: item.duration,
                         canvasW: Double(canvas.width), canvasH: Double(canvas.height),
                         hasCropped: item.cropped != nil, cropRect: item.cropRect,
                         filterIndex: item.filterIndex, caption: item.caption,
                         zoom: Double(item.zoom), offsetW: Double(item.offset.width),
                         offsetH: Double(item.offset.height), muted: item.muted,
                         brightness: item.brightness, trimStart: item.trimStart, trimEnd: item.trimEnd,
                         texts: texts, stickers: stickers, expiresAt: expiresAt)
        writeRecord(rec, to: dir)
        return fm.fileExists(atPath: dir.appendingPathComponent("record.json").path)
    }

    private static func writeRecord(_ r: Record, to dir: URL) {
        guard let d = try? JSONEncoder().encode(r) else { return }
        try? d.write(to: dir.appendingPathComponent("record.json"), options: .atomic)
    }

    private static func readRecord(_ dir: URL) -> Record? {
        guard let d = try? Data(contentsOf: dir.appendingPathComponent("record.json")) else { return nil }
        return try? JSONDecoder().decode(Record.self, from: d)
    }

    // MARK: - Reading

    /// `load`, off the main thread.
    static func loadAsync(storyId: String, owner: String) async -> Restored? {
        await withCheckedContinuation { (c: CheckedContinuation<Restored?, Never>) in
            queue.async {
                c.resume(returning: load(storyId: storyId, owner: owner))
            }
        }
    }

    /// The story's layers, if this phone posted it and kept them. Blocking file reads: call it off
    /// the main thread.
    static func load(storyId: String, owner: String) -> Restored? {
        guard let dir = storyDir(storyId), let r = readRecord(dir), r.owner == owner else { return nil }
        if let exp = r.expiresAt, exp < Date() { forget(storyId); return nil }
        guard let image = UIImage(contentsOfFile: dir.appendingPathComponent("image.jpg").path) else { return nil }
        var videoURL: URL?
        if r.isVideo {
            // Played from a temporary copy: a save replaces this folder while the editor holds the clip.
            let src = dir.appendingPathComponent("video.mp4")
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("storyedit-\(UUID().uuidString).mp4")
            guard (try? FileManager.default.copyItem(at: src, to: tmp)) != nil else { return nil }
            videoURL = tmp
        }
        var it = StoryEditorView.DraftItem(image: image, videoURL: videoURL, duration: r.duration)
        if r.hasCropped { it.cropped = UIImage(contentsOfFile: dir.appendingPathComponent("cropped.jpg").path) }
        it.cropRect = r.cropRect
        it.filterIndex = r.filterIndex
        if let d = try? Data(contentsOf: dir.appendingPathComponent("drawing.bin")),
           let drawing = try? PKDrawing(data: d) {
            it.drawing = drawing
        }
        it.overlays = r.texts.map { (t: TextLayer) -> TextOverlay in
            var o = TextOverlay(center: CGPoint(x: t.x, y: t.y))
            o.text = t.text
            o.scale = CGFloat(t.scale)
            o.rotation = .radians(t.rotation)
            o.color = Color(.sRGB, red: t.r, green: t.g, blue: t.b, opacity: t.a)
            o.colorPhase = CGFloat(t.phase)
            o.alignment = t.align == 0 ? .leading : (t.align == 2 ? .trailing : .center)
            o.font = TextOverlay.FontStyle(rawValue: t.font) ?? .rounded
            o.background = TextOverlay.BgStyle(rawValue: t.bg) ?? .plain
            o.baseSize = CGFloat(t.size)
            return o
        }
        it.stickers = r.stickers.compactMap { (s: StickerLayer) -> StickerOverlay? in
            guard let img = UIImage(contentsOfFile: dir.appendingPathComponent(s.file).path) else { return nil }
            var o = StickerOverlay(image: img, center: CGPoint(x: s.x, y: s.y))
            o.scale = CGFloat(s.scale)
            o.rotation = .radians(s.rotation)
            o.baseWidth = CGFloat(s.width)
            if let l = s.link, let u = URL(string: l) {
                o.action = .link(u)
            } else if let p = s.place, let la = s.lat, let lo = s.lon {
                o.action = .place(name: p, lat: la, lon: lo)
            }
            if let sym = s.chipSymbol, let txt = s.chipText { o.chip = .init(symbol: sym, text: txt) }
            o.chipStyle = StoryChipStyle(rawValue: s.style) ?? .white
            o.lockX = s.lockX
            if let e = s.reactionEmoji {
                o.reaction = .init(emoji: e, dark: s.reactionDark ?? false, flipped: s.reactionFlipped ?? false)
                o.minScale = 0.59
                o.maxScale = 1.77
            }
            if let e = s.weatherEmoji, let t = s.weatherTempC {
                o.weather = .init(emoji: e, tempC: t, fahrenheit: s.weatherFahrenheit ?? false,
                                  style: StoryWeatherStyle(rawValue: s.weatherStyle ?? 0) ?? .white,
                                  naturalWidth: CGFloat(s.weatherNatural ?? 0))
            }
            return o
        }
        it.caption = r.caption
        it.zoom = CGFloat(r.zoom)
        it.offset = CGSize(width: r.offsetW, height: r.offsetH)
        it.muted = r.muted
        it.brightness = r.brightness
        it.trimStart = r.trimStart
        it.trimEnd = r.trimEnd
        return Restored(item: it, canvas: CGSize(width: r.canvasW, height: r.canvasH))
    }

    // MARK: - Housekeeping

    /// Records past their story's expiry, staged records a day old, and half-written temp folders.
    private static func purgeOld() {
        guard let base else { return }
        let fm = FileManager.default
        let now = Date()
        let dayAgo = now.addingTimeInterval(-24 * 3600)
        func created(_ u: URL) -> Date {
            (try? u.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? now
        }
        if let staged = stagedDir("x")?.deletingLastPathComponent(),
           let list = try? fm.contentsOfDirectory(at: staged, includingPropertiesForKeys: [.creationDateKey]) {
            for u in list where created(u) < dayAgo { try? fm.removeItem(at: u) }
        }
        guard let list = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: [.creationDateKey]) else { return }
        for u in list {
            let name = u.lastPathComponent
            if name == "_staged" { continue }
            if name.hasPrefix("_tmp-") {
                if created(u) < dayAgo { try? fm.removeItem(at: u) }
                continue
            }
            // A story lives at most a few days, whatever its lifetime; no record is kept longer.
            let exp = readRecord(u)?.expiresAt ?? created(u).addingTimeInterval(72 * 3600)
            if exp < now { try? fm.removeItem(at: u) }
        }
    }
}
