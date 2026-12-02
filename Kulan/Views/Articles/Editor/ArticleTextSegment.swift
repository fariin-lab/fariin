import UIKit

// ONE TEXT SEGMENT (SPEC.md 4.3.1, engine (a)): a self-sizing TextKit 2 text view holding every text
// block between two object blocks (pictures, dividers), capped near 6,000 characters. Each paragraph
// carries `.fariinBlock`; its look comes from the same styler and layout fragment the reader uses.
// The view never decides structure: Enter, Backspace at a paragraph start, paste, copy, the format
// keys and the shortcuts all go to the host (the editor controller), which changes the model and
// renders the result back here.

/// The hardware keys of 4.3.4.
enum ArticleKeyAction: String {
    case bold, italic, underline, strike, code, link
    case heading, subheading, text, numbered, bullet, quote
    case indent, outdent, softBreak
}

@MainActor protocol ArticleTextSegmentHost: AnyObject {
    var editorUndoManager: UndoManager { get }
    /// Backspace with no composition and an empty selection. True = handled (nothing is deleted).
    func segmentWillDeleteBackward(_ segment: ArticleTextSegment) -> Bool
    func segmentPaste(_ segment: ArticleTextSegment)
    func segmentCopy(_ segment: ArticleTextSegment)
    func segmentKey(_ segment: ArticleTextSegment, _ action: ArticleKeyAction)
}

final class ArticleTextSegment: UITextView {
    weak var host: ArticleTextSegmentHost?
    /// The blocks this view shows, in the model's form, as last rendered or synced.
    var blocks: [ArticleBlock] = []
    /// The list labels it was rendered with (a numbered run elsewhere can change them).
    var labels: [String: String] = [:]
    /// What the bottom-row emoji button asked for: true = emoji, false = letters, nil = follow the
    /// keyboard the person picked (the globe key clears it, see `ArticleTyping`).
    var emojiRequest: Bool?
    /// True while the emoji keyboard is the one in use: the bottom-row button's state.
    var wantsEmoji: Bool {
        guard isFirstResponder else { return false }
        return emojiRequest ?? (super.textInputMode?.primaryLanguage == Self.emojiLanguage)
    }

    static let emojiLanguage = "emoji"

    private let layoutDelegate: ArticleTextLayoutDelegate
    private let placeholder = UILabel()
    /// The marker of an empty last list item or quote (see `updateEmptyMarker`).
    private let emptyMarker = ArticleEmptyMarkerView()

    init(theme: ArticleTheme) {
        layoutDelegate = ArticleTextLayoutDelegate(theme: theme)
        super.init(frame: .zero, textContainer: nil)
        textLayoutManager?.delegate = layoutDelegate
        isScrollEnabled = false
        textContainerInset = .zero
        textContainer.lineFragmentPadding = 0
        backgroundColor = .clear
        clipsToBounds = false
        // Inline code and links are drawn by the styler, never by the system.
        linkTextAttributes = [:]
        dataDetectorTypes = []
        allowsEditingTextAttributes = false
        smartInsertDeleteType = .default
        keyboardDismissMode = .none
        adjustsFontForContentSizeCategory = false
        placeholder.isHidden = true
        placeholder.isUserInteractionEnabled = false
        addSubview(placeholder)
        emptyMarker.isHidden = true
        addSubview(emptyMarker)
        apply(theme: theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(theme: ArticleTheme) {
        layoutDelegate.theme = theme
        tintColor = theme.accent
        placeholder.font = theme.font(.body)
        placeholder.textColor = theme.palette.secondary.withAlphaComponent(0.55)
        updateEmptyMarker()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        updateEmptyMarker()
    }

    // MARK: Rendering

    /// Shows `blocks` (model -> view). Keeps the selection by offset when it still fits.
    func render(_ blocks: [ArticleBlock], styler: ArticleStyler, allBlocks: [ArticleBlock], keepSelection: Bool) {
        self.blocks = blocks
        let labels = ArticleNumbering.labels(allBlocks)
        self.labels = labels.filter { k, _ in blocks.contains { $0.id == k } }
        let text = ArticleText.attributed(blocks: blocks, styling: styler, previousOfFirst: nil, context: allBlocks)
        let old = selectedRange
        // Through the text storage, never `attributedText =`: the setter clears the undo manager
        // this view shares with the whole editor.
        textStorage.beginEditing()
        textStorage.setAttributedString(text)
        textStorage.endEditing()
        let n = (text.string as NSString).length
        let loc = keepSelection ? min(old.location, n) : n
        let len = keepSelection ? min(old.length, n - loc) : 0
        if selectedRange != NSRange(location: loc, length: len) { selectedRange = NSRange(location: loc, length: len) }
        invalidateIntrinsicContentSize()
        updatePlaceholder()
        updateEmptyMarker()
    }

    /// "Start writing" in an empty body (4.3.3).
    func setPlaceholder(_ text: String?) {
        placeholder.text = text
        updatePlaceholder()
    }

    func updatePlaceholder() {
        placeholder.isHidden = placeholder.text == nil || textStorage.length > 0
        if !placeholder.isHidden {
            placeholder.sizeToFit()
            placeholder.frame.origin = .zero
        }
    }

    // MARK: Empty last item marker

    /// An empty LAST block has no characters (no trailing separator), so TextKit 2 makes no paragraph
    /// for it and the layout fragment never draws its dot, number or quote mark. This overlay draws
    /// that marker at the end caret, with the same `ArticleDecor` helpers and `ArticleMetrics` as
    /// `ArticleLayoutFragment`. Hidden whenever the last block has text.
    func updateEmptyMarker() {
        let theme = layoutDelegate.theme
        guard let last = blocks.last, last.text.isEmpty, endsWithEmptyLine else { return hideEmptyMarker() }
        let marker: ArticleEmptyMarkerView.Marker
        let role: ArticleTextRole
        switch last.kind {
        case .bullet(let level):
            marker = .bullet(level: min(max(level, 0), ArticleContract.maxListLevel))
            role = .body
        case .numbered:
            marker = .number(labels[last.id] ?? ArticleNumbering.labels(blocks)[last.id] ?? "1.")
            role = .body
        case .quote:
            marker = .quote
            role = .quote
        default:
            return hideEmptyMarker()
        }
        let caret = caretRect(for: endOfDocument)
        guard !caret.isNull, !caret.isInfinite, caret.height > 0 else { return hideEmptyMarker() }
        let font = theme.font(role)
        let lineHeight = max(theme.lineHeight(role), caret.height)
        // The caret's bottom is the line's bottom; the glyphs sit on the line box's bottom.
        let baseline = caret.maxY + font.descender
        let lineTop = baseline - font.descender - lineHeight
        // An empty natural paragraph puts the caret on the side its direction starts from.
        let rtl = caret.midX > bounds.width / 2
        let textStart = rtl ? caret.maxX : caret.minX
        let pad: CGFloat = 80
        let frame = CGRect(x: -pad, y: lineTop - pad, width: bounds.width + 2 * pad, height: lineHeight + 2 * pad)
        emptyMarker.configure(marker: marker, theme: theme, rtl: rtl,
                              textStart: textStart - frame.minX, lineTop: lineTop - frame.minY,
                              baseline: baseline - frame.minY, lineHeight: lineHeight)
        if emptyMarker.frame != frame { emptyMarker.frame = frame }
        emptyMarker.isHidden = false
    }

    private func hideEmptyMarker() {
        if !emptyMarker.isHidden { emptyMarker.isHidden = true }
    }

    /// The text is empty or ends in a line break (the empty last paragraph). False while composing
    /// in that line, when the text no longer ends in a break.
    private var endsWithEmptyLine: Bool {
        let n = textStorage.length
        return n == 0 || (textStorage.string as NSString).character(at: n - 1) == 10
    }

    // MARK: Offsets

    /// Where each block's paragraph starts in this view (UTF-16).
    func paragraphStarts() -> [Int] {
        var out: [Int] = []
        var pos = 0
        for b in blocks {
            out.append(pos)
            pos += (b.text as NSString).length + 1
        }
        return out
    }

    /// The block index and the offset inside it for a location in this view.
    func blockPosition(at location: Int) -> (index: Int, offset: Int)? {
        guard !blocks.isEmpty else { return nil }
        let starts = paragraphStarts()
        var i = 0
        while i + 1 < starts.count, starts[i + 1] <= location { i += 1 }
        let len = (blocks[i].text as NSString).length
        return (i, max(0, min(location - starts[i], len)))
    }

    func location(blockId: String, offset: Int) -> Int? {
        guard let i = blocks.firstIndex(where: { $0.id == blockId }) else { return nil }
        let len = (blocks[i].text as NSString).length
        return paragraphStarts()[i] + max(0, min(offset, len))
    }

    /// The blocks the current text holds (view -> model). `fallback` = the attribute for an empty
    /// last paragraph, which has no character to carry it. An already-empty last block keeps its own
    /// type and id; the caret's typing attributes count only when the caret is at the very end
    /// (they belong to whatever block the caret is in).
    func derivedBlocks() -> [ArticleBlock] {
        let atEnd = selectedRange.location == textStorage.length
        let lastAttr = blocks.last.flatMap { ArticleBlockAttribute(block: $0) }
        let fallback = (blocks.last?.text.isEmpty == true ? lastAttr : nil)
            ?? (atEnd ? typingAttributes[.fariinBlock] as? ArticleBlockAttribute : nil)
            ?? lastAttr
        return ArticleText.blocks(from: textStorage, fallbackAttribute: fallback)
    }

    // MARK: Undo, keyboard, edit actions

    override var undoManager: UndoManager? { host?.editorUndoManager ?? super.undoManager }

    override var textInputMode: UITextInputMode? {
        let current = super.textInputMode
        switch emojiRequest {
        case true?:
            if let m = UITextInputMode.activeInputModes.first(where: { $0.primaryLanguage == Self.emojiLanguage }) {
                return m
            }
        case false?:
            if current?.primaryLanguage == Self.emojiLanguage,
               let m = UITextInputMode.activeInputModes.first(where: {
                   $0.primaryLanguage != Self.emojiLanguage && $0.primaryLanguage != "dictation"
               }) {
                return m
            }
        case nil:
            break
        }
        return current
    }

    override func deleteBackward() {
        if markedTextRange == nil, selectedRange.length == 0, host?.segmentWillDeleteBackward(self) == true { return }
        super.deleteBackward()
    }

    override func paste(_ sender: Any?) {
        guard let host else { return super.paste(sender) }
        host.segmentPaste(self)
    }

    override func copy(_ sender: Any?) {
        guard let host else { return super.copy(sender) }
        host.segmentCopy(self)
    }

    override func cut(_ sender: Any?) {
        guard let host, selectedRange.length > 0 else { return super.cut(sender) }
        host.segmentCopy(self)
        delete(sender)
    }

    override var keyCommands: [UIKeyCommand]? {
        let defs: [(String, UIKeyModifierFlags, ArticleKeyAction, String)] = [
            ("b", .command, .bold, "Bold"),
            ("i", .command, .italic, "Italic"),
            ("u", .command, .underline, "Underline"),
            ("x", [.command, .shift], .strike, "Strikethrough"),
            ("e", .command, .code, "Code"),
            ("k", .command, .link, "Link"),
            ("1", [.command, .alternate], .heading, "Heading"),
            ("2", [.command, .alternate], .subheading, "Subheading"),
            ("0", [.command, .alternate], .text, "Text"),
            ("7", [.command, .shift], .numbered, "Numbered list"),
            ("8", [.command, .shift], .bullet, "Bulleted list"),
            ("'", .command, .quote, "Quote"),
            ("\t", [], .indent, "Indent"),
            ("\t", .shift, .outdent, "Outdent"),
            ("\r", .shift, .softBreak, "Line break"),
        ]
        var out = super.keyCommands ?? []
        for (input, mods, action, title) in defs {
            let c = UIKeyCommand(title: title, action: #selector(handleKeyCommand(_:)), input: input,
                                 modifierFlags: mods, propertyList: action.rawValue)
            c.wantsPriorityOverSystemBehavior = true
            out.append(c)
        }
        return out
    }

    @objc private func handleKeyCommand(_ command: UIKeyCommand) {
        guard markedTextRange == nil, let raw = command.propertyList as? String,
              let action = ArticleKeyAction(rawValue: raw) else { return }
        host?.segmentKey(self, action)
    }
}

/// Draws one list marker or quote mark for `ArticleTextSegment`'s empty last block, the same way
/// `ArticleLayoutFragment.drawFront` does. All positions are in this view's coordinates.
final class ArticleEmptyMarkerView: UIView {
    enum Marker: Equatable {
        case bullet(level: Int)
        case number(String)
        case quote
    }

    private var marker: Marker = .quote
    private var theme: ArticleTheme?
    private var rtl = false
    private var textStart: CGFloat = 0
    private var lineTop: CGFloat = 0
    private var baseline: CGFloat = 0
    private var lineHeight: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        isUserInteractionEnabled = false
        contentMode = .redraw
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(marker: Marker, theme: ArticleTheme, rtl: Bool, textStart: CGFloat, lineTop: CGFloat,
                   baseline: CGFloat, lineHeight: CGFloat) {
        self.marker = marker
        self.theme = theme
        self.rtl = rtl
        self.textStart = textStart
        self.lineTop = lineTop
        self.baseline = baseline
        self.lineHeight = lineHeight
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let theme, let ctx = UIGraphicsGetCurrentContext() else { return }
        switch marker {
        case .quote:
            ArticleDecor.drawQuoteMark(in: ctx, textStart: textStart, lineTop: lineTop, rtl: rtl, theme: theme)
        case .bullet(let level):
            let x = rtl ? textStart + ArticleMetrics.listColumn / 2 : textStart - ArticleMetrics.listColumn / 2
            ArticleDecor.drawBullet(in: ctx, level: level,
                                    center: CGPoint(x: x, y: baseline - theme.font(.body).xHeight / 2), theme: theme)
        case .number(let label):
            let text = ArticleDecor.numberLabel(label, theme: theme, rtl: rtl)
            let w = ArticleMetrics.listColumn - ArticleMetrics.listNumberGap + 40
            let x = rtl ? textStart + ArticleMetrics.listNumberGap : textStart - ArticleMetrics.listNumberGap - w
            text.draw(with: CGRect(x: x, y: lineTop, width: w, height: lineHeight),
                      options: [.usesLineFragmentOrigin], context: nil)
        }
    }
}
