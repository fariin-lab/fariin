import UIKit

// ⛔ CUSTOM EMOJI IN TEXT (owner 2026-11-28: "add custom emoji in text like the reference app ...
// only admin @v; disabled for all other users").
//
// WHAT ONE IS: one of our custom emoji, the same art the custom reactions use (`CustomReaction`):
// the 181 built-in ones (keys "ce_1" ... "ce_181", shipped in the app, so every phone can draw them)
// and the ones uploaded in the admin panel ("cu_" + 10 characters, downloaded once by id). No new
// storage: the key is the stable id.
//
// ON THE WIRE: the words carry an ordinary emoji, `alt` (⭐, ONE UTF-16 unit), where the custom
// emoji sits, and `fmt` (the bold / link array, sealed like the text in a 1:1 and an end-to-end
// group) carries `[location, length, "e", "<key>"]` over it. Readers that do not know "e" (older
// builds, Android until it learns it, notifications, the chat list, a copy) skip the entry and show
// the ⭐, the way the reference app falls back to an entity's alt emoji.
//
// INSIDE THE APP: an entry rides the existing link plumbing as a `TextLink` whose url is
// `marker + key` ("fariin-ce:ce_12"), so drafts, edits, prefill, trimming and range carrying all keep
// it with no second path. `TextLink.cleanURL` refuses that scheme, so it can never be opened as a
// link; `TextFormat.json` writes it as "e", `TextFormat.parseLinks` reads "e" back.
//
// WHO: everyone SEES custom emoji someone sent (a reader cannot do anything with them, and an
// unreadable ⭐ in the middle of @v's words would look broken). Only @v can PUT one in text: the
// Emoji tab in the sticker panel exists only for that account (`CustomEmojiAccess`).
enum CustomEmojiText {
    /// The emoji under a custom one. One UTF-16 unit, so the field's attachment character (U+FFFC,
    /// also one unit) and the sent words line up position for position.
    static let alt = "\u{2B50}"
    static let marker = "fariin-ce:"
    /// The in-field / in-bubble attribute naming which custom emoji a character is.
    static let keyAttribute = NSAttributedString.Key("fariinCustomEmoji")
    /// Set (true) on a bubble's attachment character whose picture is the clear `placeholder`
    /// (its still was not cached when the row was planned). `CustomEmojiGlyphs` reads it.
    static let pendingAttribute = NSAttributedString.Key("fariinCustomEmojiPending")

    static func isMarker(_ url: String) -> Bool { url.hasPrefix(marker) }

    /// The emoji key in a marker url, nil when it is not one we can draw.
    static func key(_ url: String) -> String? {
        guard url.hasPrefix(marker) else { return nil }
        let k = String(url.dropFirst(marker.count))
        return CustomReaction.isCustom(k) ? k : nil
    }

    static func link(at location: Int, key: String) -> TextLink {
        TextLink(location: location, length: (alt as NSString).length, url: marker + key)
    }

    /// The custom emoji among `links`, each a valid key over at least one character.
    static func spans(_ links: [TextLink]) -> [(range: NSRange, key: String)] {
        links.compactMap { l in key(l.url).map { (l.range, $0) } }
    }

    /// The side of an inline emoji for a font: a little over the point size, like an emoji glyph, but
    /// never taller than the font's own line (ascent + descent), so it cannot make its line taller
    /// (`emojiBounds`). 20 at the 17 pt body size, as before.
    static func side(for font: UIFont) -> CGFloat {
        min((font.pointSize * 1.2).rounded(), max(1, floor(font.ascender - font.descender)))
    }

    /// ⛔ THE ART IS DRAWN BIGGER THAN ITS BOX (owner 2026-11-30, channel post "👍🫶 oky kalay" with
    /// two custom emoji: "clearly smaller than the text and sit low"). The box (`side`, 20 at 17 pt)
    /// is already the font's line height, the size of an Apple emoji. But a custom emoji's file is a
    /// 512 canvas whose art fills only about 90% of it (median of the 181 shipped ones, measured
    /// 2026-11-30; a few fill 40-60%), so the art inside a 20 pt box was about 18 pt: smaller than
    /// the Apple emoji beside it. The reference app draws its inline emoji layer bigger than the
    /// line box for the same reason. So the CANVAS is drawn `artZoom` times the box, centred on it:
    /// the visible art comes out at the box's size (about 1.2x the point size, like an Apple emoji)
    /// while the box, and so every line's height and the bubble's measure, stays exactly as before.
    ///   • moving views (bubbles, the composer overlay) are laid out at `drawnRect` around the box
    ///     (they may reach a point or two past it; nothing clips them);
    ///   • a still the words draw themselves (the field, the chat list, the reply banner, a bubble
    ///     emoji with no moving view) cannot reach past its box, so `still` draws the canvas at
    ///     `drawnSide` and keeps the centre: exactly the box when the art fits in it, more when the
    ///     art is bigger (then scaled into the box), so no art is ever cut.
    static let artZoom: CGFloat = 1.15

    /// The side the emoji's whole canvas is drawn at for a box of `side`: 23 for the 20 pt box.
    static func drawnSide(_ side: CGFloat) -> CGFloat { max(1, (side * artZoom).rounded()) }

    /// The square a moving view takes for an emoji whose box is `box`: `drawnSide`, same centre.
    static func drawnRect(_ box: CGRect) -> CGRect {
        let d = drawnSide(box.width)
        return CGRect(x: (box.midX - d / 2).rounded(), y: (box.midY - d / 2).rounded(), width: d, height: d)
    }

    /// A picture of the emoji for words to draw in a box of `side` (thread-safe, cached here). Nil
    /// while an uploaded one is still downloading (asked for here); the alt emoji is drawn meanwhile.
    /// owner 2026-11-28 (a sent emoji showed a half-drawn loading arc): the FULLEST frame of its
    /// loop, not frame 0, which many of these draw on from nothing. The field, the bubble's still
    /// and the panel's still (`CustomReactionView`) all use this same frame. Its art is zoomed to
    /// the box (`artZoom`, `fitted`).
    static func still(_ key: String, side: CGFloat) -> UIImage? {
        guard let url = CustomReaction.url(key) else { return nil }
        return fittedStill(key: key, url: url, side: side)
    }

    /// The disk copies (`CustomEmojiStillStore`) are read on the calling (main) thread only just
    /// after launch, so the first frames have the real picture: until 3 s after the first look, or
    /// until the first `renderStills` has finished, whichever comes first. After that a memory miss
    /// is nil and `renderStills` reads the disk copy (or draws) on its own queue, as before.
    private static var launchReadsUntil: TimeInterval = ProcessInfo.processInfo.systemUptime + 3
    private static var launchReadsOpen: Bool {
        Thread.isMainThread ? ProcessInfo.processInfo.systemUptime < launchReadsUntil : true
    }

    /// `still` from the cache only, never drawn on the calling thread. Nil on a miss.
    /// The memory cache, else (just after launch, `launchReadsOpen`) the copy kept on disk by an
    /// earlier draw (`CustomEmojiStillStore`, owner 2026-11-30: after a cold start the real picture
    /// is there on the first frame).
    static func cachedStill(_ key: String, side: CGFloat) -> UIImage? {
        guard let url = CustomReaction.url(key) else { return nil }
        let tag = fittedTag(url, side) as NSString
        if let hit = fittedCache.object(forKey: tag) { return hit }
        guard launchReadsOpen, let disk = CustomEmojiStillStore.load(key, side: side, kind: .fit) else { return nil }
        fittedCache.setObject(disk, forKey: tag)
        return disk
    }

    /// The whole canvas at `side` (a moving view's own still: the loop's frames are drawn the same
    /// way, so nothing jumps when it starts). Cache only, like `cachedStill`.
    static func cachedCanvasStill(_ key: String, side: CGFloat) -> UIImage? {
        guard let url = CustomReaction.url(key) else { return nil }
        if let hit = TGSSticker.cachedStill(url: url, side: side, fullest: true) { return hit }
        guard launchReadsOpen, let disk = CustomEmojiStillStore.load(key, side: side, kind: .canvas) else { return nil }
        TGSSticker.remember(disk, url: url, side: side, fullest: true)
        return disk
    }

    private static let fittedCache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 256
        return c
    }()
    private static func fittedTag(_ url: URL, _ side: CGFloat) -> String { "\(url.path)#\(Int(side))#fit" }

    private static func fittedStill(key: String, url: URL, side: CGFloat) -> UIImage? {
        let tag = fittedTag(url, side) as NSString
        if let hit = fittedCache.object(forKey: tag) { return hit }
        if let disk = CustomEmojiStillStore.load(key, side: side, kind: .fit) {
            fittedCache.setObject(disk, forKey: tag)
            return disk
        }
        guard let canvas = TGSSticker.still(url: url, side: drawnSide(side), fullest: true),
              let img = fitted(canvas, side: side) else { return nil }
        fittedCache.setObject(img, forKey: tag)
        CustomEmojiStillStore.save(img, key: key, side: side, kind: .fit)
        return img
    }

    /// The whole canvas at `side`, drawn (any thread but main) and kept on disk for the next launch.
    private static func canvasStill(key: String, url: URL, side: CGFloat) -> UIImage? {
        if let hit = TGSSticker.cachedStill(url: url, side: side, fullest: true) { return hit }
        if let disk = CustomEmojiStillStore.load(key, side: side, kind: .canvas) {
            TGSSticker.remember(disk, url: url, side: side, fullest: true)
            return disk
        }
        guard let img = TGSSticker.still(url: url, side: side, fullest: true) else { return nil }
        CustomEmojiStillStore.save(img, key: key, side: side, kind: .canvas)
        return img
    }

    /// The centre of `canvas` (drawn at `drawnSide(side)`) as a picture of `side`: the centre square
    /// `side` wide when every drawn pixel is inside it, else the smallest centred square that holds
    /// them all, scaled down into `side`. Any thread.
    static func fitted(_ canvas: UIImage, side: CGFloat) -> UIImage? {
        guard let cg = canvas.cgImage, side > 0 else { return nil }
        let w = cg.width, h = cg.height
        guard w > 0, h > 0 else { return nil }
        // Every pixel's alpha, in a format we know (premultiplied RGBA, 8 bits).
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        let cx = CGFloat(w) / 2, cy = CGFloat(h) / 2
        var reach: CGFloat = 0   // the farthest drawn pixel from the centre, either axis, in pixels
        for y in 0..<h {
            let row = y * w * 4
            for x in 0..<w where px[row + x * 4 + 3] > 8 {
                reach = max(reach, abs(CGFloat(x) + 0.5 - cx), abs(CGFloat(y) + 0.5 - cy))
            }
        }
        let boxPx = CGFloat(w) * side / drawnSide(side)
        let half = min(min(cx, cy), max(boxPx / 2, reach))
        let x0 = max(0, Int((cx - half).rounded(.down))), y0 = max(0, Int((cy - half).rounded(.down)))
        let cropRect = CGRect(x: x0, y: y0, width: max(1, w - 2 * x0), height: max(1, h - 2 * y0))
        guard let crop = cg.cropping(to: cropRect) else { return nil }
        let f = UIGraphicsImageRendererFormat.default()
        f.opaque = false
        f.scale = canvas.scale
        f.preferredRange = .standard   // 8-bit sRGB: no wide-colour bitmap for a small emoji
        return UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: f).image { _ in
            UIImage(cgImage: crop, scale: canvas.scale, orientation: .up)
                .draw(in: CGRect(x: 0, y: 0, width: side, height: side))
        }
    }

    private static let renderQueue = DispatchQueue(label: "CustomEmojiStills", qos: .userInitiated)
    private static let pendingLock = NSLock()
    /// Stills being drawn, each with everyone waiting for it (called on main with whether it drew).
    private static var waiters: [String: [(Bool) -> Void]] = [:]

    /// Counts one call's stills in; `done` once, after the last, when at least one drew. Main only.
    private final class Tally {
        private var left: Int
        private var drew = false
        private let done: () -> Void
        init(_ count: Int, _ done: @escaping () -> Void) { left = count; self.done = done }
        func one(_ d: Bool) {
            if d { drew = true }
            left -= 1
            if left == 0, drew { done() }
        }
    }

    /// Draws the stills of `keys` off the main thread (the chat list row and the bubbles: rlottie
    /// there hitched the scroll and the chat open). `done` runs on main once, when this call's
    /// stills are in and at least one picture drew. A still already being drawn is not drawn twice:
    /// a second caller waits for the same draw (before, it was dropped and never heard back). A key
    /// with no file yet (an uploaded one still downloading) is skipped; its view redraws on
    /// `UploadedEmoji.landed`. Callable from any thread; the screen scale is read on main when here,
    /// else the one captured at launch.
    /// `canvas` true: the whole canvas at `side` (a moving view's still, `cachedCanvasStill`), else
    /// the words' still for a box of `side` (`cachedStill`).
    static func renderStills(_ keys: [String], side: CGFloat, canvas: Bool = false, _ done: @escaping () -> Void) {
        if Thread.isMainThread { TGSSticker.captureScreenScale() }
        var tags: [String: (key: String, url: URL)] = [:]
        for k in keys {
            guard let url = CustomReaction.url(k) else { continue }
            tags["\(url.path)#\(Int(side))\(canvas ? "#canvas" : "#fit")"] = (k, url)
        }
        guard !tags.isEmpty else { return }
        let tally = Tally(tags.count, done)
        var fresh: [(tag: String, key: String, url: URL)] = []
        pendingLock.lock()
        for (tag, it) in tags {
            if waiters[tag] == nil { fresh.append((tag, it.key, it.url)) }
            waiters[tag, default: []].append { tally.one($0) }
        }
        pendingLock.unlock()
        guard !fresh.isEmpty else { return }
        renderQueue.async {
            for f in fresh {
                let drew = canvas ? canvasStill(key: f.key, url: f.url, side: side) != nil
                    : fittedStill(key: f.key, url: f.url, side: side) != nil
                pendingLock.lock(); let ws = waiters.removeValue(forKey: f.tag) ?? []; pendingLock.unlock()
                DispatchQueue.main.async { ws.forEach { $0(drew) } }
            }
            // The first batch is in: from now on a memory miss on main waits for this queue.
            DispatchQueue.main.async { launchReadsUntil = 0 }
        }
    }

    /// The clear picture a custom emoji's place holds in a bubble while its still is drawn off the
    /// main thread (`inline(cachedOnly:)`). The REAL side x side size, not 1x1: the bubble's
    /// attachments can reach the label with EMPTY bounds (build 1274 log, `tk1:size 0x0`), and then
    /// the image's own size is what gets laid out and drawn, so a 1 pt image left the emoji 1 pt
    /// wide and invisible. Cached per whole side. Marked on the character by `pendingAttribute`.
    static func placeholder(side: CGFloat) -> UIImage {
        let k = max(1, Int(side))   // the still cache keys by Int(side) (truncated), so match it
        placeholderLock.lock(); defer { placeholderLock.unlock() }
        if let hit = placeholders[k] { return hit }
        let f = UIGraphicsImageRendererFormat.default()
        f.opaque = false
        let img = UIGraphicsImageRenderer(size: CGSize(width: k, height: k), format: f).image { _ in }
        placeholders[k] = img
        return img
    }
    private static let placeholderLock = NSLock()
    private static var placeholders: [Int: UIImage] = [:]

    /// True when `key`'s picture can be drawn now or will be soon: shipped, or an uploaded one still
    /// listed in the panel (downloading). A removed one keeps its alt emoji instead of a blank.
    static func canArrive(_ key: String) -> Bool {
        if UploadedEmoji.isKey(key) { return UploadedEmoji.isListed(String(key.dropFirst(3))) }
        return CustomReaction.isCustom(key)
    }

    /// The most custom emoji in one bubble that get a moving view (`CustomEmojiGlyphs`); past it a
    /// missing still keeps its alt emoji rather than a blank.
    static let movingPerBubble = 40

    /// ⛔ THE ONE RECT A CUSTOM EMOJI TAKES IN A LINE OF `font` (owner 2026-11-29, channel post
    /// "⚡Fariin is evolving / More updates soon 🔥": the second line vanished and the 🔥 sat on the
    /// time row, or the pictures floated half a line above the words). Bubble attachments reached the
    /// label with EMPTY bounds (build 1274 log `tk1:size 0x0`); an attachment with empty bounds is laid
    /// out at the picture's own size ON the baseline, about 4 pt taller than a measured line, so a
    /// 3-line post measured at 61 pt needs about 69 and the label drops its last line, and anything
    /// placed from the measured rects lands off by that much. Now every place (the bubble's
    /// measure, the label's draw, the moving views, the field) takes THIS rect, from
    /// `EmojiAttachment`, which answers it to TextKit 1 and 2 itself instead of trusting `bounds`.
    /// Centred on the capital letters (as `CustomReaction.pillText`), then kept inside the font's own
    /// ascent and descent so a line holding an emoji is exactly as tall as one without.
    static func emojiBounds(for font: UIFont) -> CGRect {
        let side = Self.side(for: font)
        var y = (font.capHeight - side) / 2
        if y + side > font.ascender { y = font.ascender - side }
        if y < font.descender { y = font.descender }
        return CGRect(x: 0, y: y, width: side, height: side)
    }

    /// A custom emoji's attachment: its rect is fixed (`emojiBounds`) and handed to TextKit 1, TextKit 2
    /// and string drawing by the attachment itself, so the measure and the label's draw can never take
    /// two different sizes or baselines for it.
    final class EmojiAttachment: NSTextAttachment {
        /// Empty only on one rebuilt from an archive (no init sets it then): it falls back to `bounds`.
        var emojiRect: CGRect = .zero

        static func make(image: UIImage?, rect: CGRect) -> EmojiAttachment {
            let a = EmojiAttachment(data: nil, ofType: nil)
            a.image = image
            a.emojiRect = rect
            a.bounds = rect
            return a
        }

        override func attachmentBounds(for textContainer: NSTextContainer?, proposedLineFragment lineFrag: CGRect,
                                       glyphPosition position: CGPoint, characterIndex charIndex: Int) -> CGRect {
            if emojiRect.width > 0 { return emojiRect }
            return super.attachmentBounds(for: textContainer, proposedLineFragment: lineFrag,
                                          glyphPosition: position, characterIndex: charIndex)
        }

        override func attachmentBounds(for attributes: [NSAttributedString.Key: Any], location: any NSTextLocation,
                                       textContainer: NSTextContainer?, proposedLineFragment: CGRect,
                                       position: CGPoint) -> CGRect {
            if emojiRect.width > 0 { return emojiRect }
            return super.attachmentBounds(for: attributes, location: location, textContainer: textContainer,
                                          proposedLineFragment: proposedLineFragment, position: position)
        }
    }

    /// True when `s` holds at least one custom emoji character.
    static func hasEmoji(_ s: NSAttributedString) -> Bool {
        guard s.length > 0, (s.string as NSString).range(of: "\u{FFFC}").location != NSNotFound else { return false }
        var found = false
        s.enumerateAttribute(keyAttribute, in: NSRange(location: 0, length: s.length)) { v, _, stop in
            if v is String { found = true; stop.pointee = true }
        }
        return found
    }

    /// The size a bubble's body label (`MessageRowView.bodyLabel`: any number of lines, word wrapping,
    /// no line-break strategy) really lays `s` out in at `width`. Words with custom emoji are measured
    /// this way too (`BubbleText.size`), so the label's frame is never shorter than what it draws.
    /// Main thread only (a UILabel); nil elsewhere.
    static func labelSize(_ s: NSAttributedString, width: CGFloat) -> CGSize? {
        guard Thread.isMainThread, s.length > 0 else { return nil }
        let w = max(1, width)
        return MainActor.assumeIsolated { () -> CGSize in
            let l = sizer
            l.attributedText = s
            let fit = l.sizeThatFits(CGSize(width: w, height: .greatestFiniteMagnitude))
            l.attributedText = nil
            return fit
        }
    }
    @MainActor private static let sizer: UILabel = {
        let l = UILabel()
        l.numberOfLines = 0
        l.lineBreakMode = .byWordWrapping
        l.lineBreakStrategy = []
        return l
    }()

    /// One attachment character carrying `attrs` (font, colour) plus the key.
    static func attachment(_ key: String, image: UIImage, font: UIFont,
                           attrs: [NSAttributedString.Key: Any], pending: Bool = false) -> NSAttributedString {
        let a = EmojiAttachment.make(image: image, rect: emojiBounds(for: font))
        let s = NSMutableAttributedString(attachment: a)
        var all = attrs
        all[.attachment] = a
        all[keyAttribute] = key
        if pending { all[pendingAttribute] = true }
        all[.font] = font
        s.setAttributes(all, range: NSRange(location: 0, length: s.length))
        return s
    }

    /// Puts each custom emoji in `out` as its picture, right to left so earlier ranges stay true.
    /// Returns the spans that were replaced (ascending, in the ORIGINAL positions) so callers can move
    /// their own ranges with `moved`. A span whose picture is not here yet keeps its alt emoji.
    /// ⛔ `cachedOnly` (the bubble's words, deep check 2026-11-29: rows are planned on the main thread
    /// in the height and configure passes, and each first-seen emoji ran rlottie there, which hitched
    /// the chat open and the scroll): only cached stills are used. A miss takes its place as the
    /// clear `placeholder` (same size, so the plan is final), its still is drawn off the main
    /// thread, and the moving view laid over it (`CustomEmojiGlyphs`) shows it when it is in, an
    /// uploaded one when its file lands. Only for words that get those views (the bubble's body
    /// label, at most `movingPerBubble` of them); past that, or for one removed from the panel, the
    /// alt emoji stays.
    @discardableResult
    static func inline(_ out: NSMutableAttributedString, links: [TextLink], font: UIFont,
                       cachedOnly: Bool = false) -> [NSRange] {
        let n = out.length
        var done: [NSRange] = []
        var lastStart = Int.max
        var missing: [CGFloat: [String]] = [:]
        let ordered = spans(links).sorted(by: { $0.range.location > $1.range.location })
        for (i, s) in ordered.enumerated() {
            let r = s.range
            guard r.location >= 0, r.length > 0, NSMaxRange(r) <= n, NSMaxRange(r) <= lastStart else { continue }
            let f = (out.attribute(.font, at: r.location, effectiveRange: nil) as? UIFont) ?? font
            let sd = Self.side(for: f)
            let img: UIImage
            var pending = false
            if !cachedOnly {
                guard let drawn = still(s.key, side: sd) else { continue }
                img = drawn
            } else if let hit = cachedStill(s.key, side: sd) {
                img = hit
            } else {
                // Its place in reading order (`ordered` runs right to left).
                guard ordered.count - 1 - i < movingPerBubble, canArrive(s.key) else { continue }
                missing[sd, default: []].append(s.key)
                img = placeholder(side: sd)
                pending = true
            }
            let attrs = out.attributes(at: r.location, effectiveRange: nil)
            out.replaceCharacters(in: r, with: attachment(s.key, image: img, font: f, attrs: attrs, pending: pending))
            done.append(r)
            lastStart = r.location
        }
        for (side, keys) in missing { renderStills(keys, side: side) {} }
        return Array(done.reversed())
    }

    /// A range in the original words, moved onto the text after `inline` replaced `spans` (each became
    /// one character). Nil when nothing of it is left.
    static func moved(_ r: NSRange, spans: [NSRange]) -> NSRange? {
        guard !spans.isEmpty else { return r }
        func at(_ p: Int, end: Bool) -> Int {
            var shift = 0
            for s in spans {
                if NSMaxRange(s) <= p { shift += s.length - 1; continue }
                if s.location < p { return s.location - shift + (end ? 1 : 0) }   // inside one
                break
            }
            return p - shift
        }
        let a = at(r.location, end: false), b = at(NSMaxRange(r), end: true)
        return b > a ? NSRange(location: a, length: b - a) : nil
    }

    /// Jumbo (owner 2026-11-28, like the reference app): a message made of 1 to 3 custom emoji and
    /// nothing else but spaces. The custom ones, in order, else nil.
    static func jumbo(_ text: String, links: [TextLink]) -> [TextLink]? {
        let es = spans(links)
        guard (1...3).contains(es.count) else { return nil }
        let ns = text as NSString
        var covered = IndexSet()
        for e in es where NSMaxRange(e.range) <= ns.length {
            covered.insert(integersIn: e.range.location..<NSMaxRange(e.range))
        }
        for i in 0..<ns.length where !covered.contains(i) {
            guard let u = UnicodeScalar(ns.character(at: i)), CharacterSet.whitespacesAndNewlines.contains(u) else { return nil }
        }
        return links.filter { isMarker($0.url) }
    }

    /// The field's words as they are sent: each attachment character becomes the alt emoji.
    static func plain(_ a: NSAttributedString) -> String {
        guard a.length > 0, a.string.contains("\u{FFFC}") else { return a.string }
        let out = NSMutableString(string: a.string)
        a.enumerateAttribute(keyAttribute, in: NSRange(location: 0, length: a.length)) { v, r, _ in
            guard v is String else { return }
            for i in r.location..<NSMaxRange(r) where out.character(at: i) == 0xFFFC {
                out.replaceCharacters(in: NSRange(location: i, length: 1), with: alt)
            }
        }
        return out as String
    }

    /// The custom emoji in the field: each attachment character that carries a key.
    static func fieldLinks(_ a: NSAttributedString) -> [TextLink] {
        guard a.length > 0, a.string.contains("\u{FFFC}") else { return [] }
        let ns = a.string as NSString
        var out: [TextLink] = []
        a.enumerateAttribute(keyAttribute, in: NSRange(location: 0, length: a.length)) { v, r, _ in
            guard let k = v as? String, CustomReaction.isCustom(k) else { return }
            for i in r.location..<NSMaxRange(r) where ns.character(at: i) == 0xFFFC {
                out.append(link(at: i, key: k))
            }
        }
        return out
    }
}

/// ⛔ WHO MAY PUT CUSTOM EMOJI IN TEXT (owner 2026-11-28): "Nobody else gets this feature: only admin
/// @v; disabled for all other users." One switch, read by the sticker panel (the Emoji tab) and the
/// field. True only when the signed-in account is @v. The check is the same uid hash the Custom
/// reactions tab uses (`CustomReaction.canChoose`), so the binary still carries no real user id.
enum CustomEmojiAccess {
    @MainActor static var enabled: Bool { CustomReaction.canChoose }
}

/// Recently used custom emoji on this phone, newest first (the Emoji tab's first row).
enum CustomEmojiRecents {
    private static let key = "customEmoji.recents.v1"
    static var all: [String] {
        (UserDefaults.standard.stringArray(forKey: key) ?? []).filter { CustomReaction.isCustom($0) }
    }
    static func use(_ k: String) {
        var list = all.filter { $0 != k }
        list.insert(k, at: 0)
        UserDefaults.standard.set(Array(list.prefix(24)), forKey: key)
    }
}
