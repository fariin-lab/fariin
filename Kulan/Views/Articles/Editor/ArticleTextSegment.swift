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
    /// The emoji keyboard toggle on the bottom row.
    var wantsEmoji = false

    private let layoutDelegate: ArticleTextLayoutDelegate
    private let placeholder = UILabel()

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
        apply(theme: theme)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func apply(theme: ArticleTheme) {
        layoutDelegate.theme = theme
        tintColor = theme.accent
        placeholder.font = theme.font(.body)
        placeholder.textColor = theme.palette.secondary.withAlphaComponent(0.55)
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
    /// last paragraph, which has no character to carry it.
    func derivedBlocks() -> [ArticleBlock] {
        let fallback = (typingAttributes[.fariinBlock] as? ArticleBlockAttribute)
            ?? blocks.last.flatMap { ArticleBlockAttribute(block: $0) }
        return ArticleText.blocks(from: textStorage, fallbackAttribute: fallback)
    }

    // MARK: Undo, keyboard, edit actions

    override var undoManager: UndoManager? { host?.editorUndoManager ?? super.undoManager }

    override var textInputMode: UITextInputMode? {
        if wantsEmoji, let m = UITextInputMode.activeInputModes.first(where: { $0.primaryLanguage == "emoji" }) {
            return m
        }
        return super.textInputMode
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
