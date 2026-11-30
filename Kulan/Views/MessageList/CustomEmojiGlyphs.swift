import UIKit

// ⛔ CUSTOM EMOJI MOVE IN BUBBLES (owner 2026-11-28: "when I send custom emoji it is not running,
// fix"). `CustomEmojiText.inline` puts each custom emoji in the bubble's words as a still picture
// (an attachment character), so the words measure, wrap and copy as before. That stays: it is what
// sizes the bubble. On top of it, the row view lays one small moving view over each emoji's place
// in the label (`CustomEmojiGlyphs.apply`), the way the reference app overlays its inline emoji
// layers on the text layout.
//
// WHY THE LABEL'S PICTURE IS SWAPPED FOR A CLEAR ONE: a frame of the animation is mostly see-through,
// so the still under it would show through and the emoji would look doubled. The clear picture has
// the SAME bounds, so the words lay out exactly as measured. The moving view starts on that same
// still (the fullest frame, `TGSDoc.fullestStill`), so nothing blinks while its first frame draws.
//
// SMOOTH SCROLLING:
//   • frames come from the sticker engine (`TGSPlayer`): drawn off the main thread, ONE parsed file
//     and one frame cache per emoji and size, shared by every copy on screen (and the reactions).
//   • at most `CustomEmojiMotion.limit` move at once in the whole app; the rest hold their still and
//     take a free slot when one opens.
//   • a view moves only while its row is on screen (willDisplay / didEndDisplaying through
//     `MessageRowView.setMediaOnScreen`) and in a window; a recycled row parks its views.
//   • Reduce Motion: none move; each shows the still.

/// One custom emoji drawn over its place in a bubble's words.
final class CustomEmojiGlyphView: UIView {
    private let player = TGSPlayer()
    /// The label's own (fitted) still, at the box's place in this canvas, while the canvas still
    /// is not drawn yet: the emoji is never blank in between (the label's copy is cleared).
    private let fallbackLayer = CALayer()
    private(set) var key = ""
    private var still: CGImage?
    private var laidOutSize: CGSize = .zero
    /// Holds a slot in `CustomEmojiMotion`.
    fileprivate var moving = false

    /// False while the row is off screen.
    var onScreen = true {
        didSet { if onScreen != oldValue { refresh() } }
    }

    /// Whether it should be moving now (a slot permitting).
    fileprivate var wantsMotion: Bool {
        !key.isEmpty && window != nil && onScreen && !isHidden && superview?.isHidden != true
            && player.source != nil && !UIAccessibility.isReduceMotionEnabled
    }

    private var landedObserver: NSObjectProtocol?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        fallbackLayer.contentsGravity = .resizeAspect
        layer.addSublayer(fallbackLayer)
        layer.addSublayer(player)
        CustomEmojiMotion.register(self)
        // An uploaded emoji (cu_) whose file was not here when the words were planned (deep check
        // 2026-11-29: the bubble kept a blank / still star): play it and draw its still when it lands.
        landedObserver = NotificationCenter.default.addObserver(
            forName: UploadedEmoji.landed, object: nil, queue: .main) { [weak self] note in
            guard let self, let id = note.object as? String, self.key == "cu_" + id else { return }
            self.load()
            if self.still == nil { self.fetchStill() }
            self.refresh()
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    deinit { if let landedObserver { NotificationCenter.default.removeObserver(landedObserver) } }

    /// `still` is the picture the label had there; it shows until (and whenever) it is not moving.
    /// `fallback` (the label's fitted still, at `fallbackRect` in this view) shows only while
    /// `still` is nil, until the canvas still is drawn.
    func show(_ key: String, still: UIImage?, fallback: UIImage? = nil, fallbackRect: CGRect = .zero) {
        isHidden = false
        if key != self.key {
            stop()
            player.clear()
            self.key = key
        }
        self.still = still?.cgImage
        setFallback(still == nil ? fallback?.cgImage : nil, rect: fallbackRect)
        if !moving || !player.hasFrame { showStill() }
        if still == nil { fetchStill() }
        load()
        refresh()
    }

    private func setFallback(_ image: CGImage?, rect: CGRect) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fallbackLayer.contents = image
        if image != nil { fallbackLayer.frame = rect }
        CATransaction.commit()
    }

    /// The still, drawn off the main thread (the plan only used cached ones, `CustomEmojiText.inline`
    /// `cachedOnly`), shown when it is in unless a frame of the loop is already up.
    private func fetchStill() {
        // The view is `CustomEmojiText.drawnRect` (whole points): its still is the whole canvas at
        // that side, the way the player draws the loop's frames.
        let k = key, side = bounds.width.rounded()
        guard !k.isEmpty, side > 0 else { return }
        CustomEmojiText.renderStills([k], side: side, canvas: true) { [weak self] in
            guard let self, self.key == k, self.still == nil,
                  let img = CustomEmojiText.cachedCanvasStill(k, side: side) else { return }
            self.still = img.cgImage
            self.setFallback(nil, rect: .zero)
            if !self.moving || !self.player.hasFrame { self.showStill() }
        }
    }

    /// A recycled row, or one with fewer emoji: out of the way, nothing playing.
    func park() {
        stop()
        player.clear()
        key = ""
        still = nil
        setFallback(nil, rect: .zero)
        isHidden = true
    }

    private func load() {
        guard !key.isEmpty, bounds.width > 0, let url = CustomReaction.url(key) else { return }
        let scale = window?.screen.scale ?? UIScreen.main.scale
        // Same engine key as the reactions ("cr:"), so a reaction and a bubble of one emoji share
        // the parsed file; frames are shared per pixel size.
        player.set(key: "cr:\(key)", source: .file(url), pixelBox: Int(bounds.width * scale), step: 1)
    }

    private func showStill() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.contents = still
        CATransaction.commit()
    }

    fileprivate func refresh() {
        if wantsMotion { CustomEmojiMotion.request(self) } else {
            if !key.isEmpty, !isHidden {
                CEMODiag.log("still key=\(key.suffix(8)) win=\(window != nil) on=\(onScreen) src=\(player.source != nil) w=\(Int(bounds.width)) rm=\(UIAccessibility.isReduceMotionEnabled)")
            }
            stop()
        }
    }

    /// Called by `CustomEmojiMotion` when it hands this view a slot.
    fileprivate func begin() {
        moving = true
        CEMODiag.log("begin key=\(key.suffix(8)) box=\(player.pixelBox)")
        let k = key
        // The loop's first frame covers the label's fitted still: take the still away then, or it
        // shows behind the moving frames when the canvas still never arrived.
        player.onFirstFrame = { [weak self] in
            CEMODiag.log("frame key=\(k.suffix(8))")
            DispatchQueue.main.async { if let self, self.key == k { self.setFallback(nil, rect: .zero) } }
        }
        player.play()
    }

    private func stop() {
        CustomEmojiMotion.leave(self)
        guard moving else { return }
        moving = false
        player.pause()
        // Rest on the good still, not wherever the loop happened to be (owner 2026-11-28).
        showStill()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { load() }
        refresh()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != laidOutSize else { return }
        laidOutSize = bounds.size
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        player.frame = bounds
        CATransaction.commit()
        load()
        refresh()
    }
}

/// The app-wide cap on moving custom emoji (owner 2026-11-28): a chat full of them must not make
/// every one of them draw frames. Views beyond the cap hold their still and wait for a slot.
@MainActor
enum CustomEmojiMotion {
    static let limit = 12
    private static let playing = NSHashTable<CustomEmojiGlyphView>.weakObjects()
    private static let waiting = NSHashTable<CustomEmojiGlyphView>.weakObjects()
    /// Every live view, so a Reduce Motion change reaches the ones it had stopped too.
    private static let known = NSHashTable<CustomEmojiGlyphView>.weakObjects()
    private static var observing = false

    fileprivate static func register(_ v: CustomEmojiGlyphView) {
        observeSettings()
        known.add(v)
    }

    fileprivate static func request(_ v: CustomEmojiGlyphView) {
        observeSettings()
        if playing.contains(v) { return }
        if playing.allObjects.count < limit {
            waiting.remove(v)
            playing.add(v)
            v.begin()
        } else {
            waiting.add(v)
        }
    }

    /// `v` stops moving (or never got to): its slot, if it had one, goes to a waiting view.
    fileprivate static func leave(_ v: CustomEmojiGlyphView) {
        waiting.remove(v)
        guard playing.contains(v) else { return }
        playing.remove(v)
        promote()
    }

    private static func promote() {
        while playing.allObjects.count < limit {
            guard let next = waiting.allObjects.first else { return }
            waiting.remove(next)
            if next.wantsMotion {
                playing.add(next)
                next.begin()
            }
        }
    }

    /// Reduce Motion turned on or off while the chat is open: every view looks again.
    private static func observeSettings() {
        guard !observing else { return }
        observing = true
        NotificationCenter.default.addObserver(
            forName: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                for v in CustomEmojiMotion.known.allObjects { v.refresh() }
            }
        }
    }
}

/// The moving emoji of one bubble's words. Owned by `MessageRowView`, which hands it the words and
/// the label after the label's frame is set.
@MainActor
final class CustomEmojiGlyphs {
    private var views: [CustomEmojiGlyphView] = []
    private var onScreen = true
    /// More than this in one message keep their still (a wall of emoji).
    private static let perBubble = CustomEmojiText.movingPerBubble

    /// The last words and label `apply` worked on, so an unplaced emoji whose still was drawn off
    /// the main thread can be put into the label once it is in (never left a blank).
    private weak var lastAttr: NSAttributedString?
    private weak var lastLabel: UILabel?
    /// The stills already asked for these words (`askedWords`), as "side|key": the re-apply after
    /// `renderStills` asks each one at most once, so a still that cannot be drawn (a broken file)
    /// does not set off a draw, re-apply, draw loop.
    private weak var askedWords: NSAttributedString?
    private var askedStills: Set<String> = []

    func setOnScreen(_ on: Bool) {
        onScreen = on
        for v in views where !v.isHidden { v.onScreen = on }
    }

    func reset() { views.forEach { $0.park() } }

    /// Lays the moving emoji over `label` (its frame already set) and returns the words to give the
    /// label: each custom emoji covered by a moving view has its picture swapped for a clear one of
    /// the same size. Words without custom emoji come back untouched, and all views are parked.
    func apply(_ attr: NSAttributedString, to label: UILabel) -> NSAttributedString {
        var items: [(index: Int, key: String, attachment: NSTextAttachment)] = []
        if attr.length > 0, (attr.string as NSString).range(of: "\u{FFFC}").location != NSNotFound {
            var keyed = 0, attached = 0, pictured = 0, own = 0
            var rawBounds = ""   // the first attachment's own `bounds`, to see if they survive to here
            attr.enumerateAttribute(CustomEmojiText.keyAttribute, in: NSRange(location: 0, length: attr.length)) { v, r, stop in
                guard let k = v as? String else { return }
                for i in r.location..<NSMaxRange(r) {
                    keyed += 1
                    guard items.count < Self.perBubble else { stop.pointee = true; return }
                    // Any attachment carrying the key (build 1272 logged nothing at all): when its
                    // picture is not readable through `image`, the still comes from the key itself.
                    if let a = attr.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment {
                        attached += 1
                        if a.image != nil { pictured += 1 }
                        if a is CustomEmojiText.EmojiAttachment { own += 1 }
                        if rawBounds.isEmpty {
                            rawBounds = "\(Int(a.bounds.minY))/\(Int(a.bounds.width))x\(Int(a.bounds.height))"
                        }
                        items.append((i, k, a))
                    }
                }
            }
            CEMODiag.log("enter w=\(Int(label.bounds.width)) keyed=\(keyed) attached=\(attached) pictured=\(pictured) own=\(own) raw=\(rawBounds)")
        }
        if label.bounds.width <= 0 { items = [] }
        lastAttr = attr
        lastLabel = label
        if askedWords !== attr {
            askedWords = attr
            askedStills = []
        }
        guard !items.isEmpty else { reset(); return attr }

        let rects = Self.rects(attr, at: items.map { $0.index }, in: label.bounds.size)
        CEMODiag.log("apply items=\(items.count) placed=\(rects.compactMap { $0 }.count) label=\(Int(label.bounds.width))x\(Int(label.bounds.height))")
        let out = NSMutableAttributedString(attributedString: attr)
        var used = 0
        var unplacedMisses: [CGFloat: [String]] = [:]
        for (n, it) in items.enumerated() {
            let placeholder = (attr.attribute(CustomEmojiText.pendingAttribute, at: it.index, effectiveRange: nil) as? Bool) == true
            let side = max(1, Self.drawnBounds(it.attachment).width)
            guard let r = rects[n] else {
                // Not placed: the label keeps drawing its still, the real one if the plan held a blank.
                if placeholder {
                    if let img = CustomEmojiText.cachedStill(it.key, side: side) {
                        let real = CustomEmojiText.EmojiAttachment.make(image: img, rect: Self.drawnBounds(it.attachment))
                        out.addAttribute(.attachment, value: real, range: NSRange(location: it.index, length: 1))
                    } else if askedStills.insert("\(Int(side))|\(it.key)").inserted {
                        // Not cached yet (or evicted): drawn off main, then these words go in again.
                        // Once per still for these words; a second miss keeps the blank.
                        unplacedMisses[side, default: []].append(it.key)
                    }
                }
                continue
            }
            let v: CustomEmojiGlyphView
            if used < views.count { v = views[used] } else { v = CustomEmojiGlyphView(); views.append(v) }
            used += 1
            if v.superview !== label { v.removeFromSuperview(); label.addSubview(v) }
            // The art's whole canvas, bigger than the box and on its centre (`CustomEmojiText.artZoom`,
            // owner 2026-11-30: the emoji were smaller than the words).
            let drawn = CustomEmojiText.drawnRect(r)
            v.frame = drawn
            v.onScreen = onScreen
            // Never rlottie here on main: the cached canvas still, else the view draws it off the
            // main thread (`CustomEmojiGlyphView.fetchStill`). Not the label's picture: that one is
            // fitted to the box (`CustomEmojiText.fitted`), so it would show zoomed in this frame.
            // Until that canvas still is drawn, the label's own still (the one about to be cleared
            // below) stands in at the box's place, so the emoji never draws blank.
            let labelStill = placeholder ? CustomEmojiText.cachedStill(it.key, side: side)
                : (it.attachment.image ?? CustomEmojiText.cachedStill(it.key, side: side))
            v.show(it.key, still: CustomEmojiText.cachedCanvasStill(it.key, side: drawn.width),
                   fallback: labelStill, fallbackRect: r.offsetBy(dx: -drawn.minX, dy: -drawn.minY))
            // Clear, at the size it is drawn: the bounds may not survive to the label (see
            // `drawnBounds`), and then a 1 pt image would close the words up.
            let blank = CustomEmojiText.EmojiAttachment.make(image: CustomEmojiText.placeholder(side: side),
                                                             rect: Self.drawnBounds(it.attachment))
            out.addAttribute(.attachment, value: blank, range: NSRange(location: it.index, length: 1))
        }
        for v in views.dropFirst(used) { v.park() }
        for (side, keys) in unplacedMisses {
            CustomEmojiText.renderStills(keys, side: side) { [weak self, weak attr, weak label] in
                // Only if the label still shows these same words.
                guard let self, let attr, let label, self.lastAttr === attr, self.lastLabel === label,
                      label.window != nil else { return }
                label.attributedText = self.apply(attr, to: label)
            }
        }
        return out
    }

    /// Where each attachment character at `indices` is drawn in a label of `size` with these words.
    /// Three ways, each one taking only what the one before could not place (build 1273 logged
    /// `placed=0` for every emoji from the first way alone, with no word of which test refused it):
    ///   1. TextKit 1, laid out the way the bubble measures them (no line padding, word wrapping);
    ///   2. TextKit 2, the engine the label itself draws with on this system;
    ///   3. for words on ONE line only, the width of the words before it, centred in the label.
    /// The answer is kept per words and size (`placedCache`), so a row configured again while the
    /// list scrolls does not lay the words out again.
    /// ⛔ THE SIZE THE LABEL REALLY DRAWS THE EMOJI AT (build 1274 device log: `tk1:size 0x0` for
    /// every emoji, so nothing was ever placed). The bubble's attachments reach here with EMPTY
    /// `bounds`; TextKit then draws the picture at its own size, sitting on the baseline. So an empty
    /// `bounds` means: the image's size, origin (0, 0). Used for placing, for the clear stand-in (which
    /// must keep the same size or the words would move) and for the still's side.
    /// Since 2026-11-29 every custom emoji is an `EmojiAttachment`, whose fixed rect is what TextKit
    /// and the label lay out (it answers `attachmentBounds` itself), so that rect is read first.
    static func drawnBounds(_ a: NSTextAttachment) -> CGRect {
        if let e = a as? CustomEmojiText.EmojiAttachment, e.emojiRect.width > 0, e.emojiRect.height > 0 {
            return e.emojiRect
        }
        let b = a.bounds
        if b.width > 0, b.height > 0 { return b }
        let img = a.image ?? a.image(forBounds: .zero, textContainer: nil, characterIndex: 0)
        guard let sz = img?.size, sz.width > 0, sz.height > 0 else { return b }
        return CGRect(origin: .zero, size: sz)
    }

    private static func rects(_ s: NSAttributedString, at indices: [Int], in size: CGSize) -> [CGRect?] {
        if let hit = placedCache.first(where: { $0.words === s && $0.size == size && $0.indices == indices }) {
            return hit.rects
        }
        var why: [String] = []
        // The label centres its words in its frame by ITS OWN layout's height, so the moving views
        // are shifted by that same amount (not by TextKit 1's height, which can differ by a line).
        let drawn = CustomEmojiText.labelSize(s, width: size.width)
        if let d = drawn, ceil(d.height) > size.height + 0.5 {
            // The label cannot draw every line in the frame the row was measured for.
            CEMODiag.log("clip measured=\(Int(size.height)) drawn=\(Int(ceil(d.height))) w=\(Int(size.width)) n=\(indices.count)", always: true)
        }
        let labelH = drawn.map { ceil($0.height) }
        var out = textKit1(s, at: indices, in: size, labelH: labelH, why: &why)
        let one = out.compactMap { $0 }.count
        if out.contains(where: { $0 == nil }) {
            let two = textKit2(s, at: indices, in: size, labelH: labelH, why: &why)
            out = zip(out, two).map { $0 ?? $1 }
        }
        let upToTwo = out.compactMap { $0 }.count
        if out.contains(where: { $0 == nil }) {
            let three = oneLine(s, at: indices, in: size, why: &why)
            out = zip(out, three).map { $0 ?? $1 }
        }
        CEMODiag.log("rects n=\(indices.count) tk1=\(one) tk2=\(upToTwo - one) line=\(out.compactMap { $0 }.count - upToTwo) why=\(why.prefix(3).joined(separator: ";"))")
        placedCache.append((s, size, indices, out))
        if placedCache.count > 64 { placedCache.removeFirst(placedCache.count - 64) }
        return out
    }

    /// The last answers of `rects`. Holding the words keeps their identity unique while they are
    /// here; the row plans (`RowPlanStore`) hand the same words object to every configure.
    private static var placedCache: [(words: NSAttributedString, size: CGSize, indices: [Int], rects: [CGRect?])] = []

    /// A rect for an attachment whose top-left is `origin` in the label, if it is inside it.
    private static func fit(_ origin: CGPoint, _ b: CGRect, _ size: CGSize, _ tag: String, _ why: inout [String]) -> CGRect? {
        let r = CGRect(x: origin.x, y: origin.y, width: b.width, height: b.height)
        guard r.width > 0, r.height > 0, origin.x.isFinite, origin.y.isFinite else {
            why.append("\(tag):size \(Int(b.width))x\(Int(b.height))")
            return nil
        }
        guard r.minY < size.height, r.maxY > 0, r.minX < size.width + 1 else {
            why.append("\(tag):out \(Int(r.minX)),\(Int(r.minY)) in \(Int(size.width))x\(Int(size.height))")
            return nil
        }
        return r
    }

    private static func textKit1(_ s: NSAttributedString, at indices: [Int], in size: CGSize,
                                 labelH: CGFloat?, why: inout [String]) -> [CGRect?] {
        let storage = NSTextStorage(attributedString: s)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: CGSize(width: max(1, size.width), height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.lineBreakMode = .byWordWrapping
        lm.addTextContainer(tc)
        lm.ensureLayout(for: tc)
        let usedHeight = labelH ?? lm.usedRect(for: tc).height
        let dy = max(0, ((size.height - usedHeight) / 2).rounded(.down))
        var out: [CGRect?] = []
        for i in indices {
            guard i < storage.length,
                  let a = storage.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment else {
                why.append("tk1:noatt \(i)/\(storage.length)")
                out.append(nil)
                continue
            }
            let g = lm.glyphIndexForCharacter(at: i)
            guard g < lm.numberOfGlyphs else {
                why.append("tk1:glyph \(g)/\(lm.numberOfGlyphs)")
                out.append(nil)
                continue
            }
            var lineGlyphs = NSRange()
            let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: &lineGlyphs)
            let loc = lm.location(forGlyphAt: g)
            let b = Self.drawnBounds(a)
            // ⛔ THE LINE'S BASELINE, NOT THE ATTACHMENT'S OWN Y (owner 2026-11-29, build 1278: every
            // custom emoji sat ~4 pt under the words). Since the emoji rect reaches 4 pt below the
            // baseline (`emojiBounds`, minY -4), the attachment glyph's own location no longer gives
            // the line's baseline. A plain letter on the same line does; a line of only emoji takes
            // it from the font (the line is as tall as the taller of the font and the picture).
            let baseline = Self.lineBaseline(lm, storage, lineGlyphs)
                ?? Self.fontBaseline(storage, at: i, b)
            if out.isEmpty { CEMODiag.log("base own=\(String(format: "%.1f", loc.y)) line=\(String(format: "%.1f", baseline)) minY=\(Int(b.minY))") }
            // An attachment sits with its bounds' origin on the baseline, y up: its top is `maxY` above.
            out.append(fit(CGPoint(x: frag.minX + loc.x, y: frag.minY + baseline - b.maxY + dy), b, size, "tk1", &why))
        }
        return out
    }

    /// The baseline of a line, from its first glyph that is not an attachment (in the fragment).
    private static func lineBaseline(_ lm: NSLayoutManager, _ storage: NSTextStorage, _ glyphs: NSRange) -> CGFloat? {
        guard glyphs.length > 0 else { return nil }
        for g in glyphs.location..<NSMaxRange(glyphs) {
            let c = lm.characterIndexForGlyph(at: g)
            guard c < storage.length else { continue }
            if storage.attribute(.attachment, at: c, effectiveRange: nil) != nil { continue }
            let ch = (storage.string as NSString).character(at: c)
            if ch == 0x0A || ch == 0x0D || ch == 0x2028 || ch == 0x2029 { continue }
            return lm.location(forGlyphAt: g).y
        }
        return nil
    }

    /// A line of only emoji: its baseline sits as far down as the taller of the font's ascent and
    /// the picture's height above the baseline.
    private static func fontBaseline(_ storage: NSTextStorage, at i: Int, _ b: CGRect) -> CGFloat {
        let font = (storage.attribute(.font, at: i, effectiveRange: nil) as? UIFont) ?? UIFont.preferredFont(forTextStyle: .body)
        return max(font.ascender, b.maxY)
    }

    private static func textKit2(_ s: NSAttributedString, at indices: [Int], in size: CGSize,
                                 labelH: CGFloat?, why: inout [String]) -> [CGRect?] {
        let content = NSTextContentStorage()
        let tlm = NSTextLayoutManager()
        content.addTextLayoutManager(tlm)
        let tc = NSTextContainer(size: CGSize(width: max(1, size.width), height: 0))   // 0 = no limit
        tc.lineFragmentPadding = 0
        tc.lineBreakMode = .byWordWrapping
        tlm.textContainer = tc
        content.attributedString = s
        tlm.ensureLayout(for: tlm.documentRange)
        let usedHeight = labelH ?? tlm.usageBoundsForTextContainer.height
        let dy = max(0, ((size.height - usedHeight) / 2).rounded(.down))
        let start = content.documentRange.location
        var out: [CGRect?] = []
        for i in indices {
            guard i < s.length, let a = s.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment,
                  let from = content.location(start, offsetBy: i), let to = content.location(from, offsetBy: 1),
                  let range = NSTextRange(location: from, end: to) else {
                why.append("tk2:range \(i)")
                out.append(nil)
                continue
            }
            var segFrame: CGRect?
            var segBaseline: CGFloat = 0
            tlm.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, baseline, _ in
                segFrame = frame
                segBaseline = baseline
                return false
            }
            guard let f = segFrame else {
                why.append("tk2:noseg \(i)")
                out.append(nil)
                continue
            }
            let b = Self.drawnBounds(a)
            // `baseline` is measured down from the segment's top.
            out.append(fit(CGPoint(x: f.minX, y: f.minY + segBaseline - b.maxY + dy), b, size, "tk2", &why))
        }
        return out
    }

    /// Words that fit on one line: each emoji sits after the width of the words before it, centred
    /// on the label's height (an attachment centred on the capitals is within a point of that).
    private static func oneLine(_ s: NSAttributedString, at indices: [Int], in size: CGSize,
                                why: inout [String]) -> [CGRect?] {
        let opts: NSStringDrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let huge = CGSize(width: 100_000, height: 100_000)
        let whole = s.boundingRect(with: huge, options: opts, context: nil)
        guard !s.string.contains("\n"), whole.width <= size.width + 1 else {
            why.append("line:wraps \(Int(whole.width))>\(Int(size.width))")
            return indices.map { _ in nil }
        }
        var out: [CGRect?] = []
        for i in indices {
            guard i < s.length, let a = s.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment else {
                why.append("line:noatt")
                out.append(nil)
                continue
            }
            let before: CGFloat = i == 0 ? 0
                : s.attributedSubstring(from: NSRange(location: 0, length: i)).boundingRect(with: huge, options: opts, context: nil).width
            let b = Self.drawnBounds(a)
            out.append(fit(CGPoint(x: before.rounded(), y: ((size.height - b.height) / 2).rounded()), b, size, "line", &why))
        }
        return out
    }
}

/// ⛔ CUSTOM EMOJI MOVE IN THE COMPOSER TOO (2026-11-29): the field held them as stills while the
/// sent bubble moved them. The field's words are NOT touched: each custom emoji stays the same still
/// attachment character (copy, paste, undo, autocorrect and sending read exactly what they did).
/// One `CustomEmojiGlyphView` is laid over each still, placed from the field's OWN layout (TextKit 2,
/// the engine the field draws with; `layoutManager` is never read, that would switch the field to
/// TextKit 1). The views live in one container in the field's content space, so a scroll moves them
/// with the words at no cost.
///   • placed again only after an edit of the words (`didProcessEditing`) or a width change, in the
///     field's next layout pass; a scroll only re-checks which views are inside the visible part.
///   • the still stays under its moving view (it is the loop's fullest frame, the same picture), since
///     hiding it would mean changing the field's attachments.
///   • at most `perField` views, and the app-wide `CustomEmojiMotion` cap; Reduce Motion is honoured
///     by the views themselves; `parked` (recording, GIF search) and out of window stop them all.
@MainActor
final class ComposerEmojiOverlay: NSObject {
    private weak var textView: UITextView?
    private let container = UIView()
    private var views: [CustomEmojiGlyphView] = []
    /// What the views show now, so a layout pass with nothing changed touches no view.
    private var placed: [(key: String, rect: CGRect)] = []
    private var dirty = true
    private var laidWidth: CGFloat = -1
    static let perField = 24

    /// True while the field cannot be seen (a recording covers it, GIF search took the panel).
    var parked = false {
        didSet { if parked != oldValue { updateVisibility() } }
    }

    init(_ tv: UITextView) {
        textView = tv
        super.init()
        container.isUserInteractionEnabled = false
        container.isAccessibilityElement = false
        container.accessibilityElementsHidden = true
        container.clipsToBounds = false
        tv.addSubview(container)
        NotificationCenter.default.addObserver(self, selector: #selector(wordsEdited),
                                               name: NSTextStorage.didProcessEditingNotification,
                                               object: tv.textStorage)
    }

    /// The words changed (typing, paste, undo, an emoji in or out): placed again after the field's
    /// own layout, never in the middle of the edit.
    @objc private func wordsEdited() {
        dirty = true
        textView?.setNeedsLayout()
    }

    func windowChanged() {
        dirty = true
        textView?.setNeedsLayout()
        updateVisibility()
    }

    /// From the field's `layoutSubviews`, after `super`.
    func layout() {
        guard let tv = textView else { return }
        if container.superview !== tv { tv.addSubview(container) }
        // Above the drawn words (the still must not draw over its moving copy).
        if tv.subviews.last !== container { tv.bringSubviewToFront(container) }
        let size = CGSize(width: max(tv.bounds.width, tv.contentSize.width),
                          height: max(tv.bounds.height, tv.contentSize.height))
        if container.frame != CGRect(origin: .zero, size: size) {
            container.frame = CGRect(origin: .zero, size: size)
        }
        if tv.bounds.width != laidWidth {
            laidWidth = tv.bounds.width
            dirty = true
        }
        if dirty, tv.window != nil {
            dirty = false
            place(in: tv)
        }
        updateVisibility()
    }

    private func place(in tv: UITextView) {
        let storage = tv.textStorage
        var items: [(index: Int, key: String, attachment: NSTextAttachment)] = []
        if storage.length > 0, (storage.string as NSString).range(of: "\u{FFFC}").location != NSNotFound {
            storage.enumerateAttribute(CustomEmojiText.keyAttribute,
                                       in: NSRange(location: 0, length: storage.length)) { v, r, stop in
                guard let k = v as? String else { return }
                for i in r.location..<NSMaxRange(r) {
                    guard items.count < Self.perField else { stop.pointee = true; return }
                    if let a = storage.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment {
                        items.append((i, k, a))
                    }
                }
            }
        }
        var next: [(key: String, rect: CGRect)] = []
        var stills: [UIImage?] = []
        for it in items {
            guard let box = Self.rect(at: it.index, it.attachment, in: tv) else { continue }
            // Bigger than the box, on its centre, the canvas still (as the bubbles, `apply`).
            let r = CustomEmojiText.drawnRect(box)
            next.append((it.key, r))
            stills.append(CustomEmojiText.cachedCanvasStill(it.key, side: r.width))
        }
        let same = next.count == placed.count
            && zip(next, placed).allSatisfy { $0.key == $1.key && $0.rect == $1.rect }
        guard !same else { return }
        placed = next
        for (n, p) in next.enumerated() {
            let v: CustomEmojiGlyphView
            if n < views.count { v = views[n] } else {
                v = CustomEmojiGlyphView()
                views.append(v)
                container.addSubview(v)
            }
            v.frame = p.rect
            if v.key != p.key || v.isHidden { v.show(p.key, still: stills[n]) }
        }
        for v in views.dropFirst(next.count) where !v.isHidden { v.park() }
    }

    /// Only views inside the visible part of the field (it scrolls past six lines) may move.
    private func updateVisibility() {
        guard let tv = textView else { return }
        let seen = !parked && tv.window != nil && !tv.isHidden && tv.alpha > 0.01
        let visible = tv.bounds
        for v in views where !v.isHidden {
            v.onScreen = seen && v.frame.intersects(visible)
        }
    }

    /// The still's rect in the field's content space: TextKit 2's segment of that character, the
    /// picture's bounds set on its baseline (as `CustomEmojiGlyphs.textKit2`), then the text input's
    /// own rect of the character as a fallback (centred on its line).
    private static func rect(at i: Int, _ a: NSTextAttachment, in tv: UITextView) -> CGRect? {
        let b = CustomEmojiGlyphs.drawnBounds(a)
        guard b.width > 0, b.height > 0 else { return nil }
        let inset = tv.textContainerInset
        if let tlm = tv.textLayoutManager,
           let content = tlm.textContentManager as? NSTextContentStorage,
           let from = content.location(content.documentRange.location, offsetBy: i),
           let to = content.location(from, offsetBy: 1),
           let range = NSTextRange(location: from, end: to) {
            tlm.ensureLayout(for: range)
            var seg: CGRect?
            var baseline: CGFloat = 0
            tlm.enumerateTextSegments(in: range, type: .standard, options: []) { _, frame, base, _ in
                seg = frame
                baseline = base
                return false
            }
            if let f = seg, f.minX.isFinite, f.minY.isFinite, f.height > 0 {
                // `baseline` is measured down from the segment's top; the picture's top is `maxY` above it.
                return CGRect(x: (f.minX + inset.left).rounded(), y: (f.minY + baseline - b.maxY + inset.top).rounded(),
                              width: b.width, height: b.height)
            }
        }
        guard let p0 = tv.position(from: tv.beginningOfDocument, offset: i),
              let p1 = tv.position(from: p0, offset: 1),
              let range = tv.textRange(from: p0, to: p1) else { return nil }
        let line = tv.firstRect(for: range)
        guard !line.isNull, !line.isInfinite, line.width > 0, line.minX.isFinite, line.minY.isFinite else { return nil }
        return CGRect(x: line.minX.rounded(), y: (line.midY - b.height / 2).rounded(), width: b.width, height: b.height)
    }
}

/// ⚠️ TEMPORARY (owner 2026-11-28: custom emoji still not moving on build 1271). CEMO# lines say
/// where a moving emoji stops: not placed, file not loaded, no slot, or no frame drawn. The first
/// lines flag the log for upload. Remove once the cause is found.
enum CEMODiag {
    private static var count = 0
    /// `always` lines (`clip`) have a budget of their own, so the first chat's lines cannot use it up.
    private static var alwaysCount = 0
    static func log(_ line: String, always: Bool = false) {
        if always {
            guard alwaysCount < 30 else { return }
            alwaysCount += 1
        } else {
            guard count < 60 else { return }
            count += 1
        }
        DiagLog.add("CEMO# " + line)
        if count + alwaysCount == 1 { DiagLog.flagForUpload(after: 20) }
    }
}
