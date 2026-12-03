import UIKit
import SwiftUI
import Combine

// THE READER'S CELLS (SPEC.md 4.2, 11.1). One cell per block, keyed by block id.
//
// Block cells place every subview from the `ArticleBlockLayout` frames the controller measured off
// the main thread (the "cannot drift" rule of ArticleBlockRendering): text goes in `textFrame` in a
// non-editable, selectable, non-scrolling TextKit 2 text view with no insets, the decor is drawn by
// `ArticleDecor` in the same frames, and a cell never measures anything itself. Every cell's height
// is `gapAbove + layout.height`, so the list has no spacing of its own.

// MARK: - What the cells ask the controller

@MainActor protocol ArticleReaderCellHost: AnyObject {
    var readerProtected: Bool { get }
    /// A tap on a link run (`url` from `.fariinLink`), with the words it is drawn on.
    func readerOpenLink(_ url: String, visibleText: String)
    /// Long-press on a link: the glass card (full address, Open, Copy link, Share).
    func readerLinkMenu(_ url: String, visibleText: String) -> UIMenu
    /// The selection menu for picked text.
    func readerEditMenu(selected: String, suggested: [UIMenuElement]) -> UIMenu?
    func readerOpenImage(blockId: String, from view: UIView)
    func readerImageMenu(blockId: String) -> UIMenu?
    func readerUpdateApp()
    func readerOpenChannel()
    func readerFollow()
    func readerStateAction(_ action: ArticleStateAction)
}

/// What a block cell needs to draw.
struct ArticleBlockCellContext {
    let laid: ArticleLaidBlock
    let gapAbove: CGFloat
    let columnX: CGFloat
    let theme: ArticleTheme
}

/// Draws whatever the closure draws, in the view's own coordinates.
final class ArticleDecorView: UIView {
    var drawer: ((CGContext) -> Void)? {
        didSet { setNeedsDisplay() }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        drawer?(ctx)
    }
}

/// The reader's text view. On a protected channel the selection menu already drops Copy and Share
/// (`readerEditMenu`), but a hardware keyboard's Cmd-C and Cmd-X go through the responder chain and
/// an iPad drag carries the selection into another app (bughunt-1203 M3). Both are refused here,
/// asked live, so a channel that turns protected while the article is open is covered at once.
/// Look Up and Translate stay.
final class ArticleReaderTextView: UITextView, UITextDragDelegate {
    /// Whether the article is protected now. Set by the cell; closed until then.
    var isProtected: () -> Bool = { true }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if isProtected() {
            if action == #selector(UIResponderStandardEditActions.copy(_:))
                || action == #selector(UIResponderStandardEditActions.cut(_:))
                || NSStringFromSelector(action).lowercased().contains("share") {
                return false
            }
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        guard !isProtected() else { return }
        super.copy(sender)
    }

    override func cut(_ sender: Any?) {
        guard !isProtected() else { return }
        super.cut(sender)
    }

    /// Drag on or off for the protection as it is now (called on every configure).
    func applyProtection() {
        textDragInteraction?.isEnabled = !isProtected()
    }

    func textDraggableView(_ textDraggableView: UIView & UITextDraggable,
                           itemsForDrag dragRequest: UITextDragRequest) -> [UIDragItem] {
        isProtected() ? [] : dragRequest.suggestedItems
    }
}

/// The reader's text view: TextKit 2, no insets, no padding, not editable, selectable.
@MainActor enum ArticleReaderText {
    static func makeTextView() -> ArticleReaderTextView {
        let tv = ArticleReaderTextView(usingTextLayoutManager: true)
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        tv.backgroundColor = .clear
        tv.dataDetectorTypes = []
        tv.adjustsFontForContentSizeCategory = false
        tv.showsVerticalScrollIndicator = false
        tv.showsHorizontalScrollIndicator = false
        tv.isAccessibilityElement = false
        tv.textDragDelegate = tv
        return tv
    }

    /// The words a VoiceOver user hears for a block (4.2.8).
    static func spokenLabel(_ block: ArticleBlock, listLabel: String?) -> String {
        let text = block.text.replacingOccurrences(of: "\n", with: " ")
        switch block.kind {
        case .bullet: return "Bullet. " + text
        case .numbered:
            let n = (listLabel ?? "").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return n.isEmpty ? text : "Item \(n). " + text
        case .quote(let by):
            if let by, !by.isEmpty { return "Quote. " + text + ". by " + by }
            return "Quote. " + text
        case .pull: return "Quote. " + text
        case .code: return "Code block. " + text
        default: return text
        }
    }

    /// Links in a text, as VoiceOver actions "Open link: host".
    static func linkActions(_ text: NSAttributedString?, host: ArticleReaderCellHost?) -> [UIAccessibilityCustomAction] {
        guard let text, text.length > 0 else { return [] }
        var out: [UIAccessibilityCustomAction] = []
        text.enumerateAttribute(.fariinLink, in: NSRange(location: 0, length: text.length)) { v, r, _ in
            guard let url = v as? String, out.count < 20 else { return }
            let words = text.attributedSubstring(from: r).string
            let name = ArticleLinks.host(of: url) ?? words
            out.append(UIAccessibilityCustomAction(name: "Open link: \(name)") { [weak host] _ in
                host?.readerOpenLink(url, visibleText: words)
                return true
            })
        }
        return out
    }
}

// MARK: - Text blocks (p, h1, h2, quote, pull, lists)

final class ArticleTextBlockCell: UICollectionViewCell, UITextViewDelegate {
    static let reuse = "ArticleTextBlockCell"
    weak var host: ArticleReaderCellHost?
    private let textView = ArticleReaderText.makeTextView()
    private let decor = ArticleDecorView()
    private let attribution = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(decor)
        contentView.addSubview(textView)
        attribution.numberOfLines = 0
        contentView.addSubview(attribution)
        textView.delegate = self
        textView.isProtected = { [weak self] in self?.host?.readerProtected ?? true }
        isAccessibilityElement = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        textView.selectedTextRange = nil
        shownText = nil
        clearQuoteMarks()
    }

    // MARK: The quoted part (SPEC 11.7, quote flow step 12)

    private var quoteMarks: [UIView] = []

    /// The line rects of `range` (UTF-16, in the block's text) in this cell's content view.
    func quoteRects(_ range: NSRange) -> [CGRect] {
        guard range.location >= 0, range.length > 0,
              let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
              let end = textView.position(from: start, offset: range.length),
              let span = textView.textRange(from: start, to: end) else { return [] }
        return textView.selectionRects(for: span)
            .map { $0.rect }
            .filter { $0.width > 0.5 && $0.height > 0.5 && $0.origin.x.isFinite && $0.origin.y.isFinite }
            .map { textView.convert($0, to: contentView) }
    }

    /// Paints the quoted words in `color` behind the text, holds `hold` seconds, then fades.
    func flashQuote(_ range: NSRange, color: UIColor, hold: TimeInterval = 2) {
        clearQuoteMarks()
        for r in quoteRects(range) {
            let v = UIView(frame: r.insetBy(dx: -2, dy: -1))
            v.backgroundColor = color
            v.layer.cornerRadius = 4
            v.layer.cornerCurve = .continuous
            v.isUserInteractionEnabled = false
            v.alpha = 0
            contentView.insertSubview(v, belowSubview: textView)
            quoteMarks.append(v)
        }
        let shown = quoteMarks
        guard !shown.isEmpty else { return }
        // In, held, out: one after the other, so the fade out never cuts the fade in short.
        UIView.animate(withDuration: 0.2, delay: 0, options: [.allowUserInteraction]) {
            for v in shown { v.alpha = 1 }
        } completion: { [weak self] _ in
            UIView.animate(withDuration: 0.4, delay: max(0, hold - 0.2), options: [.allowUserInteraction]) {
                for v in shown { v.alpha = 0 }
            } completion: { _ in
                for v in shown { v.removeFromSuperview() }
                self?.quoteMarks.removeAll { m in shown.contains { $0 === m } }
            }
        }
    }

    private func clearQuoteMarks() {
        for v in quoteMarks { v.removeFromSuperview() }
        quoteMarks = []
    }

    /// The text object on screen: set again only when it is a different one, so a redraw of the
    /// row (theme, counts) does not drop a selection the reader is making.
    private weak var shownText: NSAttributedString?

    func configure(_ c: ArticleBlockCellContext, listLabel: String?) {
        let L = c.laid.layout
        let block = c.laid.block
        let origin = CGPoint(x: c.columnX, y: c.gapAbove)
        let text = L.text ?? NSAttributedString()
        if shownText !== text {
            textView.attributedText = text
            shownText = text
        }
        textView.frame = L.textFrame.offsetBy(dx: origin.x, dy: origin.y)
        textView.tintColor = c.theme.accent
        textView.applyProtection()
        attribution.attributedText = L.attribution
        attribution.isHidden = L.attribution == nil
        attribution.frame = L.attributionFrame.offsetBy(dx: origin.x, dy: origin.y)
        decor.frame = contentView.bounds
        let theme = c.theme
        let tf = textView.frame
        let df = L.decorFrame.offsetBy(dx: origin.x, dy: origin.y)
        let marker = L.marker
        let rtl = L.rtl
        let hasAttribution = L.attribution != nil
        decor.drawer = { ctx in
            switch block.kind {
            case .quote:
                ArticleDecor.drawQuoteMark(in: ctx, textStart: rtl ? tf.maxX : tf.minX, lineTop: tf.minY, rtl: rtl, theme: theme)
                if hasAttribution {
                    ctx.setFillColor(theme.palette.secondary.withAlphaComponent(0.5).cgColor)
                    ctx.fill(df)
                }
            case .pull:
                ArticleDecor.drawPullLine(in: ctx, centerX: df.midX, top: df.minY, theme: theme)
            case .bullet, .numbered:
                switch marker {
                case .bullet(let level, let center):
                    ArticleDecor.drawBullet(in: ctx, level: level,
                                            center: CGPoint(x: center.x + origin.x, y: center.y + origin.y), theme: theme)
                case .number(let label, let frame):
                    UIGraphicsPushContext(ctx)
                    label.draw(with: frame.offsetBy(dx: origin.x, dy: origin.y), options: [.usesLineFragmentOrigin], context: nil)
                    UIGraphicsPopContext()
                case .none:
                    break
                }
            default:
                break
            }
        }
        accessibilityLabel = ArticleReaderText.spokenLabel(block, listLabel: listLabel)
        switch block.kind {
        case .heading, .subheading: accessibilityTraits = [.header, .staticText]
        default: accessibilityTraits = .staticText
        }
        accessibilityCustomActions = ArticleReaderText.linkActions(L.text, host: host)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if decor.frame != contentView.bounds { decor.frame = contentView.bounds }
    }

    // MARK: Links and the selection menu

    func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem, defaultAction: UIAction) -> UIAction? {
        guard case .tag(let url) = textItem.content else { return nil }
        let words = (textView.attributedText.string as NSString).substring(with: textItem.range)
        return UIAction { [weak self] _ in self?.host?.readerOpenLink(url, visibleText: words) }
    }

    func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem, defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
        guard case .tag(let url) = textItem.content, let host else { return nil }
        let words = (textView.attributedText.string as NSString).substring(with: textItem.range)
        return UITextItem.MenuConfiguration(menu: host.readerLinkMenu(url, visibleText: words))
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard range.length > 0, NSMaxRange(range) <= textView.attributedText.length else { return nil }
        let picked = textView.attributedText.attributedSubstring(from: range).string
        return host?.readerEditMenu(selected: picked, suggested: suggestedActions)
    }
}

// MARK: - Code

final class ArticleCodeBlockCell: UICollectionViewCell, UITextViewDelegate {
    static let reuse = "ArticleCodeBlockCell"
    weak var host: ArticleReaderCellHost?
    private let panel = UIView()
    private let scroller = UIScrollView()
    private let textView = ArticleReaderText.makeTextView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        panel.layer.cornerRadius = ArticleMetrics.codeCorner
        panel.layer.cornerCurve = .continuous
        panel.clipsToBounds = true
        contentView.addSubview(panel)
        scroller.showsHorizontalScrollIndicator = false
        scroller.showsVerticalScrollIndicator = false
        scroller.alwaysBounceHorizontal = false
        scroller.alwaysBounceVertical = false
        panel.addSubview(scroller)
        scroller.addSubview(textView)
        textView.delegate = self
        textView.isProtected = { [weak self] in self?.host?.readerProtected ?? true }
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        textView.selectedTextRange = nil
        scroller.contentOffset = .zero
    }

    func configure(_ c: ArticleBlockCellContext) {
        let L = c.laid.layout
        panel.backgroundColor = c.theme.palette.codePanel
        panel.frame = L.decorFrame.offsetBy(dx: c.columnX, dy: c.gapAbove)
        scroller.frame = panel.bounds
        // A little air on the right so the last character never wraps on rounding.
        let tw = L.textFrame.width + 4
        textView.attributedText = L.text ?? NSAttributedString()
        textView.tintColor = c.theme.accent
        textView.applyProtection()
        textView.frame = CGRect(x: L.textFrame.minX, y: L.textFrame.minY, width: tw, height: L.textFrame.height)
        scroller.contentSize = CGSize(width: max(panel.bounds.width, L.contentWidth + 4), height: panel.bounds.height)
        accessibilityLabel = ArticleReaderText.spokenLabel(c.laid.block, listLabel: nil)
    }

    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        guard range.length > 0, NSMaxRange(range) <= textView.attributedText.length else { return nil }
        let picked = textView.attributedText.attributedSubstring(from: range).string
        return host?.readerEditMenu(selected: picked, suggested: suggestedActions)
    }
}

// MARK: - Pictures

final class ArticleImageBlockCell: UICollectionViewCell, UIContextMenuInteractionDelegate {
    static let reuse = "ArticleImageBlockCell"
    weak var host: ArticleReaderCellHost?
    let imageView = UIImageView()
    private let caption = UILabel()
    private var ref: String?
    private(set) var blockId = ""
    private var load: Task<Void, Never>?
    private var visibilityToken: AnyCancellable?

    /// The photo viewer's key for this picture (`MediaOpenRects.key(.gallery, page id)`), "" = none.
    /// While the viewer's flying copy owns the picture (drag down to close, and its landing), the
    /// picture here steps aside. Without it the photo was on screen TWICE for the whole drag: the
    /// copy under the finger and this one, still drawn in the article behind it.
    var flightKey = "" {
        didSet { if flightKey != oldValue { applyVisibility(MediaSourceVisibility.shared.hiddenId) } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        // The value in the pipe, not the property: `@Published` emits in `willSet`, so the property
        // still holds the previous key while the sink runs (see MediaBubbleView).
        visibilityToken = MediaSourceVisibility.shared.hiddenIdPublisher
            .removeDuplicates()
            .sink { [weak self] id in self?.applyVisibility(id) }
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.layer.cornerCurve = .continuous
        imageView.isUserInteractionEnabled = true
        imageView.isAccessibilityElement = true
        imageView.accessibilityTraits = [.image, .button]
        imageView.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
        imageView.addInteraction(UIContextMenuInteraction(delegate: self))
        contentView.addSubview(imageView)
        caption.numberOfLines = 0
        contentView.addSubview(caption)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func prepareForReuse() {
        super.prepareForReuse()
        load?.cancel()
        load = nil
        ref = nil
        imageView.image = nil
        flightKey = ""
    }

    private func applyVisibility(_ hiddenId: String?) {
        imageView.alpha = (!flightKey.isEmpty && hiddenId == flightKey) ? 0 : 1
    }

    func configure(_ c: ArticleBlockCellContext, scale: CGFloat) {
        guard let img = c.laid.block.image else { return }
        let L = c.laid.layout
        blockId = c.laid.block.id
        imageView.frame = L.mediaFrame.offsetBy(dx: c.columnX, dy: c.gapAbove)
        imageView.layer.cornerRadius = img.wide ? 0 : ArticleMetrics.imageCorner
        imageView.backgroundColor = c.theme.palette.hairline
        caption.attributedText = L.caption
        caption.isHidden = L.caption == nil
        caption.frame = L.captionFrame.offsetBy(dx: c.columnX, dy: c.gapAbove)
        let alt = (img.alt ?? "").trimmingCharacters(in: .whitespaces)
        let cap = (img.cap ?? "").trimmingCharacters(in: .whitespaces)
        imageView.accessibilityLabel = !alt.isEmpty ? alt : (!cap.isEmpty ? cap : "Picture")
        caption.isAccessibilityElement = !cap.isEmpty || !(img.cr ?? "").isEmpty

        guard ref != img.k else { return }
        load?.cancel()
        ref = img.k
        let maxPixel = Int(ceil(max(L.mediaFrame.width, L.mediaFrame.height) * scale))
        if let hit = ArticleMedia.shared.memoryImage(ref: img.k, maxPixel: maxPixel) {
            imageView.image = hit
            return
        }
        imageView.image = img.bh.flatMap { BlurHash.decode($0) }
        let k = img.k
        load = Task { [weak self] in
            let picture = await ArticleMedia.shared.image(ref: k, maxPixel: maxPixel)
            guard let self, !Task.isCancelled, self.ref == k, let picture else { return }
            UIView.transition(with: self.imageView, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) {
                self.imageView.image = picture
            }
        }
    }

    @objc private func tapped() { host?.readerOpenImage(blockId: blockId, from: imageView) }

    func contextMenuInteraction(_ interaction: UIContextMenuInteraction,
                                configurationForMenuAtLocation location: CGPoint) -> UIContextMenuConfiguration? {
        guard let menu = host?.readerImageMenu(blockId: blockId) else { return nil }
        return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { _ in menu }
    }
}

// MARK: - Divider, unknown run, "could not be shown"

final class ArticleDividerCell: UICollectionViewCell {
    static let reuse = "ArticleDividerCell"
    private let decor = ArticleDecorView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(decor)
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ c: ArticleBlockCellContext) {
        decor.frame = contentView.bounds
        let df = c.laid.layout.decorFrame.offsetBy(dx: c.columnX, dy: c.gapAbove)
        let theme = c.theme
        decor.drawer = { ctx in
            ArticleDecor.drawDots(in: ctx, center: CGPoint(x: df.midX, y: df.midY), endMark: false, theme: theme)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if decor.frame != contentView.bounds { decor.frame = contentView.bounds }
    }
}

/// "Part of this article needs a newer Fariin." + Update, or (no button) "could not be shown".
final class ArticleNoticeRowCell: UICollectionViewCell {
    static let reuse = "ArticleNoticeRowCell"
    weak var host: ArticleReaderCellHost?
    private let capsule = UIView()
    private let label = UILabel()
    private let button = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        capsule.layer.cornerCurve = .continuous
        contentView.addSubview(capsule)
        label.font = .systemFont(ofSize: 14)
        label.adjustsFontSizeToFitWidth = true
        label.minimumScaleFactor = 0.8
        capsule.addSubview(label)
        button.titleLabel?.font = .systemFont(ofSize: 14, weight: .semibold)
        button.setTitle(ArticleDecor.unknownAction, for: .normal)
        button.addAction(UIAction { [weak self] _ in self?.host?.readerUpdateApp() }, for: .primaryActionTriggered)
        capsule.addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(text: String, showsUpdate: Bool, rect: CGRect, theme: ArticleTheme) {
        capsule.frame = rect
        capsule.layer.cornerRadius = rect.height / 2
        capsule.backgroundColor = theme.palette.text.withAlphaComponent(0.06)
        label.text = text
        label.textColor = theme.palette.secondary
        button.isHidden = !showsUpdate
        button.tintColor = theme.accent
        let bw = showsUpdate ? ceil(button.intrinsicContentSize.width) + 8 : 0
        button.frame = CGRect(x: rect.width - 14 - bw, y: 0, width: bw, height: rect.height)
        label.frame = CGRect(x: 14, y: 0, width: max(0, rect.width - 28 - bw - (showsUpdate ? 6 : 0)), height: rect.height)
        accessibilityElements = showsUpdate ? [label, button] : [label]
    }
}

// MARK: - The hero (11.1)

struct ArticleHeroModel: Equatable {
    var eyebrow: String
    var title: String
    var subtitle: String?
    var rtl: Bool
    var coverRef: String?
    var coverBlurhash: String?
    var coverSize: CGSize
    var focus: CGPoint
    var heroColor: UIColor
    var hasCover: Bool { coverRef != nil }

    static let bottomPad: CGFloat = 24
    static let side: CGFloat = 20

    /// Same light/dark line as the card (11.5 / S1), so the title keeps its colour while the card
    /// grows into the hero, and white never sits on a mid-light colour at under 3:1.
    var isLight: Bool { ArticleCardLook.inkIsDark(on: heroColor) }
    var titleColor: UIColor { isLight ? .black : .white }
    var eyebrowColor: UIColor {
        let c = ArticleColor.ensureContrast(heroColor, on: heroColor, lighten: !isLight)
        return ArticleColor.contrast(c, heroColor) >= 4.5 ? c : titleColor.withAlphaComponent(0.75)
    }

    static func eyebrowText(_ s: String) -> NSAttributedString {
        NSAttributedString(string: s.uppercased(), attributes: [
            .font: UIFont.systemFont(ofSize: 13, weight: .semibold), .kern: 0.6,
        ])
    }

    static func titleText(_ s: String, scale: CGFloat) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = (37 * scale).rounded()
        p.maximumLineHeight = (37 * scale).rounded()
        p.lineBreakMode = .byWordWrapping
        p.baseWritingDirection = .natural
        return NSAttributedString(string: s, attributes: [
            .font: UIFont.systemFont(ofSize: (32 * scale).rounded(), weight: .bold), .kern: -0.4, .paragraphStyle: p,
        ])
    }

    static func subtitleText(_ s: String, scale: CGFloat) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = (20 * scale).rounded()
        p.maximumLineHeight = (20 * scale).rounded()
        p.baseWritingDirection = .natural
        return NSAttributedString(string: s, attributes: [.font: UIFont.systemFont(ofSize: (15 * scale).rounded()), .paragraphStyle: p])
    }

    /// The cover's own height on screen: 62% of the screen, at least 420 pt.
    static func coverHeight(screen: CGFloat) -> CGFloat { max(420, (screen * 0.62).rounded()) }

    struct Metrics { var height: CGFloat; var cover: CGFloat; var eyebrow: CGFloat; var title: CGFloat; var subtitle: CGFloat }

    func metrics(width: CGFloat, screen: CGFloat, safeTop: CGFloat, scale: CGFloat) -> Metrics {
        let w = max(40, width - 2 * Self.side)
        func h(_ a: NSAttributedString, maxLines: Int, line: CGFloat) -> CGFloat {
            let r = a.boundingRect(with: CGSize(width: w, height: .greatestFiniteMagnitude),
                                   options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            return min(ceil(r.height), line * CGFloat(maxLines))
        }
        let eh = h(Self.eyebrowText(eyebrow.isEmpty ? " " : eyebrow), maxLines: 1, line: 18)
        let th = h(Self.titleText(title.isEmpty ? " " : title, scale: scale), maxLines: 4, line: (37 * scale).rounded())
        var sh: CGFloat = 0
        if let s = subtitle, !s.isEmpty { sh = h(Self.subtitleText(s, scale: scale), maxLines: 2, line: (20 * scale).rounded()) }
        let text = eh + 6 + th + (sh > 0 ? 8 + sh : 0)
        if hasCover {
            let cover = Self.coverHeight(screen: screen)
            // The words sit on the cover's faded lower part; a long title pushes a flat band below it.
            let height = max(cover, (cover * 0.58).rounded() + text + Self.bottomPad)
            return Metrics(height: ceil(height), cover: cover, eyebrow: eh, title: th, subtitle: sh)
        }
        let height = max(280, safeTop + 60 + text + Self.bottomPad)
        return Metrics(height: ceil(height), cover: 0, eyebrow: eh, title: th, subtitle: sh)
    }

    /// The part of a picture shown in `view` (aspect fill around the focus point), as a unit rect.
    static func focalRect(image: CGSize, view: CGSize, focus: CGPoint) -> CGRect {
        guard image.width > 0, image.height > 0, view.width > 0, view.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        let ia = image.width / image.height
        let va = view.width / view.height
        if ia > va {
            let w = va / ia
            let x = min(max(focus.x - w / 2, 0), 1 - w)
            return CGRect(x: x, y: 0, width: w, height: 1)
        }
        let h = ia / va
        let y = min(max(focus.y - h / 2, 0), 1 - h)
        return CGRect(x: 0, y: y, width: 1, height: h)
    }
}

final class ArticleHeroCell: UICollectionViewCell {
    static let reuse = "ArticleHeroCell"
    weak var host: ArticleReaderCellHost?
    /// Clips the cover; stretched upward by a pull at the top, its picture drifts at half speed on scroll.
    let coverBox = UIView()
    let coverView = UIImageView()
    private let fade = CAGradientLayer()
    private let eyebrow = UILabel()
    private let titleLabel = UILabel()
    private let subtitle = UILabel()
    private var model: ArticleHeroModel?
    private var metrics: ArticleHeroModel.Metrics?
    private var loadedRef: String?
    private var load: Task<Void, Never>?
    private var lastScroll: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        contentView.clipsToBounds = false
        coverBox.clipsToBounds = true
        contentView.addSubview(coverBox)
        coverView.contentMode = .scaleToFill
        coverView.isAccessibilityElement = false
        coverBox.addSubview(coverView)
        coverBox.layer.addSublayer(fade)
        eyebrow.numberOfLines = 1
        titleLabel.numberOfLines = 4
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitle.numberOfLines = 2
        subtitle.lineBreakMode = .byTruncatingTail
        for l in [eyebrow, titleLabel, subtitle] { contentView.addSubview(l) }
        titleLabel.accessibilityTraits = .header
        isAccessibilityElement = false
        accessibilityElements = [eyebrow, titleLabel, subtitle]
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ m: ArticleHeroModel, metrics: ArticleHeroModel.Metrics, scale: CGFloat) {
        model = m
        self.metrics = metrics
        contentView.backgroundColor = m.heroColor
        backgroundColor = m.heroColor
        let align: NSTextAlignment = m.rtl ? .right : .left
        eyebrow.attributedText = ArticleHeroModel.eyebrowText(m.eyebrow)
        eyebrow.textColor = m.eyebrowColor
        eyebrow.textAlignment = align
        titleLabel.attributedText = ArticleHeroModel.titleText(m.title, scale: scale)
        titleLabel.textColor = m.titleColor
        titleLabel.textAlignment = align
        if let s = m.subtitle, !s.isEmpty {
            subtitle.attributedText = ArticleHeroModel.subtitleText(s, scale: scale)
            subtitle.textColor = m.titleColor.withAlphaComponent(0.8)
            subtitle.textAlignment = align
            subtitle.isHidden = false
        } else {
            subtitle.isHidden = true
        }
        coverBox.isHidden = !m.hasCover
        fade.colors = [m.heroColor.withAlphaComponent(0).cgColor, m.heroColor.cgColor]
        fade.locations = [0, 1]
        loadCover(m)
        setNeedsLayout()
    }

    private func loadCover(_ m: ArticleHeroModel) {
        guard let ref = m.coverRef else {
            load?.cancel()
            loadedRef = nil
            coverView.image = nil
            return
        }
        guard ref != loadedRef else { return }
        loadedRef = ref
        load?.cancel()
        let screen = window?.windowScene?.screen ?? UIScreen.main
        let maxPixel = Int(ceil(max(bounds.width, ArticleHeroModel.coverHeight(screen: screen.bounds.height)) * screen.scale))
        // The card's own decoded cover first (same file), so the hero lands with the picture in it.
        if let hit = DiskImageCache.shared.memoryImage(ref) ?? ArticleMedia.shared.memoryImage(ref: ref, maxPixel: maxPixel) {
            coverView.image = hit
            setNeedsLayout()
            return
        }
        coverView.image = m.coverBlurhash.flatMap { BlurHash.decode($0) }
        load = Task { [weak self] in
            let picture = await ArticleMedia.shared.image(ref: ref, maxPixel: maxPixel)
            guard let self, !Task.isCancelled, self.loadedRef == ref, let picture else { return }
            UIView.transition(with: self.coverView, duration: 0.25, options: [.transitionCrossDissolve]) {
                self.coverView.image = picture
            }
            self.setNeedsLayout()
        }
    }

    /// `y` = how far the article is scrolled from its rest (negative = pulled down at the top).
    func applyScroll(_ y: CGFloat) {
        lastScroll = y
        guard let m = model, m.hasCover, let met = metrics else { return }
        let w = contentView.bounds.width
        let top = min(0, y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        coverBox.frame = CGRect(x: 0, y: top, width: w, height: met.cover - top)
        let drift = max(0, y) * 0.5
        coverView.frame = CGRect(x: 0, y: drift, width: w, height: coverBox.bounds.height)
        let imgSize = coverView.image.map { CGSize(width: $0.size.width, height: $0.size.height) } ?? m.coverSize
        coverView.layer.contentsRect = ArticleHeroModel.focalRect(image: imgSize, view: coverView.bounds.size, focus: m.focus)
        let fh = (coverBox.bounds.height * 0.45).rounded()
        fade.frame = CGRect(x: 0, y: coverBox.bounds.height - fh, width: w, height: fh + 1)
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let met = metrics else { return }
        let w = contentView.bounds.width
        let side = ArticleHeroModel.side
        var y = contentView.bounds.height - ArticleHeroModel.bottomPad
        if !subtitle.isHidden {
            y -= met.subtitle
            subtitle.frame = CGRect(x: side, y: y, width: w - 2 * side, height: met.subtitle)
            y -= 8
        }
        y -= met.title
        titleLabel.frame = CGRect(x: side, y: y, width: w - 2 * side, height: met.title)
        y -= 6 + met.eyebrow
        eyebrow.frame = CGRect(x: side, y: y, width: w - 2 * side, height: met.eyebrow)
        applyScroll(lastScroll)
    }
}

// MARK: - Byline (below the lead paragraph, 11.1)

struct ArticleBylineModel: Equatable {
    var name: String
    var photoUrl: String?
    var verified: Bool
    var meta: String
    var showsFollow: Bool
    var followLabel: String

    static let topGap: CGFloat = 24
    static let ruleGap: CGFloat = 18
    static let rowHeight: CGFloat = 36
    static var height: CGFloat { topGap + 1 + ruleGap + rowHeight }
}

final class ArticleBylineCell: UICollectionViewCell {
    static let reuse = "ArticleBylineCell"
    weak var host: ArticleReaderCellHost?
    private let rule = UIView()
    private let avatar = UIImageView()
    private let name = UILabel()
    private let seal = UIImageView()
    private let meta = UILabel()
    private let follow = UIButton(configuration: .glass())
    private let rowHit = UIControl()
    private var photo: String?
    private var load: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.addSubview(rule)
        rowHit.addAction(UIAction { [weak self] _ in self?.host?.readerOpenChannel() }, for: .primaryActionTriggered)
        rowHit.isAccessibilityElement = true
        rowHit.accessibilityTraits = .button
        contentView.addSubview(rowHit)
        avatar.contentMode = .scaleAspectFill
        avatar.clipsToBounds = true
        avatar.layer.cornerRadius = 32 * 0.3
        avatar.layer.cornerCurve = .continuous
        avatar.backgroundColor = .secondarySystemFill
        avatar.isUserInteractionEnabled = false
        rowHit.addSubview(avatar)
        name.font = .systemFont(ofSize: 14, weight: .medium)
        name.isUserInteractionEnabled = false
        rowHit.addSubview(name)
        seal.image = UIImage(systemName: "checkmark.seal.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold))
        seal.contentMode = .center
        rowHit.addSubview(seal)
        meta.font = .systemFont(ofSize: 14)
        meta.isUserInteractionEnabled = false
        rowHit.addSubview(meta)
        follow.configuration?.cornerStyle = .capsule
        follow.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 14, bottom: 0, trailing: 14)
        follow.addAction(UIAction { [weak self] _ in self?.host?.readerFollow() }, for: .primaryActionTriggered)
        contentView.addSubview(follow)
    }

    required init?(coder: NSCoder) { fatalError() }

    func configure(_ m: ArticleBylineModel, columnX: CGFloat, column: CGFloat, theme: ArticleTheme, rtl: Bool) {
        rule.backgroundColor = theme.palette.hairline
        rule.frame = CGRect(x: columnX, y: ArticleBylineModel.topGap, width: column, height: 1)
        let rowY = ArticleBylineModel.topGap + 1 + ArticleBylineModel.ruleGap
        name.text = m.name
        name.textColor = theme.palette.text
        meta.text = m.meta
        meta.textColor = theme.palette.secondary
        seal.isHidden = !m.verified
        seal.tintColor = theme.accent
        follow.isHidden = !m.showsFollow
        var t = AttributedString(m.followLabel)
        t.font = .systemFont(ofSize: 14, weight: .semibold)
        follow.configuration?.attributedTitle = t
        follow.tintColor = theme.accent
        let fw: CGFloat = m.showsFollow ? ceil(follow.intrinsicContentSize.width) : 0
        let followX = rtl ? columnX : columnX + column - fw
        follow.frame = CGRect(x: followX, y: rowY + 3, width: fw, height: 30)
        let rowW = column - (m.showsFollow ? fw + 10 : 0)
        rowHit.frame = CGRect(x: rtl ? columnX + column - rowW : columnX, y: rowY, width: rowW, height: ArticleBylineModel.rowHeight)
        let textW = max(0, rowW - 42)
        let nameW = max(0, min(ceil(name.intrinsicContentSize.width), textW - (m.verified ? 18 : 0)))
        if rtl {
            avatar.frame = CGRect(x: rowW - 32, y: 2, width: 32, height: 32)
            name.textAlignment = .right
            meta.textAlignment = .right
            name.frame = CGRect(x: rowW - 42 - nameW, y: 0, width: nameW, height: 18)
            seal.frame = CGRect(x: name.frame.minX - 18, y: 0, width: 16, height: 18)
            meta.frame = CGRect(x: 0, y: 18, width: textW, height: 18)
        } else {
            avatar.frame = CGRect(x: 0, y: 2, width: 32, height: 32)
            name.textAlignment = .left
            meta.textAlignment = .left
            name.frame = CGRect(x: 42, y: 0, width: nameW, height: 18)
            seal.frame = CGRect(x: name.frame.maxX + 2, y: 0, width: 16, height: 18)
            meta.frame = CGRect(x: 42, y: 18, width: textW, height: 18)
        }
        rowHit.accessibilityLabel = m.name + (m.verified ? ", verified" : "") + ". " + m.meta
        rowHit.accessibilityHint = "Opens the channel"
        if photo != m.photoUrl {
            photo = m.photoUrl
            load?.cancel()
            avatar.image = ProfilePhotoLoader.shared.cachedAvatar(m.photoUrl)
            if avatar.image == nil, let url = m.photoUrl, !url.isEmpty {
                load = Task { [weak self] in
                    let img = await ProfilePhotoLoader.shared.avatar(url)
                    guard let self, !Task.isCancelled, self.photo == url else { return }
                    self.avatar.image = img
                }
            }
        }
    }
}

// MARK: - Loading lines

final class ArticleShimmerCell: UICollectionViewCell {
    static let reuse = "ArticleShimmerCell"
    private var bars: [UIView] = []

    static func height(column: CGFloat) -> CGFloat { 24 + 3 * (4 * 26) + 2 * 18 }

    func configure(columnX: CGFloat, column: CGFloat, theme: ArticleTheme) {
        bars.forEach { $0.removeFromSuperview() }
        bars = []
        var y: CGFloat = 24
        for p in 0..<3 {
            for line in 0..<4 {
                let w = line == 3 ? column * (p == 1 ? 0.45 : 0.62) : column
                let bar = UIView(frame: CGRect(x: columnX, y: y + 7, width: w, height: 12))
                bar.backgroundColor = theme.palette.hairline
                bar.layer.cornerRadius = 6
                contentView.addSubview(bar)
                bars.append(bar)
                y += 26
            }
            y += 18
        }
        isAccessibilityElement = true
        accessibilityLabel = "Loading the article"
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let pulse = CABasicAnimation(keyPath: "opacity")
        pulse.fromValue = 1
        pulse.toValue = 0.45
        pulse.duration = 0.9
        pulse.autoreverses = true
        pulse.repeatCount = .infinity
        for b in bars { b.layer.add(pulse, forKey: "pulse") }
    }
}

// MARK: - States (4.2.7)

enum ArticleStateAction: Equatable {
    case none, back, retry, follow, update, report
}

struct ArticleStateModel: Equatable {
    var text: String
    var button: String?
    var action: ArticleStateAction
    var fullScreen: Bool
}

final class ArticleStateCell: UICollectionViewCell {
    static let reuse = "ArticleStateCell"
    weak var host: ArticleReaderCellHost?
    private let label = UILabel()
    private let button = UIButton(configuration: .glass())
    private var action: ArticleStateAction = .none

    override init(frame: CGRect) {
        super.init(frame: frame)
        label.numberOfLines = 0
        label.textAlignment = .center
        label.font = .systemFont(ofSize: 17, weight: .medium)
        contentView.addSubview(label)
        button.configuration?.cornerStyle = .capsule
        button.configuration?.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20)
        button.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.host?.readerStateAction(self.action)
        }, for: .primaryActionTriggered)
        contentView.addSubview(button)
    }

    required init?(coder: NSCoder) { fatalError() }

    static func height(_ m: ArticleStateModel, column: CGFloat, available: CGFloat) -> CGFloat {
        if m.fullScreen { return max(available, 240) }
        let r = (m.text as NSString).boundingRect(with: CGSize(width: column, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                 attributes: [.font: UIFont.systemFont(ofSize: 17, weight: .medium)], context: nil)
        return 48 + ceil(r.height) + (m.button == nil ? 0 : 20 + 44) + 48
    }

    private var model: ArticleStateModel?
    private var columnX: CGFloat = 0
    private var column: CGFloat = 0

    func configure(_ m: ArticleStateModel, columnX: CGFloat, column: CGFloat, theme: ArticleTheme) {
        model = m
        self.columnX = columnX
        self.column = column
        action = m.action
        label.text = m.text
        label.textColor = theme.palette.text
        if let title = m.button {
            button.isHidden = false
            var t = AttributedString(title)
            t.font = .systemFont(ofSize: 16, weight: .semibold)
            button.configuration?.attributedTitle = t
            button.tintColor = theme.accent
        } else {
            button.isHidden = true
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let m = model, column > 0 else { return }
        let r = (m.text as NSString).boundingRect(with: CGSize(width: column, height: .greatestFiniteMagnitude),
                                                 options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                 attributes: [.font: UIFont.systemFont(ofSize: 17, weight: .medium)], context: nil)
        let lh = ceil(r.height)
        let total = lh + (m.button == nil ? 0 : 20 + 44)
        let top = m.fullScreen ? max(48, (contentView.bounds.height - total) / 2) : 48
        label.frame = CGRect(x: columnX, y: top, width: column, height: lh)
        if m.button != nil {
            let bw = max(120, ceil(button.intrinsicContentSize.width))
            button.frame = CGRect(x: columnX + (column - bw) / 2, y: label.frame.maxY + 20, width: bw, height: 44)
        }
    }
}

// MARK: - The end card (4.2.6), SwiftUI in a cell

struct ArticleEndModel: Equatable {
    var cid: String
    var aid: String
    var page: UIColor
    var text: UIColor
    var secondary: UIColor
    var accent: UIColor
    var panel: UIColor
    var panelBorder: Bool
    var dark: Bool
    var channelName: String
    var photoUrl: String?
    var followers: Int
    var showsFollow: Bool
    var followLabel: String
    var reactionsOn: Bool
    var canReact: Bool
    var postCounts: [String: Int]
    var offer: [String]
    var comments: Int?
    var protected: Bool
    var more: [ArticleListItem]
    var showsReport: Bool
    var bottomInset: CGFloat
}

struct ArticleEndActions {
    var follow: () -> Void = {}
    var react: (String) -> Void = { _ in }
    var comments: () -> Void = {}
    var share: () -> Void = {}
    var copyLink: () -> Void = {}
    var openMore: (ArticleListItem) -> Void = { _ in }
    var report: () -> Void = {}
    var openChannel: () -> Void = {}
}

struct ArticleEndCard: View {
    let model: ArticleEndModel
    let actions: ArticleEndActions

    private var text: Color { Color(uiColor: model.text) }
    private var secondary: Color { Color(uiColor: model.secondary) }
    private var accent: Color { Color(uiColor: model.accent) }

    var body: some View {
        VStack(spacing: 0) {
            endMark.padding(.top, 40)
            panel.padding(.top, 28)
            if model.showsReport {
                Button(action: actions.report) {
                    Text("Report").font(.system(size: 13)).foregroundStyle(secondary)
                }
                .buttonStyle(.plain)
                .padding(.top, 24)
            }
        }
        .padding(.bottom, 48 + model.bottomInset)
        .frame(maxWidth: .infinity)
        .environment(\.colorScheme, model.dark ? .dark : .light)
    }

    private var endMark: some View {
        HStack(spacing: ArticleMetrics.dotSpacing) {
            ForEach(0..<3, id: \.self) { _ in
                Circle().fill(accent).frame(width: ArticleMetrics.dotSize, height: ArticleMetrics.dotSize)
            }
        }
        .accessibilityLabel("End of article")
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 16) {
            channelRow
            if model.reactionsOn { ArticleEndReactions(model: model, react: actions.react) }
            pillsRow
            if !model.more.isEmpty { moreList }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color(uiColor: model.panel)))
        .overlay {
            if model.panelBorder {
                RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
            }
        }
    }

    private var channelRow: some View {
        HStack(spacing: 12) {
            Button(action: actions.openChannel) {
                HStack(spacing: 12) {
                    AvatarView(name: model.channelName, photoUrl: model.photoUrl, size: 44)
                        .avatarSquircle(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.channelName).font(.system(size: 16, weight: .semibold)).foregroundStyle(text).lineLimit(1)
                        Text(Self.followersLine(model.followers)).font(.system(size: 13)).foregroundStyle(secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 8)
            if model.showsFollow {
                Button(action: actions.follow) {
                    Text(model.followLabel).font(.system(size: 14, weight: .semibold)).foregroundStyle(accent)
                        .padding(.horizontal, 14).frame(height: 30)
                }
                .buttonStyle(.plain)
                .liquidGlass(Capsule(), interactive: true)
            } else {
                Text("Following").font(.system(size: 14, weight: .semibold)).foregroundStyle(secondary)
            }
        }
    }

    static func followersLine(_ n: Int) -> String {
        n == 1 ? "1 follower" : "\(n.formatted()) followers"
    }

    private var pillsRow: some View {
        HStack(spacing: 8) {
            if let n = model.comments {
                pill(n > 0 ? "Comments \(n.formatted())" : "Comments", dimmed: false, action: actions.comments)
            }
            pill("Share", dimmed: model.protected, action: actions.share)
            pill("Copy link", dimmed: model.protected, action: actions.copyLink)
        }
    }

    private func pill(_ title: String, dimmed: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.system(size: 14)).foregroundStyle(text)
                .lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 14).frame(height: 36)
        }
        .buttonStyle(.plain)
        .liquidGlass(Capsule(), interactive: true)
        .opacity(dimmed ? 0.4 : 1)
        .accessibilityHint(dimmed ? "This channel doesn't allow sharing" : "")
    }

    private var moreList: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("More from this channel").font(.system(size: 13)).foregroundStyle(secondary)
            ForEach(model.more) { item in
                Button { actions.openMore(item) } label: {
                    HStack(spacing: 12) {
                        ArticleEndThumb(ref: item.coverK, blurhash: item.coverBh, fallback: accent)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title)
                                .font(Font(ArticleFonts.make(size: 16, weight: .semibold, serif: true, italic: false) as CTFont))
                                .foregroundStyle(text).lineLimit(2).multilineTextAlignment(.leading)
                            Text("\(item.mins) min").font(.system(size: 13)).foregroundStyle(secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(item.title). \(item.mins) minute read")
            }
        }
    }
}

/// The post's reactions (SPEC 4.2.6): the SAME pills a channel post draws under its bubble
/// (`ReactionChipView`, the row layout's emoji size, count, height and inset), mine on the solid
/// accent, and the post's "add a reaction" pill (a smiling face and a small plus) to pick one.
struct ArticleEndReactions: View {
    let model: ArticleEndModel
    let react: (String) -> Void

    var body: some View {
        let follows = ChannelFollows.shared
        let counts = follows.displayCounts(model.cid, model.aid, post: model.postCounts)
        let mine = follows.myReaction(model.cid, model.aid)
        let shown = counts.filter { $0.value > 0 && !CustomReaction.isCustom($0.key) }
            .sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: BubbleMetrics.reactionChipGap) {
                ForEach(shown, id: \.key) { e in
                    let pill = ArticlePostPill.text(emoji: e.key, count: e.value, mine: e.key == mine)
                    Button { react(e.key) } label: {
                        ArticlePostPill(attr: pill, mine: e.key == mine)
                            .frame(width: ArticlePostPill.width(pill), height: BubbleMetrics.reactionChipHeight)
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canReact)
                    .accessibilityLabel("\(e.key) \(e.value)")
                    .accessibilityAddTraits(e.key == mine ? .isSelected : [])
                }
                if model.canReact && !model.offer.isEmpty {
                    Menu {
                        ForEach(model.offer, id: \.self) { emoji in
                            Button(emoji) { react(emoji) }
                        }
                    } label: {
                        let add = ArticlePostPill.addText()
                        ArticlePostPill(attr: add, mine: false)
                            .frame(width: ArticlePostPill.width(add), height: BubbleMetrics.reactionChipHeight)
                    }
                    .accessibilityLabel("Add a reaction")
                }
            }
        }
        .frame(height: BubbleMetrics.reactionChipHeight)
    }
}

/// One post reaction pill in SwiftUI: the chat row's own `ReactionChipView`, built the way
/// `MessageRowLayout` builds a channel post's pill (inside the bubble, count from 1 up, no faces).
struct ArticlePostPill: UIViewRepresentable {
    let attr: NSAttributedString
    let mine: Bool

    func makeUIView(context: Context) -> ReactionChipView {
        let v = ReactionChipView()
        v.layer.cornerRadius = BubbleMetrics.reactionChipHeight / 2
        v.layer.cornerCurve = .continuous
        v.clipsToBounds = true
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ v: ReactionChipView, context: Context) {
        v.configure(attr, mine: mine, onMyBubble: false, faces: [])
    }

    /// The emoji at the post pill's size, then its count; on my solid accent pill the count takes
    /// the page colour (the row's rule for a received bubble).
    static func text(emoji: String, count: Int, mine: Bool) -> NSAttributedString {
        let s = NSMutableAttributedString(string: emoji, attributes: [
            .font: UIFont.systemFont(ofSize: BubbleMetrics.reactionEmojiFont)])
        s.append(NSAttributedString(string: " \(count)", attributes: [
            .font: UIFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: mine ? UIColor.systemBackground : UIColor.secondaryLabel]))
        return s
    }

    /// The post's "add a reaction" pill: a smiling face and a small plus.
    static func addText() -> NSAttributedString {
        let s = NSMutableAttributedString()
        for (name, size, weight, dy) in [("face.smiling", CGFloat(15), UIImage.SymbolWeight.regular, CGFloat(-3)),
                                         ("plus", CGFloat(9), UIImage.SymbolWeight.bold, CGFloat(5))] {
            guard let img = UIImage(systemName: name,
                                    withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: weight))?
                .withTintColor(.secondaryLabel, renderingMode: .alwaysOriginal) else { continue }
            let a = NSTextAttachment(image: img)
            a.bounds = CGRect(x: 0, y: dy, width: img.size.width, height: img.size.height)
            s.append(NSAttributedString(attachment: a))
        }
        return s
    }

    static func width(_ attr: NSAttributedString) -> CGFloat {
        ceil(BubbleText.size(attr, width: .greatestFiniteMagnitude).width + BubbleMetrics.reactionChipInset * 2)
    }
}

struct ArticleEndThumb: View {
    let ref: String?
    let blurhash: String?
    let fallback: Color
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let bh = blurhash, let ph = BlurHash.decode(bh) {
                Image(uiImage: ph).resizable().scaledToFill()
            } else {
                fallback.opacity(0.18)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .task(id: ref) {
            guard let ref, !ref.isEmpty else { return }
            image = await ArticleMedia.shared.image(ref: ref, maxPixel: 168)
        }
    }
}

final class ArticleEndCell: UICollectionViewCell {
    static let reuse = "ArticleEndCell"

    func configure(_ m: ArticleEndModel, actions: ArticleEndActions, columnX: CGFloat, column: CGFloat) {
        contentConfiguration = UIHostingConfiguration {
            ArticleEndCard(model: m, actions: actions)
                .frame(width: column)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.leading, columnX)
        }
        .margins(.all, 0)
    }

    /// The card's height at `column` (measured once per change, never per scroll).
    @MainActor static func height(_ m: ArticleEndModel, column: CGFloat) -> CGFloat {
        let host = UIHostingController(rootView: ArticleEndCard(model: m, actions: ArticleEndActions()).frame(width: column))
        let size = host.sizeThatFits(in: CGSize(width: column, height: CGFloat.greatestFiniteMagnitude))
        return ceil(size.height)
    }
}
