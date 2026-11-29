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

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.addSublayer(player)
        CustomEmojiMotion.register(self)
    }
    required init?(coder: NSCoder) { fatalError() }

    /// `still` is the picture the label had there; it shows until (and whenever) it is not moving.
    func show(_ key: String, still: UIImage?) {
        isHidden = false
        if key != self.key {
            stop()
            player.clear()
            self.key = key
        }
        self.still = still?.cgImage
        if !moving || !player.hasFrame { showStill() }
        load()
        refresh()
    }

    /// A recycled row, or one with fewer emoji: out of the way, nothing playing.
    func park() {
        stop()
        player.clear()
        key = ""
        still = nil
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
        player.onFirstFrame = { CEMODiag.log("frame key=\(k.suffix(8))") }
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
    private static let perBubble = 40

    private static let clear: UIImage = {
        let f = UIGraphicsImageRendererFormat.default()
        f.opaque = false
        return UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: f).image { _ in }
    }()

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
            var keyed = 0, attached = 0, pictured = 0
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
                        items.append((i, k, a))
                    }
                }
            }
            CEMODiag.log("enter w=\(Int(label.bounds.width)) keyed=\(keyed) attached=\(attached) pictured=\(pictured)")
        }
        if label.bounds.width <= 0 { items = [] }
        guard !items.isEmpty else { reset(); return attr }

        let rects = Self.rects(attr, at: items.map { $0.index }, in: label.bounds.size)
        CEMODiag.log("apply items=\(items.count) placed=\(rects.compactMap { $0 }.count) label=\(Int(label.bounds.width))x\(Int(label.bounds.height))")
        let out = NSMutableAttributedString(attributedString: attr)
        var used = 0
        for (n, it) in items.enumerated() {
            guard let r = rects[n] else { continue }   // not placed: the label keeps drawing its still
            let v: CustomEmojiGlyphView
            if used < views.count { v = views[used] } else { v = CustomEmojiGlyphView(); views.append(v) }
            used += 1
            if v.superview !== label { v.removeFromSuperview(); label.addSubview(v) }
            v.frame = r
            v.onScreen = onScreen
            v.show(it.key, still: it.attachment.image
                   ?? CustomEmojiText.still(it.key, side: max(1, it.attachment.bounds.width)))
            let blank = NSTextAttachment(image: Self.clear)
            blank.bounds = it.attachment.bounds
            out.addAttribute(.attachment, value: blank, range: NSRange(location: it.index, length: 1))
        }
        for v in views.dropFirst(used) { v.park() }
        return out
    }

    /// Where each attachment character at `indices` is drawn in a label of `size` with these words:
    /// TextKit laid out the way the bubble measures them (no line padding, word wrapping), centred
    /// vertically as a UILabel centres text shorter than its frame.
    private static func rects(_ s: NSAttributedString, at indices: [Int], in size: CGSize) -> [CGRect?] {
        let storage = NSTextStorage(attributedString: s)
        let lm = NSLayoutManager()
        storage.addLayoutManager(lm)
        let tc = NSTextContainer(size: CGSize(width: max(1, size.width), height: .greatestFiniteMagnitude))
        tc.lineFragmentPadding = 0
        tc.lineBreakMode = .byWordWrapping
        lm.addTextContainer(tc)
        lm.ensureLayout(for: tc)
        let usedHeight = lm.usedRect(for: tc).height
        let dy = max(0, ((size.height - usedHeight) / 2).rounded(.down))
        return indices.map { i in
            guard i < storage.length,
                  let a = storage.attribute(.attachment, at: i, effectiveRange: nil) as? NSTextAttachment else { return nil }
            let g = lm.glyphIndexForCharacter(at: i)
            guard g < lm.numberOfGlyphs else { return nil }
            let frag = lm.lineFragmentRect(forGlyphAt: g, effectiveRange: nil)
            let loc = lm.location(forGlyphAt: g)   // the glyph's origin on its baseline, in the fragment
            let b = a.bounds
            // An attachment sits with its bounds' origin on the baseline, y up: its top is `maxY` above.
            let r = CGRect(x: frag.minX + loc.x, y: frag.minY + loc.y - b.maxY + dy, width: b.width, height: b.height)
            guard r.width > 0, r.height > 0, r.minY < size.height else { return nil }
            return r
        }
    }
}


/// ⚠️ TEMPORARY (owner 2026-11-28: custom emoji still not moving on build 1271). CEMO# lines say
/// where a moving emoji stops: not placed, file not loaded, no slot, or no frame drawn. The first
/// lines flag the log for upload. Remove once the cause is found.
enum CEMODiag {
    private static var count = 0
    static func log(_ line: String) {
        guard count < 60 else { return }
        count += 1
        DiagLog.add("CEMO# " + line)
        if count == 1 { DiagLog.flagForUpload(after: 20) }
    }
}
