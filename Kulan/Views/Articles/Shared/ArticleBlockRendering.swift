import UIKit

// HOW EACH BLOCK IS DRAWN (SPEC.md 4.0 "Block drawing"), used by BOTH the reader and the editor so the
// two cannot drift:
//   • `ArticleStyler`: fonts, colours, paragraph styles and inline marks for a block's text.
//   • `ArticleDecor`: the pieces that are not text (quote mark, list markers, code panel, pull-quote
//     line, divider dots, end mark, the "needs a newer Fariin" row), drawn with Core Graphics.
//   • `ArticleLayoutFragment` + `ArticleTextLayoutDelegate`: the same decor inside a TextKit 2 text
//     view (the editor), vended per paragraph from its `.fariinBlock` attribute.
//   • `ArticleLayout`: every frame of a block for the reader's cells, measured OFF the main thread with
//     `NSAttributedString.boundingRect` (never a UITextView, R41), cached per aid@rev + width + look.

// MARK: - Geometry (4.0), one place

enum ArticleMetrics {
    static let quoteIndent: CGFloat = 22
    static let quoteMarkGap: CGFloat = 4
    static let quoteMarkSize: CGFloat = 44
    static let quoteMarkAlpha: CGFloat = 0.55
    static let attributionGap: CGFloat = 8
    static let attributionRule: CGFloat = 12
    static let attributionRuleGap: CGFloat = 6
    static let listColumn: CGFloat = 24
    static let listLevelIndent: CGFloat = 22
    static let listNumberGap: CGFloat = 6
    static let bulletSize: CGFloat = 6
    static let ringStroke: CGFloat = 1.5
    static let dashHeight: CGFloat = 1.5
    static let codeInset: CGFloat = 14
    static let codeCorner: CGFloat = 12
    static let pullInset: CGFloat = 32
    static let pullLineSize = CGSize(width: 24, height: 2)
    static let pullLineGap: CGFloat = 14
    /// 20 pt continuous (owner override 2026-12-01, SPEC 11.1; was 16).
    static let imageCorner: CGFloat = 20
    static let imageMaxRatio: CGFloat = 1.25
    static let captionGap: CGFloat = 8
    static let dotSize: CGFloat = 4
    static let dotSpacing: CGFloat = 10
    static let dividerHeight: CGFloat = 8
    static let unknownRowHeight: CGFloat = 32
    static let inlineCodeAlpha: CGFloat = 0.06
    static let linkUnderlineAlpha: CGFloat = 0.35

    /// The text start of a list item: marker column plus 22 per level.
    static func listTextIndent(level: Int) -> CGFloat {
        listColumn + listLevelIndent * CGFloat(min(max(level, 0), ArticleContract.maxListLevel))
    }
}

// MARK: - Styler

/// Fonts, colours and paragraph styles for a block's text. `.reader` leaves indents and gaps to the
/// cell frames (`ArticleLayout`); `.editor` puts them in the paragraph style, because the editor draws
/// many blocks in one text view.
struct ArticleStyler: ArticleInlineStyling {
    enum Mode { case reader, editor }
    let theme: ArticleTheme
    var mode: Mode = .reader

    static func role(for block: ArticleBlock) -> ArticleTextRole {
        switch block.kind {
        case .heading: return .h1
        case .subheading: return .h2
        case .quote: return .quote
        case .pull: return .pull
        case .code: return .code
        default: return .body
        }
    }

    func paragraphStyle(for block: ArticleBlock, previous: ArticleBlock?) -> NSParagraphStyle {
        let role = Self.role(for: block)
        let p = NSMutableParagraphStyle()
        let lh = theme.lineHeight(role)
        p.minimumLineHeight = lh
        p.maximumLineHeight = lh
        p.baseWritingDirection = .natural
        p.alignment = .natural
        p.lineBreakMode = .byWordWrapping
        if case .pull = block.kind { p.alignment = .center }
        if case .code = block.kind, mode == .reader { p.lineBreakMode = .byClipping }
        guard mode == .editor else { return p }
        var indent: CGFloat = 0
        var tail: CGFloat = 0
        switch block.kind {
        case .quote:
            indent = ArticleMetrics.quoteIndent
        case .bullet(let l), .numbered(let l, _):
            indent = ArticleMetrics.listTextIndent(level: l)
        case .code:
            indent = ArticleMetrics.codeInset
            tail = -ArticleMetrics.codeInset
        case .pull:
            indent = ArticleMetrics.pullInset
            tail = -ArticleMetrics.pullInset
        default:
            break
        }
        p.firstLineHeadIndent = indent
        p.headIndent = indent
        p.tailIndent = tail
        if let previous {
            var gap = theme.gap(from: previous, to: block)
            if case .code = block.kind { gap += ArticleMetrics.codeInset }
            if case .code = previous.kind { gap += ArticleMetrics.codeInset }
            p.paragraphSpacingBefore = gap
        }
        return p
    }

    func baseAttributes(for block: ArticleBlock, previous: ArticleBlock?) -> [NSAttributedString.Key: Any] {
        let role = Self.role(for: block)
        var a: [NSAttributedString.Key: Any] = [
            .font: theme.font(role),
            .foregroundColor: theme.color(role),
            .paragraphStyle: paragraphStyle(for: block, previous: previous),
        ]
        let k = theme.tracking(role)
        if k != 0 { a[.kern] = k }
        return a
    }

    func applyInline(marks: ArticleMarks?, link: String?, to attrs: inout [NSAttributedString.Key: Any],
                     block: ArticleBlock) {
        var font = (attrs[.font] as? UIFont) ?? theme.font(.body)
        if let marks {
            if marks.contains(.code) {
                font = ArticleFonts.inlineCode(font)
                attrs[.backgroundColor] = theme.palette.text.withAlphaComponent(ArticleMetrics.inlineCodeAlpha)
            } else {
                if marks.contains(.bold) { font = ArticleFonts.bold(font) }
                if marks.contains(.italic) { font = ArticleFonts.italic(font) }
            }
            if marks.contains(.underline) { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if marks.contains(.strike) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        }
        attrs[.font] = font
        if link != nil {
            // Never `.link`: the reader and the editor route taps themselves (`.fariinLink`), so the
            // system's link colour and long-press preview never take over.
            attrs[.foregroundColor] = theme.link
            attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            attrs[.underlineColor] = theme.link.withAlphaComponent(ArticleMetrics.linkUnderlineAlpha)
        }
    }

    /// The quote's attribution line ("by"), the caption and the credit, as attributed strings.
    func attribution(_ by: String) -> NSAttributedString {
        NSAttributedString(string: by, attributes: lineAttributes(.quoteBy))
    }

    func lineAttributes(_ role: ArticleTextRole, alignment: NSTextAlignment = .natural) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = theme.lineHeight(role)
        p.maximumLineHeight = theme.lineHeight(role)
        p.alignment = alignment
        p.baseWritingDirection = .natural
        return [.font: theme.font(role), .foregroundColor: theme.color(role), .paragraphStyle: p]
    }
}

// MARK: - Decor drawing

enum ArticleDecor {
    /// The hanging opening quote mark. `textStart` = where the quote's first line begins (its left edge
    /// in LTR, right edge in RTL); `lineTop` = the first line's top.
    static func drawQuoteMark(in ctx: CGContext, textStart: CGFloat, lineTop: CGFloat, rtl: Bool, theme: ArticleTheme) {
        let mark = quoteMark(theme: theme, rtl: rtl)
        let size = mark.size()
        let x = rtl ? textStart + ArticleMetrics.quoteMarkGap : textStart - ArticleMetrics.quoteMarkGap - size.width
        let y = lineTop - size.height * 0.18
        UIGraphicsPushContext(ctx)
        mark.draw(at: CGPoint(x: x, y: y))
        UIGraphicsPopContext()
    }

    static func quoteMark(theme: ArticleTheme, rtl: Bool) -> NSAttributedString {
        let font = ArticleFonts.make(size: ArticleMetrics.quoteMarkSize * theme.scale, weight: .regular, serif: true, italic: false)
        // RTL text opens with the mirrored mark.
        return NSAttributedString(string: rtl ? "\u{201D}" : "\u{201C}", attributes: [
            .font: font, .foregroundColor: theme.accent.withAlphaComponent(ArticleMetrics.quoteMarkAlpha),
        ])
    }

    /// Bullet marker centred at `center`: level 0 a dot, 1 a ring, 2 a dash (4.0).
    static func drawBullet(in ctx: CGContext, level: Int, center: CGPoint, theme: ArticleTheme) {
        let s = ArticleMetrics.bulletSize * theme.scale
        ctx.saveGState()
        switch level {
        case 0:
            ctx.setFillColor(theme.accent.cgColor)
            ctx.fillEllipse(in: CGRect(x: center.x - s / 2, y: center.y - s / 2, width: s, height: s))
        case 1:
            let w = ArticleMetrics.ringStroke
            ctx.setStrokeColor(theme.accent.cgColor)
            ctx.setLineWidth(w)
            ctx.strokeEllipse(in: CGRect(x: center.x - s / 2 + w / 2, y: center.y - s / 2 + w / 2, width: s - w, height: s - w))
        default:
            let h = ArticleMetrics.dashHeight
            ctx.setFillColor(theme.palette.secondary.cgColor)
            let r = CGRect(x: center.x - s / 2, y: center.y - h / 2, width: s, height: h)
            ctx.addPath(UIBezierPath(roundedRect: r, cornerRadius: h / 2).cgPath)
            ctx.fillPath()
        }
        ctx.restoreGState()
    }

    /// A numbered item's marker ("1.", "a.", "iv.") in SF tabular figures, secondary colour.
    static func numberLabel(_ label: String, theme: ArticleTheme, rtl: Bool) -> NSAttributedString {
        let font = UIFont.monospacedDigitSystemFont(ofSize: (17 * theme.scale * 2).rounded() / 2, weight: .regular)
        let p = NSMutableParagraphStyle()
        p.alignment = rtl ? .left : .right
        p.minimumLineHeight = theme.lineHeight(.body)
        p.maximumLineHeight = theme.lineHeight(.body)
        return NSAttributedString(string: label, attributes: [
            .font: font, .foregroundColor: theme.palette.secondary, .paragraphStyle: p,
        ])
    }

    static func drawCodePanel(in ctx: CGContext, rect: CGRect, theme: ArticleTheme) {
        ctx.saveGState()
        ctx.setFillColor(theme.palette.codePanel.cgColor)
        ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: ArticleMetrics.codeCorner).cgPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// The short accent line above a pull quote, centred on `centerX`, its top at `top`.
    static func drawPullLine(in ctx: CGContext, centerX: CGFloat, top: CGFloat, theme: ArticleTheme) {
        let s = ArticleMetrics.pullLineSize
        let r = CGRect(x: centerX - s.width / 2, y: top, width: s.width, height: s.height)
        ctx.saveGState()
        ctx.setFillColor(theme.accent.cgColor)
        ctx.addPath(UIBezierPath(roundedRect: r, cornerRadius: s.height / 2).cgPath)
        ctx.fillPath()
        ctx.restoreGState()
    }

    /// Three dots, centred: the divider (secondary at 60%) or the end mark (accent).
    static func drawDots(in ctx: CGContext, center: CGPoint, endMark: Bool, theme: ArticleTheme) {
        let d = ArticleMetrics.dotSize
        let step = d + ArticleMetrics.dotSpacing
        ctx.saveGState()
        ctx.setFillColor((endMark ? theme.accent : theme.palette.secondary.withAlphaComponent(0.6)).cgColor)
        for i in -1...1 {
            let cx = center.x + CGFloat(i) * step
            ctx.fillEllipse(in: CGRect(x: cx - d / 2, y: center.y - d / 2, width: d, height: d))
        }
        ctx.restoreGState()
    }

    /// The words of the quiet row drawn once per run of blocks this build cannot show (1.8).
    static let unknownText = "Part of this article needs a newer Fariin."
    static let unknownAction = "Update"
    static let cutOffText = "Part of this article could not be shown."

    static func drawUnknownCapsule(in ctx: CGContext, rect: CGRect, theme: ArticleTheme) {
        ctx.saveGState()
        ctx.setFillColor(theme.palette.text.withAlphaComponent(0.06).cgColor)
        ctx.addPath(UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).cgPath)
        ctx.fillPath()
        ctx.restoreGState()
    }
}

// MARK: - TextKit 2 (the editor's text view)

/// One paragraph's layout fragment in a TextKit 2 text view, drawing its block's decor around the
/// text. Made by `ArticleTextLayoutDelegate`; every value it needs is copied in at creation.
final class ArticleLayoutFragment: NSTextLayoutFragment {
    var theme: ArticleTheme?
    var blockType = "p"
    var level = 0
    var listLabel: String?
    var linePadding: CGFloat = 0
    var containerWidth: CGFloat = 0
    var rtl = false

    private var firstLine: (top: CGFloat, baseline: CGFloat, height: CGFloat)? {
        guard let line = textLineFragments.first else { return nil }
        let b = line.typographicBounds
        return (b.minY, b.minY + line.glyphOrigin.y, b.height)
    }

    /// The text's lines, as one rectangle in fragment space.
    private var linesRect: CGRect {
        textLineFragments.reduce(CGRect.null) { $0.union($1.typographicBounds) }
    }

    /// The fragment's x in the text container. TextKit 2 already places an indented paragraph's
    /// fragment (and its lines) at the indent, so every container-space value (the column centre,
    /// the code panel's edge) is moved into fragment space by subtracting this.
    private var ox: CGFloat { layoutFragmentFrame.minX }

    /// Where the first line's text starts (left edge LTR, right edge RTL), in fragment space, taken
    /// from the laid-out line so the indent is never counted twice.
    private var textStart: CGFloat {
        guard let line = textLineFragments.first else { return rtl ? containerWidth - linePadding - ox : linePadding - ox }
        let b = line.typographicBounds
        return rtl ? b.maxX : b.minX
    }

    override var renderingSurfaceBounds: CGRect {
        var r = super.renderingSurfaceBounds
        guard let theme else { return r }
        switch blockType {
        case "quote":
            let s = ArticleDecor.quoteMark(theme: theme, rtl: rtl).size()
            let x = rtl ? textStart : textStart - ArticleMetrics.quoteMarkGap - s.width
            r = r.union(CGRect(x: x - 2, y: (firstLine?.top ?? 0) - s.height, width: s.width + 8, height: s.height * 2))
        case "code":
            r = r.union(codePanelRect)
        case "pull":
            let top = (firstLine?.top ?? 0) - ArticleMetrics.pullLineGap - ArticleMetrics.pullLineSize.height
            r = r.union(CGRect(x: -ox, y: top - 2, width: containerWidth, height: ArticleMetrics.pullLineGap + 8))
        case "ul", "ol":
            // From the column's left edge, so a marker at a negative fragment x is not clipped.
            r = r.union(CGRect(x: -ox, y: firstLine?.top ?? 0, width: containerWidth, height: firstLine?.height ?? 0))
        default:
            break
        }
        return r
    }

    private var codePanelRect: CGRect {
        let lines = linesRect.isNull ? CGRect(x: 0, y: 0, width: containerWidth, height: 0) : linesRect
        return CGRect(x: linePadding - ox, y: lines.minY - ArticleMetrics.codeInset,
                      width: max(0, containerWidth - 2 * linePadding),
                      height: lines.height + 2 * ArticleMetrics.codeInset)
    }

    override func draw(at point: CGPoint, in context: CGContext) {
        guard let theme else {
            super.draw(at: point, in: context)
            return
        }
        context.saveGState()
        context.translateBy(x: point.x, y: point.y)
        if blockType == "code" { ArticleDecor.drawCodePanel(in: context, rect: codePanelRect, theme: theme) }
        context.restoreGState()

        super.draw(at: point, in: context)

        context.saveGState()
        context.translateBy(x: point.x, y: point.y)
        drawFront(in: context, theme: theme)
        context.restoreGState()
    }

    private func drawFront(in ctx: CGContext, theme: ArticleTheme) {
        guard let line = firstLine else { return }
        switch blockType {
        case "quote":
            ArticleDecor.drawQuoteMark(in: ctx, textStart: textStart, lineTop: line.top, rtl: rtl, theme: theme)
        case "pull":
            let top = line.top - ArticleMetrics.pullLineGap - ArticleMetrics.pullLineSize.height
            ArticleDecor.drawPullLine(in: ctx, centerX: containerWidth / 2 - ox, top: top, theme: theme)
        case "ul":
            let x = rtl ? textStart + ArticleMetrics.listColumn / 2 : textStart - ArticleMetrics.listColumn / 2
            ArticleDecor.drawBullet(in: ctx, level: level, center: CGPoint(x: x, y: line.baseline - xHeight(theme) / 2),
                                    theme: theme)
        case "ol":
            let label = ArticleDecor.numberLabel(listLabel ?? "1.", theme: theme, rtl: rtl)
            let w = ArticleMetrics.listColumn - ArticleMetrics.listNumberGap + 40
            let x = rtl ? textStart + ArticleMetrics.listNumberGap : textStart - ArticleMetrics.listNumberGap - w
            UIGraphicsPushContext(ctx)
            label.draw(with: CGRect(x: x, y: line.top, width: w, height: line.height),
                       options: [.usesLineFragmentOrigin], context: nil)
            UIGraphicsPopContext()
        default:
            break
        }
    }

    private func xHeight(_ theme: ArticleTheme) -> CGFloat { theme.font(.body).xHeight }
}

/// Hands out `ArticleLayoutFragment`s by each paragraph's `.fariinBlock`. Set as the text view's
/// `textLayoutManager?.delegate`; keep a strong reference (the delegate property is weak).
final class ArticleTextLayoutDelegate: NSObject, NSTextLayoutManagerDelegate {
    var theme: ArticleTheme

    init(theme: ArticleTheme) { self.theme = theme }

    func textLayoutManager(_ textLayoutManager: NSTextLayoutManager, textLayoutFragmentFor location: NSTextLocation,
                           in textElement: NSTextElement) -> NSTextLayoutFragment {
        let fragment = ArticleLayoutFragment(textElement: textElement, range: textElement.elementRange)
        guard let paragraph = textElement as? NSTextParagraph else { return fragment }
        let text = paragraph.attributedString
        guard text.length > 0,
              let attr = text.attribute(.fariinBlock, at: 0, effectiveRange: nil) as? ArticleBlockAttribute else {
            return fragment
        }
        fragment.theme = theme
        fragment.blockType = attr.type
        fragment.level = attr.level
        fragment.listLabel = text.attribute(.fariinListLabel, at: 0, effectiveRange: nil) as? String
        let container = textLayoutManager.textContainer
        fragment.linePadding = container?.lineFragmentPadding ?? 0
        fragment.containerWidth = container?.size.width ?? 0
        fragment.rtl = ArticleUnicode.direction(of: text.string) == .rtl
        return fragment
    }
}

// MARK: - Reader layout (off the main thread)

/// Every frame of one block in a reader cell. Frames are relative to the TEXT COLUMN's top-left (x 0 =
/// the column's left edge); a wide picture has a negative x to reach the page edges. RTL frames are
/// already mirrored. Heights include nothing outside the block: gaps come from `ArticleTheme.gap`.
struct ArticleBlockLayout {
    enum Marker: Equatable {
        case none
        case bullet(level: Int, center: CGPoint)
        case number(NSAttributedString, frame: CGRect)
    }

    var height: CGFloat = 0
    var text: NSAttributedString?
    var textFrame: CGRect = .zero
    /// Code: the text's natural width (the cell scrolls sideways when it is wider than the panel).
    var contentWidth: CGFloat = 0
    var marker: Marker = .none
    /// Picture frame (the image is aspect-fit inside, never cropped, never upscaled).
    var mediaFrame: CGRect = .zero
    var caption: NSAttributedString?
    var captionFrame: CGRect = .zero
    var attribution: NSAttributedString?
    var attributionFrame: CGRect = .zero
    /// Quote: the attribution's 12 pt rule. Code: the panel. Pull: the accent line. Divider: the dots' row.
    var decorFrame: CGRect = .zero
    var rtl = false
}

enum ArticleLayout {
    /// Everything about one block for a reader cell. Pure and thread-safe (boundingRect only).
    /// `column` = text column width, `page` = full row width, `listLabel` from `ArticleNumbering`,
    /// `displayScale` = the screen scale (pictures are never drawn bigger than their pixels).
    static func layout(_ block: ArticleBlock, column: CGFloat, page: CGFloat, theme: ArticleTheme,
                       listLabel: String?, displayScale: CGFloat, fallbackDirection: ArticleDirection = .ltr) -> ArticleBlockLayout {
        let styler = ArticleStyler(theme: theme, mode: .reader)
        var out = ArticleBlockLayout()
        let rtl = (ArticleUnicode.direction(of: block.text) ?? fallbackDirection) == .rtl
        out.rtl = rtl
        func place(_ r: CGRect) -> CGRect {
            rtl ? CGRect(x: column - r.maxX, y: r.minY, width: r.width, height: r.height) : r
        }
        switch block.kind {
        case .paragraph, .heading, .subheading:
            let t = ArticleText.attributed(block, styling: styler)
            let h = textHeight(t, width: column)
            out.text = t
            out.textFrame = CGRect(x: 0, y: 0, width: column, height: h)
            out.height = h
        case .quote(let by):
            let t = ArticleText.attributed(block, styling: styler)
            let w = column - ArticleMetrics.quoteIndent
            let h = textHeight(t, width: w)
            out.text = t
            out.textFrame = place(CGRect(x: ArticleMetrics.quoteIndent, y: 0, width: w, height: h))
            out.height = h
            if let by, !by.isEmpty {
                let a = styler.attribution(by)
                let ax = ArticleMetrics.quoteIndent + ArticleMetrics.attributionRule + ArticleMetrics.attributionRuleGap
                let aw = column - ax
                let ah = textHeight(a, width: aw)
                let ay = h + ArticleMetrics.attributionGap
                out.attribution = a
                out.attributionFrame = place(CGRect(x: ax, y: ay, width: aw, height: ah))
                let ruleY = ay + theme.lineHeight(.quoteBy) / 2
                out.decorFrame = place(CGRect(x: ArticleMetrics.quoteIndent, y: ruleY, width: ArticleMetrics.attributionRule, height: 1))
                out.height = ay + ah
            }
        case .pull:
            let t = ArticleText.attributed(block, styling: styler)
            let w = max(40, column - 2 * ArticleMetrics.pullInset)
            let top = ArticleMetrics.pullLineSize.height + ArticleMetrics.pullLineGap
            let h = textHeight(t, width: w)
            out.text = t
            out.textFrame = CGRect(x: ArticleMetrics.pullInset, y: top, width: w, height: h)
            out.decorFrame = CGRect(x: (column - ArticleMetrics.pullLineSize.width) / 2, y: 0,
                                    width: ArticleMetrics.pullLineSize.width, height: ArticleMetrics.pullLineSize.height)
            out.height = top + h
        case .bullet(let level), .numbered(let level, _):
            let t = ArticleText.attributed(block, styling: styler)
            let indent = ArticleMetrics.listTextIndent(level: level)
            let w = max(40, column - indent)
            let h = textHeight(t, width: w)
            out.text = t
            out.textFrame = place(CGRect(x: indent, y: 0, width: w, height: h))
            out.height = h
            let font = theme.font(.body)
            let lh = theme.lineHeight(.body)
            let baseline = lh + font.descender
            if case .numbered = block.kind {
                let label = ArticleDecor.numberLabel(listLabel ?? "1.", theme: theme, rtl: rtl)
                let lw = ArticleMetrics.listColumn - ArticleMetrics.listNumberGap + 40
                out.marker = .number(label, frame: place(CGRect(x: indent - ArticleMetrics.listNumberGap - lw, y: 0, width: lw, height: lh)))
            } else {
                let cx = indent - ArticleMetrics.listColumn / 2
                let center = CGPoint(x: rtl ? column - cx : cx, y: baseline - font.xHeight / 2)
                out.marker = .bullet(level: level, center: center)
            }
        case .code:
            let t = ArticleText.attributed(block, styling: styler)
            let natural = t.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                         options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
            let h = ceil(natural.height)
            let inset = ArticleMetrics.codeInset
            out.text = t
            out.contentWidth = ceil(natural.width) + 2 * inset
            out.textFrame = CGRect(x: inset, y: inset, width: ceil(natural.width), height: h)
            out.decorFrame = CGRect(x: 0, y: 0, width: column, height: h + 2 * inset)
            out.height = h + 2 * inset
        case .image(let img):
            layoutImage(img, column: column, page: page, theme: theme, styler: styler, displayScale: displayScale, into: &out)
        case .divider:
            out.decorFrame = CGRect(x: 0, y: 0, width: column, height: ArticleMetrics.dividerHeight)
            out.height = ArticleMetrics.dividerHeight
        case .unknown:
            out.decorFrame = CGRect(x: 0, y: 0, width: column, height: ArticleMetrics.unknownRowHeight)
            out.height = ArticleMetrics.unknownRowHeight
        }
        out.height = ceil(out.height)
        return out
    }

    private static func layoutImage(_ img: ArticleImage, column: CGFloat, page: CGFloat, theme: ArticleTheme,
                                    styler: ArticleStyler, displayScale: CGFloat, into out: inout ArticleBlockLayout) {
        let avail = img.wide ? page : column
        let originX = img.wide ? -(page - column) / 2 : 0
        let ratio = img.aspect
        let pixelWidth = CGFloat(img.w) / max(displayScale, 1)
        var w = min(avail, pixelWidth)
        var h = (w * ratio).rounded()
        let maxH = (avail * ArticleMetrics.imageMaxRatio).rounded()
        if h > maxH {
            h = maxH
            w = (h / max(ratio, 0.0001)).rounded()
        }
        out.mediaFrame = CGRect(x: originX + (avail - w) / 2, y: 0, width: w, height: h)
        out.height = h
        if let cap = captionText(cap: img.cap, credit: img.cr, column: column, styler: styler) {
            let ch = textHeight(cap, width: column)
            out.caption = cap
            out.captionFrame = CGRect(x: 0, y: h + ArticleMetrics.captionGap, width: column, height: ch)
            out.height = h + ArticleMetrics.captionGap + ch
        }
    }

    /// Caption, then the credit after " · ", or on its own line when the two do not fit one line.
    static func captionText(cap: String?, credit: String?, column: CGFloat, styler: ArticleStyler) -> NSAttributedString? {
        let c = (cap ?? "").trimmingCharacters(in: .whitespaces)
        let r = (credit ?? "").trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty || !r.isEmpty else { return nil }
        let capAttrs = styler.lineAttributes(.caption)
        let crAttrs = styler.lineAttributes(.credit)
        let out = NSMutableAttributedString(string: c, attributes: capAttrs)
        guard !r.isEmpty else { return out }
        if c.isEmpty { return NSAttributedString(string: r, attributes: crAttrs) }
        let sep = " \u{00B7} "
        let oneLine = NSMutableAttributedString(string: c + sep, attributes: capAttrs)
        oneLine.append(NSAttributedString(string: r, attributes: crAttrs))
        let natural = oneLine.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                           options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        if ceil(natural.width) <= column { return oneLine }
        out.append(NSAttributedString(string: "\n", attributes: capAttrs))
        out.append(NSAttributedString(string: r, attributes: crAttrs))
        return out
    }

    /// The height `text` takes at `width`, rounded up to whole points.
    static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let r = text.boundingRect(with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
        return ceil(r.height)
    }

    /// Every block's layout plus the gap above each, for a whole body. Runs of unknown blocks
    /// collapse into their first block (the others get height 0 and `collapsed`), so the reader
    /// draws one quiet row per run (1.8).
    static func layoutBody(_ blocks: [ArticleBlock], column: CGFloat, page: CGFloat, theme: ArticleTheme,
                           displayScale: CGFloat, direction: ArticleDirection) -> [ArticleLaidBlock] {
        let labels = ArticleNumbering.labels(blocks)
        var out: [ArticleLaidBlock] = []
        out.reserveCapacity(blocks.count)
        var previous: ArticleBlock?
        for b in blocks {
            if b.isUnknown, previous?.isUnknown == true {
                out.append(ArticleLaidBlock(block: b, layout: ArticleBlockLayout(), gapAbove: 0, collapsed: true))
                continue
            }
            let l = layout(b, column: column, page: page, theme: theme, listLabel: labels[b.id],
                           displayScale: displayScale, fallbackDirection: direction)
            let gap = previous.map { theme.gap(from: $0, to: b) } ?? 0
            out.append(ArticleLaidBlock(block: b, layout: l, gapAbove: gap, collapsed: false))
            previous = b
        }
        return out
    }
}

/// One block of a laid-out body (`ArticleLayout.layoutBody`).
struct ArticleLaidBlock {
    let block: ArticleBlock
    let layout: ArticleBlockLayout
    let gapAbove: CGFloat
    /// A later block of a run of unknown blocks: not drawn (its run's first block draws the row).
    let collapsed: Bool
}

/// Laid-out bodies, keyed by aid@rev + widths + look (R41). Thread-safe; keeps the 6 newest.
final class ArticleLayoutCache {
    static let shared = ArticleLayoutCache()
    private let lock = NSLock()
    private var map: [String: [ArticleLaidBlock]] = [:]
    private var order: [String] = []
    private let limit = 6

    static func key(aid: String, rev: Int, column: CGFloat, page: CGFloat, theme: ArticleTheme) -> String {
        "\(aid)@\(rev)|\(Int(column.rounded()))|\(Int(page.rounded()))|\(theme.cacheKey)"
    }

    func get(_ key: String) -> [ArticleLaidBlock]? {
        lock.lock(); defer { lock.unlock() }
        return map[key]
    }

    func put(_ key: String, _ value: [ArticleLaidBlock]) {
        lock.lock(); defer { lock.unlock() }
        if map[key] == nil { order.append(key) }
        map[key] = value
        while order.count > limit {
            let old = order.removeFirst()
            map[old] = nil
        }
    }

    func clear() {
        lock.lock(); defer { lock.unlock() }
        map = [:]
        order = []
    }
}
