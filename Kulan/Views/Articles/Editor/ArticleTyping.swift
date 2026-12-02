import UIKit

// TYPING RULES, STYLES AND OBJECTS (SPEC.md 4.3.4, 4.3.5, 4.3.6). Everything that changes structure
// is a model operation (one named undo step); plain typing is synced from the text view. While a
// composition is open (Japanese, Chinese, Korean, dictation) nothing here runs: no sync, no
// shortcut, no Enter rule; they run when the composition ends.

/// A link under the caret: its URL and its range inside the block.
struct ArticleLinkHit {
    let url: String
    let blockId: String
    let range: NSRange
}

/// An object being dragged (long press 0.35 s).
final class ArticleObjectDrag {
    let blockId: String
    let row: UIView
    let snapshot: UIView
    let grabOffset: CGFloat
    var target: Int?

    init(blockId: String, row: UIView, snapshot: UIView, grabOffset: CGFloat) {
        self.blockId = blockId
        self.row = row
        self.snapshot = snapshot
        self.grabOffset = grabOffset
    }
}

extension ArticleEditorController {

    // MARK: - Text view delegate

    func textViewShouldBeginEditing(_ textView: UITextView) -> Bool { !session.readOnly }

    func textViewDidBeginEditing(_ textView: UITextView) {
        if let seg = textView as? ArticleTextSegment {
            focusedSegment = seg
            refreshTypingAttributes(seg)
        }
        observeInputModeChanges()
        clearObjectSelection()
        refreshChrome()
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        flushToSession(now: true)
        positionFloaters()
    }

    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        if textView === titleView { return titleShouldChange(range, text) }
        guard let seg = textView as? ArticleTextSegment, !session.readOnly else { return false }
        clearObjectSelection()
        let composing = seg.markedTextRange != nil
        if !composing {
            if text == "\n" {
                handleEnter(seg, range: range)
                return false
            }
            if text.contains("\n") || text.contains("\u{2029}") {
                insertPlainText(text, in: seg, range: range)
                return false
            }
        }
        let removed = (seg.textStorage.string as NSString).substring(with: range)
        let delta = text.unicodeScalars.count - removed.unicodeScalars.count
        if !withinLimits(seg, range: range, delta: delta) {
            Haptics.impact(.light)
            return false
        }
        charCount += delta
        lastTyped = text
        if removed.contains("\n") { reloadAfterChange = true }
        if !composing, text == " " { shortcutCheckPending = true }
        if !composing, text == "*" || text == "_" { inlineCheckPending = text }
        return true
    }

    func textViewDidChange(_ textView: UITextView) {
        if textView === titleView {
            titleChanged()
            return
        }
        guard let seg = textView as? ArticleTextSegment else { return }
        guard seg.markedTextRange == nil else {
            seg.updateEmptyMarker()
            return
        }
        syncSegment(seg)
        runShortcutChecks(seg)
        seg.updatePlaceholder()
        seg.updateEmptyMarker()
        refreshTypingAttributes(seg)
        positionFloaters()
        scheduleCaretVisible(seg)
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        if textView === titleView {
            refreshChrome()
            return
        }
        guard let seg = textView as? ArticleTextSegment, seg.isFirstResponder else { return }
        focusedSegment = seg
        if selectedObjectId != nil, currentCaret() != objectSelectCaret { clearObjectSelection() }
        refreshTypingAttributes(seg)
        positionFloaters()
        refreshChrome()
        scheduleCaretVisible(seg)
    }

    /// Totals and per-type limits (4.3.5). A paragraph is never refused: past 5,000 it splits.
    private func withinLimits(_ seg: ArticleTextSegment, range: NSRange, delta: Int) -> Bool {
        guard delta > 0 else { return true }
        if charCount + delta > ArticleLimits.charsMax { return false }
        guard let pos = seg.blockPosition(at: range.location) else { return true }
        let b = seg.blocks[pos.index]
        if case .paragraph = b.kind { return true }
        if let limit = b.textLimit, b.text.unicodeScalars.count + delta > limit { return false }
        return true
    }

    // MARK: - Sync (view -> model)

    /// The segment's text back into the model. Re-renders when the paragraph structure moved
    /// (a deleted line break, new ids), a block was not NFC, or a paragraph went past 5,000.
    func syncSegment(_ seg: ArticleTextSegment) {
        let old = seg.blocks
        guard !old.isEmpty else { return }
        var new = seg.derivedBlocks()
        var rerender = reloadAfterChange
        reloadAfterChange = false
        let oldIds = Set(old.map(\.id))
        if new.count != old.count || new.contains(where: { !oldIds.contains($0.id) }) { rerender = true }
        for i in new.indices where !ArticleNFC.isNFC(new[i].text) {
            let n = ArticleNFC.normalize(new[i].text, spans: new[i].spans)
            new[i].text = n.text
            new[i].spans = n.spans
            rerender = true
        }
        var i = 0
        while i < new.count {
            if case .paragraph = new[i].kind, new[i].text.unicodeScalars.count > 5_000 {
                let cut = Self.sentenceCut(new[i].text, limit: 5_000)
                ArticleEdits.split(&new, at: i, offset: cut, rightKind: .paragraph)
                rerender = true
            }
            i += 1
        }
        seg.blocks = new
        let caret = currentCaret()
        doc.applyTyping(replacing: old.map(\.id), with: new, caret: caret, typed: lastTyped)
        lastTyped = nil
        guard rerender else { return }
        seg.render(new, styler: styler, allBlocks: doc.state.blocks, keepSelection: true)
        renderAll(caret: caret)
    }

    /// Where to split a long paragraph: after the last sentence end before `limit` scalars, else at
    /// the limit. UTF-16 offset.
    static func sentenceCut(_ text: String, limit: Int) -> Int {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count > limit else { return (text as NSString).length }
        var utf16AtLimit = 0
        for s in scalars.prefix(limit) { utf16AtLimit += s.utf16.count }
        let head = (text as NSString).substring(to: utf16AtLimit) as NSString
        for mark in [". ", "? ", "! ", "\n"] {
            let r = head.range(of: mark, options: .backwards)
            if r.location != NSNotFound, r.location > utf16AtLimit / 2 { return r.location + r.length }
        }
        return utf16AtLimit
    }

    // MARK: - Title

    private func titleShouldChange(_ range: NSRange, _ text: String) -> Bool {
        guard !session.readOnly else { return false }
        if titleView.markedTextRange != nil { return true }
        let current = titleView.text ?? ""
        let removed = (current as NSString).substring(with: range)
        if text == "\n" {
            moveToBody()
            return false
        }
        if text.contains("\n") || text.contains("\u{2029}") || text.contains("\u{2028}") {
            // Multi-line paste: line 1 stays in the title, the rest becomes paragraphs (4.3.3).
            let lines = text.components(separatedBy: CharacterSet(charactersIn: "\n\u{2028}\u{2029}"))
            replaceTitle(range, with: lines.first ?? "")
            let rest = lines.dropFirst()
                .map { ArticleHygiene.stripRefused($0, allowNewline: false, allowTab: false).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if !rest.isEmpty { insertParagraphsAtBodyStart(Array(rest)) }
            return false
        }
        let clean = ArticleHygiene.stripRefused(text, allowNewline: false, allowTab: false)
        let count = current.unicodeScalars.count - removed.unicodeScalars.count + clean.unicodeScalars.count
        if count > ArticleLimits.titleMax || clean != text {
            if count > ArticleLimits.titleMax, clean.unicodeScalars.count <= 1 {
                Haptics.impact(.light)
                return false
            }
            replaceTitle(range, with: clean)
            return false
        }
        lastTyped = text
        return true
    }

    /// Puts `insert` (cut to the 120 limit) into the title in place of `range`.
    private func replaceTitle(_ range: NSRange, with insert: String) {
        let current = (titleView.text ?? "") as NSString
        let kept = (current as String).unicodeScalars.count - current.substring(with: range).unicodeScalars.count
        let room = max(0, ArticleLimits.titleMax - kept)
        var piece = ArticleHygiene.stripRefused(insert, allowNewline: false, allowTab: false)
        if piece.unicodeScalars.count > room {
            piece = String(String.UnicodeScalarView(piece.unicodeScalars.prefix(room)))
            Haptics.impact(.light)
        }
        let next = current.replacingCharacters(in: range, with: piece)
        titleView.setTitle(next, theme: theme)
        titleView.selectedRange = NSRange(location: range.location + (piece as NSString).length, length: 0)
        lastTyped = piece
        titleChanged()
    }

    private func titleChanged() {
        guard titleView.markedTextRange == nil else { return }
        var t = titleView.text ?? ""
        if !ArticleNFC.isNFC(t) {
            t = t.precomposedStringWithCanonicalMapping
            let sel = titleView.selectedRange
            titleView.setTitle(t, theme: theme)
            titleView.selectedRange = NSRange(location: min(sel.location, (t as NSString).length), length: 0)
        }
        titleView.refresh()
        doc.applyTitleTyping(t, caret: currentCaret(), typed: lastTyped)
        lastTyped = nil
    }

    func moveToBody() {
        guard let first = doc.state.blocks.first(where: { $0.isText }) else { return }
        setCaret(ArticleCaret(blockId: first.id, offset: 0))
    }

    private func insertParagraphsAtBodyStart(_ lines: [String]) {
        let room = ArticleLimits.blocksMax - doc.state.blocks.count
        guard room > 0 else { return limitToast() }
        let blocks = lines.prefix(room).map { ArticleBlock.paragraph($0) }
        guard let last = blocks.last else { return }
        doc.perform("Paste", caret: nil) { st in
            if st.blocks.count == 1, st.blocks[0].isText, st.blocks[0].text.isEmpty { st.blocks.removeAll() }
            st.blocks.insert(contentsOf: blocks, at: 0)
        }
        setCaret(ArticleCaret(blockId: last.id, offset: (last.text as NSString).length))
    }

    // MARK: - Enter (4.3.5)

    func limitToast() { ToastNotice.show("This article is at its limit") }

    func handleEnter(_ seg: ArticleTextSegment, range: NSRange) {
        if range.length > 0 { deleteRange(seg, range) }
        // The model is synced; work from the caret by block (the deletion may have re-rendered).
        guard let caret = currentCaret(), caret.blockId != ArticleCaret.titleId, let b = doc.block(caret.blockId) else { return }
        let target = focusedSegment ?? seg
        let id = b.id
        let len = (b.text as NSString).length
        let off = min(caret.offset, len)
        let atLimit = doc.state.blocks.count >= ArticleLimits.blocksMax
        switch b.kind {
        case .code:
            if off == len, b.text.hasSuffix("\n") {
                guard !atLimit else { return limitToast() }
                let p = ArticleBlock.paragraph()
                doc.perform("New Paragraph", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    st.blocks[i].text = String(st.blocks[i].text.dropLast())
                    st.blocks.insert(p, at: i + 1)
                }
                setCaret(ArticleCaret(blockId: p.id, offset: 0))
            } else {
                target.insertText(String(ArticleContract.softBreak))
            }
        case .bullet(let level), .numbered(let level, _):
            if b.text.isEmpty {
                doc.perform(level > 0 ? "Outdent" : "End List", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    st.blocks[i] = ArticleEdits.converted(st.blocks[i], to: Self.kind(st.blocks[i].kind, level: level - 1))
                }
                setCaret(ArticleCaret(blockId: id, offset: 0))
            } else {
                guard !atLimit else { return limitToast() }
                splitAndFocus(id, at: off, rightKind: nil, name: "New Item")
            }
        case .heading, .subheading, .quote, .pull:
            guard !atLimit else { return limitToast() }
            if off >= len {
                insertParagraph(after: id)
            } else if off == 0 {
                let p = ArticleBlock.paragraph()
                doc.perform("New Paragraph", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    st.blocks.insert(p, at: i)
                }
                setCaret(ArticleCaret(blockId: id, offset: 0))
            } else {
                splitAndFocus(id, at: off, rightKind: nil, name: "Split")
            }
        case .paragraph:
            guard !atLimit else { return limitToast() }
            if b.text == "---" {
                let p = ArticleBlock.paragraph()
                doc.perform("Insert Divider", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    st.blocks[i] = ArticleBlock(id: id, kind: .divider)
                    st.blocks.insert(p, at: i + 1)
                }
                setCaret(ArticleCaret(blockId: p.id, offset: 0))
            } else {
                splitAndFocus(id, at: off, rightKind: .paragraph, name: "New Paragraph")
            }
        default:
            break
        }
    }

    /// A list kind one level up or down; below level 0 it becomes a paragraph.
    static func kind(_ k: ArticleBlock.Kind, level: Int) -> ArticleBlock.Kind {
        guard level >= 0 else { return .paragraph }
        let l = min(level, ArticleContract.maxListLevel)
        switch k {
        case .bullet: return .bullet(level: l)
        case .numbered(_, let n): return .numbered(level: l, start: n)
        default: return k
        }
    }

    private func splitAndFocus(_ id: String, at offset: Int, rightKind: ArticleBlock.Kind?, name: String) {
        var rightId: String?
        doc.perform(name, caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            rightId = ArticleEdits.split(&st.blocks, at: i, offset: offset, rightKind: rightKind)
        }
        if let rightId { setCaret(ArticleCaret(blockId: rightId, offset: 0)) }
    }

    func insertParagraph(after id: String) {
        let p = ArticleBlock.paragraph()
        doc.perform("New Paragraph", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            st.blocks.insert(p, at: i + 1)
        }
        setCaret(ArticleCaret(blockId: p.id, offset: 0))
    }

    /// Removes a selected range straight from the text (it spans paragraphs), then syncs.
    func deleteRange(_ seg: ArticleTextSegment, _ range: NSRange) {
        guard range.length > 0, range.location + range.length <= seg.textStorage.length else { return }
        if (seg.textStorage.string as NSString).substring(with: range).contains("\n") { reloadAfterChange = true }
        seg.textStorage.replaceCharacters(in: range, with: "")
        seg.selectedRange = NSRange(location: range.location, length: 0)
        syncSegment(seg)
    }

    /// Shift-Enter: a soft line break in a paragraph or quote (max 50), a new line in code.
    func softBreak(_ seg: ArticleTextSegment) {
        guard let b = currentBlock() else { return }
        switch b.kind {
        case .paragraph, .quote:
            let breaks = b.text.filter { $0 == "\n" }.count
            guard breaks < ArticleContract.maxSoftBreaksPerBlock else { return Haptics.impact(.light) }
            seg.insertText(String(ArticleContract.softBreak))
        case .code:
            seg.insertText(String(ArticleContract.softBreak))
        default:
            handleEnter(seg, range: seg.selectedRange)
        }
    }

    // MARK: - Backspace at a paragraph start (4.3.5)

    func segmentWillDeleteBackward(_ seg: ArticleTextSegment) -> Bool {
        if let sel = selectedObjectId {
            removeObject(sel)
            return true
        }
        guard let pos = seg.blockPosition(at: seg.selectedRange.location), pos.offset == 0 else { return false }
        let b = seg.blocks[pos.index]
        let id = b.id
        switch b.kind {
        case .bullet(let level) where level > 0, .numbered(let level, _) where level > 0:
            doc.perform("Outdent", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                st.blocks[i] = ArticleEdits.converted(st.blocks[i], to: Self.kind(st.blocks[i].kind, level: level - 1))
            }
            setCaret(ArticleCaret(blockId: id, offset: 0))
            return true
        case .bullet, .numbered, .quote, .pull, .heading, .subheading:
            doc.perform("Change to Text", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                st.blocks[i] = ArticleEdits.converted(st.blocks[i], to: .paragraph)
            }
            setCaret(ArticleCaret(blockId: id, offset: 0))
            return true
        case .code where !b.text.isEmpty:
            return true   // a code block keeps its text; Backspace at its very start does nothing
        default:
            break
        }
        guard let gi = doc.index(of: id) else { return false }
        if gi == 0 {
            if b.text.isEmpty, doc.state.blocks.count > 1 {
                doc.perform("Delete", caret: nil) { st in st.blocks.removeAll { $0.id == id } }
            }
            setCaret(ArticleCaret(blockId: ArticleCaret.titleId, offset: (doc.state.title as NSString).length))
            return true
        }
        let prev = doc.state.blocks[gi - 1]
        if prev.isText {
            var join = 0
            doc.perform("Delete", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                join = ArticleEdits.mergeIntoPrevious(&st.blocks, at: i)
            }
            setCaret(ArticleCaret(blockId: prev.id, offset: join))
        } else {
            // First Backspace selects the object above; the second removes it.
            selectObject(prev.id, keepFocus: true)
            objectSelectCaret = currentCaret()
            Haptics.impact(.light)
        }
        return true
    }

    // MARK: - Shortcuts (4.3.5)

    private func runShortcutChecks(_ seg: ArticleTextSegment) {
        if shortcutCheckPending {
            shortcutCheckPending = false
            if !paragraphShortcut(seg) { autoLink(seg) }
        }
        if let mark = inlineCheckPending {
            inlineCheckPending = nil
            inlineShortcut(seg, mark: mark)
        }
    }

    /// `# `, `## `, `> `, `- `, `* `, `1. `, "``` " typed at the start of a paragraph.
    private func paragraphShortcut(_ seg: ArticleTextSegment) -> Bool {
        guard let pos = seg.blockPosition(at: seg.selectedRange.location) else { return false }
        let b = seg.blocks[pos.index]
        guard case .paragraph = b.kind else { return false }
        let typed = ArticleEdits.substring(b.text, 0, pos.offset)
        var kind: ArticleBlock.Kind?
        switch typed {
        case "# ": kind = .heading
        case "## ": kind = .subheading
        case "> ": kind = .quote(by: nil)
        case "- ", "* ": kind = .bullet(level: 0)
        case "``` ": kind = .code
        default:
            if typed.range(of: "^[0-9]{1,4}\\. $", options: .regularExpression) != nil,
               let n = Int(typed.dropLast(2)), n >= 1 {
                kind = .numbered(level: 0, start: n == 1 ? nil : min(n, ArticleContract.maxListStart))
            }
        }
        guard let kind else { return false }
        let cut = (typed as NSString).length
        let id = b.id
        doc.perform("Format", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            var nb = st.blocks[i]
            let len = (nb.text as NSString).length
            nb.spans = ArticleEdits.clip(nb.spans, from: cut, to: len, shift: 0)
            nb.text = ArticleEdits.substring(nb.text, cut, len)
            st.blocks[i] = ArticleEdits.converted(nb, to: kind)
        }
        setCaret(ArticleCaret(blockId: id, offset: 0))
        return true
    }

    /// A bare `https://...` followed by a space becomes a link (4.3.5).
    private func autoLink(_ seg: ArticleTextSegment) {
        guard let pos = seg.blockPosition(at: seg.selectedRange.location), pos.offset >= 2 else { return }
        let b = seg.blocks[pos.index]
        guard b.takesSpans else { return }
        let before = ArticleEdits.substring(b.text, 0, pos.offset - 1) as NSString
        let ws = before.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards)
        let start = ws.location == NSNotFound ? 0 : ws.location + ws.length
        let word = before.substring(from: start)
        let lower = word.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"), let url = ArticleLinks.clean(word) else { return }
        let range = NSRange(location: start, length: (word as NSString).length)
        guard !b.spans.contains(where: { ($0.kind == .link || $0.kind == .code) && $0.start < range.location + range.length && $0.end > range.location }) else { return }
        let id = b.id
        doc.perform("Add Link", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            st.blocks[i] = ArticleEdits.adding(st.blocks[i], kind: .link, range: range, url: url)
        }
    }

    /// `**word**` -> bold, `_word_` -> italic, when the closing mark is typed.
    private func inlineShortcut(_ seg: ArticleTextSegment, mark: String) {
        guard let pos = seg.blockPosition(at: seg.selectedRange.location) else { return }
        let b = seg.blocks[pos.index]
        guard b.takesSpans else { return }
        let head = ArticleEdits.substring(b.text, 0, pos.offset)
        let pattern = mark == "*" ? "\\*\\*([^*\\n]+)\\*\\*$" : "(?:^|\\s)_([^_\\n]+)_$"
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: head, range: NSRange(location: 0, length: (head as NSString).length)) else { return }
        let inner = m.range(at: 1)
        let markLen = mark == "*" ? 2 : 1
        let open = inner.location - markLen
        let closeEnd = inner.location + inner.length + markLen
        let kind: ArticleSpan.Kind = mark == "*" ? .bold : .italic
        let id = b.id
        doc.perform(kind == .bold ? "Bold" : "Italic", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            var nb = st.blocks[i]
            // Remove the closing mark first (later offsets), then the opening one.
            nb = Self.removeText(nb, at: inner.location + inner.length, length: markLen)
            nb = Self.removeText(nb, at: open, length: markLen)
            nb = ArticleEdits.adding(nb, kind: kind, range: NSRange(location: open, length: inner.length))
            st.blocks[i] = nb
        }
        setCaret(ArticleCaret(blockId: id, offset: closeEnd - 2 * markLen))
    }

    /// The block without `length` UTF-16 units at `at`; spans after it move back.
    static func removeText(_ b: ArticleBlock, at: Int, length: Int) -> ArticleBlock {
        var out = b
        let len = (b.text as NSString).length
        guard at >= 0, length > 0, at + length <= len else { return b }
        out.text = ArticleEdits.substring(b.text, 0, at) + ArticleEdits.substring(b.text, at + length, len)
        let left = ArticleEdits.clip(b.spans, from: 0, to: at, shift: 0)
        let right = ArticleEdits.clip(b.spans, from: at + length, to: len, shift: at)
        out.spans = ArticleCodec.canonicalSpans(left + right, dropOverlappingLinks: true)
        return out
    }

    /// The block with `text` inserted at `at`; a span running across the point grows with it.
    static func insertText(_ b: ArticleBlock, text: String, at: Int) -> ArticleBlock {
        var out = b
        let len = (b.text as NSString).length
        let o = max(0, min(at, len))
        let n = (text as NSString).length
        out.text = ArticleEdits.substring(b.text, 0, o) + text + ArticleEdits.substring(b.text, o, len)
        out.spans = b.spans.map { s in
            var s = s
            if s.start >= o { s.start += n } else if s.end > o { s.len += n }
            return s
        }
        return out
    }

    // MARK: - Hardware keys

    func segmentKey(_ seg: ArticleTextSegment, _ action: ArticleKeyAction) {
        switch action {
        case .bold: markTapped(.bold)
        case .italic: markTapped(.italic)
        case .underline: markTapped(.underline)
        case .strike: markTapped(.strike)
        case .code: markTapped(.code)
        case .link: linkAction()
        case .heading: applyStyle(.heading)
        case .subheading: applyStyle(.subheading)
        case .text: applyStyle(.text)
        case .numbered: applyStyle(.numbered)
        case .bullet: applyStyle(.bullet)
        case .quote: toggleQuote()
        case .indent:
            if case .code? = currentBlock()?.kind {
                seg.insertText("\t")
            } else {
                indent(by: 1)
            }
        case .outdent: indent(by: -1)
        case .softBreak: softBreak(seg)
        }
    }

    // MARK: - Typing attributes and marks at the caret

    func refreshTypingAttributes(_ seg: ArticleTextSegment) {
        guard seg.markedTextRange == nil, let pos = seg.blockPosition(at: seg.selectedRange.location) else { return }
        let b = seg.blocks[pos.index]
        let prev: ArticleBlock? = pos.index > 0 ? seg.blocks[pos.index - 1] : nil
        var attrs = styler.baseAttributes(for: b, previous: prev)
        if let attr = ArticleBlockAttribute(block: b) { attrs[.fariinBlock] = attr }
        if let label = seg.labels[b.id] { attrs[.fariinListLabel] = label }
        if b.takesSpans {
            if let at = caretMarksAt, let c = currentCaret(), c.blockId != at.blockId || c.offset != at.offset {
                caretMarks = nil
                caretMarksAt = nil
            }
            let marks = caretMarks ?? Self.marksBefore(b, offset: pos.offset)
            if !marks.isEmpty {
                styler.applyInline(marks: marks, link: nil, to: &attrs, block: b)
                attrs[.fariinSpan] = marks
            }
        }
        seg.typingAttributes = attrs
    }

    static func marksBefore(_ b: ArticleBlock, offset: Int) -> ArticleMarks {
        guard !b.text.isEmpty else { return ArticleMarks(bits: 0) }
        let p = offset > 0 ? offset - 1 : 0
        var bits = 0
        for s in b.spans where s.kind != .link && s.start <= p && s.end > p { bits |= ArticleMarks.bit(s.kind) }
        return ArticleMarks(bits: bits)
    }

    /// Each touched block with the part of the selection inside it (block-relative).
    func touchedRanges(_ seg: ArticleTextSegment) -> [(id: String, range: NSRange)] {
        let sel = seg.selectedRange
        let starts = seg.paragraphStarts()
        var out: [(id: String, range: NSRange)] = []
        for (i, b) in seg.blocks.enumerated() {
            let a = starts[i], z = a + (b.text as NSString).length
            if sel.length == 0 {
                if sel.location >= a, sel.location <= z { out.append((b.id, NSRange(location: sel.location - a, length: 0))) }
                continue
            }
            let lo = max(a, sel.location), hi = min(z, sel.location + sel.length)
            if hi > lo || (hi == lo && lo == a && sel.location <= a && sel.location + sel.length > a) {
                out.append((b.id, NSRange(location: lo - a, length: max(0, hi - lo))))
            }
        }
        return out
    }

    /// B, I, U, S, code (4.3.4): remove a mark only when it already covers the whole selection,
    /// else add it to all of it. A bare caret sets what is typed next.
    func markTapped(_ mark: ArticleStyleTray.Mark) {
        if mark == .link { return linkAction() }
        guard let seg = focusedSegment, seg.isFirstResponder, !session.readOnly else { return }
        let kind = mark.spanKind
        let sel = seg.selectedRange
        if sel.length == 0 {
            guard let b = currentBlock(), b.takesSpans, let caret = currentCaret() else { return Haptics.impact(.light) }
            let base = caretMarks ?? Self.marksBefore(b, offset: caret.offset)
            caretMarks = base.contains(kind) ? base.removing(kind) : base.adding(kind)
            caretMarksAt = caret
            refreshTypingAttributes(seg)
            refreshTray()
            return
        }
        let ranges = touchedRanges(seg).filter { r in r.range.length > 0 && (doc.block(r.id)?.takesSpans ?? false) }
        guard !ranges.isEmpty else { return Haptics.impact(.light) }
        let all = ranges.allSatisfy { r in doc.block(r.id).map { ArticleEdits.covers($0, r.range, kind: kind) } ?? false }
        doc.perform(mark.label, caret: nil) { st in
            for r in ranges {
                guard let i = st.blocks.firstIndex(where: { $0.id == r.id }) else { continue }
                st.blocks[i] = all ? ArticleEdits.removing(st.blocks[i], kind: kind, range: r.range)
                                   : ArticleEdits.adding(st.blocks[i], kind: kind, range: r.range)
            }
        }
        seg.selectedRange = sel
        refreshTray()
    }

    func clearFormatting() {
        guard let seg = focusedSegment, seg.isFirstResponder else { return }
        let sel = seg.selectedRange
        let touched = touchedRanges(seg)
        doc.perform("Clear Formatting", caret: nil) { st in
            for r in touched {
                guard let i = st.blocks.firstIndex(where: { $0.id == r.id }) else { continue }
                let len = (st.blocks[i].text as NSString).length
                let range = r.range.length > 0 ? r.range : NSRange(location: 0, length: len)
                st.blocks[i] = ArticleEdits.removing(st.blocks[i], kind: nil, range: range)
            }
        }
        caretMarks = ArticleMarks(bits: 0)
        caretMarksAt = currentCaret()
        seg.selectedRange = sel
        refreshTray()
    }

    // MARK: - Block styles

    func applyStyle(_ style: ArticleStyleTray.Style) {
        guard let seg = focusedSegment, seg.isFirstResponder, !session.readOnly else { return }
        let sel = seg.selectedRange
        let ids = touchedRanges(seg).map(\.id)
        guard !ids.isEmpty else { return }
        doc.perform("Change Style", caret: nil) { st in
            for id in ids {
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { continue }
                let b = st.blocks[i]
                let level = b.listLevel
                let kind: ArticleBlock.Kind
                switch style {
                case .text: kind = .paragraph
                case .heading: kind = .heading
                case .subheading: kind = .subheading
                case .quote:
                    if case .quote = b.kind { kind = b.kind } else { kind = .quote(by: nil) }
                case .bullet: kind = .bullet(level: level)
                case .numbered:
                    if case .numbered = b.kind { kind = b.kind } else { kind = .numbered(level: level, start: nil) }
                }
                if case .code = b.kind, b.text.contains("\t") { continue }   // tabs live only in code
                st.blocks[i] = ArticleEdits.converted(b, to: kind)
            }
        }
        seg.selectedRange = sel
        refreshTypingAttributes(seg)
        refreshChrome()
    }

    /// The row's list button: Text -> bullets -> numbers -> Text.
    func cycleList() {
        guard let b = currentBlock() else { return }
        switch b.kind {
        case .bullet: applyStyle(.numbered)
        case .numbered: applyStyle(.text)
        default: applyStyle(.bullet)
        }
    }

    func toggleQuote() {
        guard let b = currentBlock() else { return }
        if case .quote = b.kind { applyStyle(.text) } else { applyStyle(.quote) }
    }

    func indent(by delta: Int) {
        guard let seg = focusedSegment, seg.isFirstResponder else { return }
        let sel = seg.selectedRange
        let ids = touchedRanges(seg).map(\.id).filter { doc.block($0)?.isList ?? false }
        guard !ids.isEmpty else { return }
        doc.perform(delta > 0 ? "Indent" : "Outdent", caret: nil) { st in
            for id in ids {
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { continue }
                let level = st.blocks[i].listLevel + delta
                guard level >= 0, level <= ArticleContract.maxListLevel else { continue }
                st.blocks[i].kind = Self.kind(st.blocks[i].kind, level: level)
            }
        }
        seg.selectedRange = sel
        refreshTypingAttributes(seg)
    }

    // MARK: - Tray

    func toggleTray() {
        trayOpen.toggle()
        refreshTray()
        tray.isHidden = false
        let open = trayOpen
        tray.transform = open ? CGAffineTransform(translationX: 0, y: 12).scaledBy(x: 0.96, y: 0.96) : .identity
        let animate = {
            self.tray.alpha = open ? 1 : 0
            self.tray.transform = open ? .identity : CGAffineTransform(translationX: 0, y: 12)
        }
        if UIAccessibility.isReduceMotionEnabled {
            tray.transform = .identity
            UIView.animate(withDuration: 0.2, animations: { self.tray.alpha = open ? 1 : 0 }) { _ in self.tray.isHidden = !self.trayOpen }
        } else {
            UIView.animate(springDuration: 0.32, bounce: 0.1, initialSpringVelocity: 0, delay: 0, options: [.allowUserInteraction],
                           animations: animate) { _ in self.tray.isHidden = !self.trayOpen }
        }
        updateScrollInsets()
        refreshChrome()
    }

    func refreshTray() {
        var s = ArticleStyleTray.State()
        guard let seg = focusedSegment, seg.isFirstResponder, let b = currentBlock() else {
            s.style = nil
            s.marksEnabled = false
            s.linkEnabled = false
            tray.apply(s)
            return
        }
        switch b.kind {
        case .paragraph: s.style = .text
        case .heading: s.style = .heading
        case .subheading: s.style = .subheading
        case .quote: s.style = .quote
        case .bullet: s.style = .bullet
        case .numbered: s.style = .numbered
        default: s.style = nil
        }
        s.isList = b.isList
        s.hasSelection = seg.selectedRange.length > 0
        s.marksEnabled = b.takesSpans
        let insideCode = Self.marksBefore(b, offset: currentCaret()?.offset ?? 0).contains(.code)
        s.linkEnabled = b.takesSpans && !insideCode
        var active = Set<ArticleSpan.Kind>()
        if s.hasSelection {
            let ranges = touchedRanges(seg).filter { $0.range.length > 0 }
            for kind in [ArticleSpan.Kind.bold, .italic, .underline, .strike, .code, .link] {
                let on = !ranges.isEmpty && ranges.allSatisfy { r in
                    doc.block(r.id).map { ArticleEdits.covers($0, r.range, kind: kind) } ?? false
                }
                if on { active.insert(kind) }
            }
        } else if let caret = currentCaret() {
            let marks = caretMarks ?? Self.marksBefore(b, offset: caret.offset)
            for kind in [ArticleSpan.Kind.bold, .italic, .underline, .strike, .code] where marks.contains(kind) { active.insert(kind) }
            if linkAtCaret(seg) != nil { active.insert(.link) }
        }
        s.activeMarks = active
        tray.apply(s)
    }

    // MARK: - Emoji keyboard

    func toggleEmoji() {
        guard keyboardShown else {
            if let seg = focusedSegment ?? textSegments.last, let b = seg.blocks.last {
                setCaret(currentCaret() ?? ArticleCaret(blockId: b.id, offset: (b.text as NSString).length))
            }
            return
        }
        observeInputModeChanges()
        // The title has no emoji switch: move the caret to the body first (end of the text the
        // person was last in, else the first text block).
        if titleView.isFirstResponder {
            if let seg = focusedSegment ?? textSegments.first, let b = seg.blocks.last {
                setCaret(ArticleCaret(blockId: b.id, offset: (b.text as NSString).length))
            }
        }
        guard let seg = focusedSegment, seg.isFirstResponder else { return }
        let emojiOn = seg.wantsEmoji
        if !emojiOn, !UITextInputMode.activeInputModes.contains(where: { $0.primaryLanguage == ArticleTextSegment.emojiLanguage }) {
            return
        }
        seg.emojiRequest = !emojiOn
        seg.reloadInputViews()
        refreshChrome()
    }

    /// Keeps the emoji button in step with the real keyboard (the globe key switches it too).
    /// Selector-based, so it goes away with the controller; removed first so it is added once.
    func observeInputModeChanges() {
        let center = NotificationCenter.default
        center.removeObserver(self, name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(articleInputModeChanged(_:)),
                           name: UITextInputMode.currentInputModeDidChangeNotification, object: nil)
    }

    @objc func articleInputModeChanged(_ note: Notification) {
        // The keyboard now shows what the person (or our request) picked: follow it from here on.
        for seg in textSegments { seg.emojiRequest = nil }
        refreshChrome()
    }

    // MARK: - Links (4.3.8)

    func linkAtCaret(_ seg: ArticleTextSegment) -> ArticleLinkHit? {
        guard let pos = seg.blockPosition(at: seg.selectedRange.location) else { return nil }
        let b = seg.blocks[pos.index]
        let o = pos.offset
        guard let s = b.spans.first(where: { $0.kind == .link && $0.start <= o && o < $0.end }), let url = s.url else { return nil }
        return ArticleLinkHit(url: url, blockId: b.id, range: s.range)
    }

    func linkAction() {
        guard !session.readOnly, let seg = focusedSegment, seg.isFirstResponder,
              let pos = seg.blockPosition(at: seg.selectedRange.location) else { return }
        let b = seg.blocks[pos.index]
        guard b.takesSpans else {
            Haptics.impact(.light)
            return showTip("Links can't go in this style")
        }
        let len = (b.text as NSString).length
        let sel = seg.selectedRange
        var range = NSRange(location: pos.offset, length: 0)
        var existing: String?
        if sel.length > 0 {
            range = NSRange(location: pos.offset, length: min(sel.length, len - pos.offset))
            existing = b.spans.first { $0.kind == .link && $0.start < range.location + range.length && $0.end > range.location }?.url
        } else if let hit = linkAtCaret(seg) {
            range = hit.range
            existing = hit.url
        }
        let id = b.id
        let shown = range.length > 0 ? (b.text as NSString).substring(with: range) : nil
        ArticleLinkAlertDoor.show(isEdit: existing != nil, shownAs: shown, address: existing ?? "", accent: theme.accent,
                                  onSave: { [weak self] words, address in
            guard let self else { return true }
            let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
            if typed.isEmpty {
                if existing != nil { self.removeLink(id, range: range) }
                return true
            }
            guard let url = ArticleLinks.clean(typed) else { return false }
            if range.length > 0 {
                self.doc.perform(existing == nil ? "Add Link" : "Edit Link", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    st.blocks[i] = ArticleEdits.adding(st.blocks[i], kind: .link, range: range, url: url)
                }
                self.setCaret(ArticleCaret(blockId: id, offset: range.location + range.length))
            } else {
                var text = ArticleHygiene.stripRefused(words, allowNewline: false, allowTab: false)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty { text = ArticleLinks.host(of: url) ?? typed }
                text = text.precomposedStringWithCanonicalMapping
                let n = (text as NSString).length
                if self.charCount + text.unicodeScalars.count > ArticleLimits.charsMax { return false }
                self.doc.perform("Add Link", caret: nil) { st in
                    guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                    var nb = Self.insertText(st.blocks[i], text: text, at: range.location)
                    nb = ArticleEdits.adding(nb, kind: .link, range: NSRange(location: range.location, length: n), url: url)
                    st.blocks[i] = nb
                }
                self.setCaret(ArticleCaret(blockId: id, offset: range.location + n))
            }
            return true
        }, onRemove: existing == nil ? nil : { [weak self] in
            self?.removeLink(id, range: range)
        })
    }

    private func removeLink(_ id: String, range: NSRange) {
        doc.perform("Remove Link", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            st.blocks[i] = ArticleEdits.removing(st.blocks[i], kind: .link, range: range)
        }
    }

    func openLinkAtCaret() {
        guard let seg = focusedSegment, let hit = linkAtCaret(seg), let url = URL(string: hit.url) else { return }
        UIApplication.shared.open(url)
    }

    // MARK: - Objects: select, move, remove

    func objectTapped(_ id: String) {
        guard !session.readOnly else { return }
        view.endEditing(true)
        selectObject(id, keepFocus: false)
    }

    func selectObject(_ id: String, keepFocus: Bool = false) {
        selectedObjectId = id
        refreshObjectSelection()
        if let row = rows["o:" + id] {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let r = row.convert(row.bounds, to: self.scroll)
                self.scroll.scrollRectToVisible(r.insetBy(dx: 0, dy: -24), animated: true)
            }
        }
    }

    func clearObjectSelection() {
        guard selectedObjectId != nil else { return }
        selectedObjectId = nil
        objectSelectCaret = nil
        refreshObjectSelection()
    }

    func refreshObjectSelection() {
        for row in rows.values {
            guard let obj = row.content as? ArticleObjectView else { continue }
            obj.isSelectedObject = obj.blockId == selectedObjectId
        }
    }

    func removeObject(_ id: String) {
        guard let b = doc.block(id) else { return }
        let name: String
        switch b.kind {
        case .image: name = "Delete Picture"
        case .divider: name = "Delete Divider"
        default: name = "Delete"
        }
        let next = doc.index(of: id).flatMap { i in i + 1 < doc.state.blocks.count ? doc.state.blocks[i + 1] : nil }
        selectedObjectId = nil
        doc.perform(name, caret: nil) { st in st.blocks.removeAll { $0.id == id } }
        Haptics.impact(.light)
        if let next, next.isText { setCaret(ArticleCaret(blockId: next.id, offset: 0)) }
    }

    func moveObject(_ id: String, by delta: Int) {
        guard let i = doc.index(of: id) else { return }
        let j = i + delta
        guard j >= 0, j < doc.state.blocks.count else { return }
        doc.perform("Move", caret: nil) { st in
            st.blocks.swapAt(i, j)
        }
        selectObject(id, keepFocus: false)
        if let k = doc.index(of: id) {
            UIAccessibility.post(notification: .announcement, argument: "Moved to position \(k + 1) of \(doc.state.blocks.count)")
        }
    }

    // MARK: - Drag to move (long press)

    @objc func objectLongPress(_ g: UILongPressGestureRecognizer) {
        guard !session.readOnly, let row = g.view as? ArticleSegmentRow, let obj = row.content as? ArticleObjectView else { return }
        let y = g.location(in: scroll).y
        switch g.state {
        case .began:
            guard let snap = row.snapshotView(afterScreenUpdates: false) else { return }
            snap.frame = row.convert(row.bounds, to: scroll)
            snap.layer.shadowColor = UIColor.black.cgColor
            snap.layer.shadowOpacity = 0.18
            snap.layer.shadowRadius = 16
            snap.layer.shadowOffset = CGSize(width: 0, height: 8)
            scroll.addSubview(snap)
            UIView.animate(withDuration: 0.18) {
                snap.transform = CGAffineTransform(scaleX: 0.96, y: 0.96)
                row.alpha = 0.25
            }
            Haptics.impact(.light)
            view.endEditing(true)
            drag = ArticleObjectDrag(blockId: obj.blockId, row: row, snapshot: snap, grabOffset: y - snap.center.y)
        case .changed:
            guard let d = drag else { return }
            d.snapshot.center.y = y - d.grabOffset
            autoScrollForDrag(g)
            d.target = dropTarget(at: y)
            showDropMarker(d.target)
        case .ended:
            finishDrag(commit: true)
        default:
            finishDrag(commit: false)
        }
    }

    private func bodyRows() -> [ArticleSegmentRow] {
        stack.arrangedSubviews.compactMap { $0 as? ArticleSegmentRow }.filter { $0.kind == .text || $0.kind == .object }
    }

    /// The gap nearest to `y`: index k = before body row k (k == count: the end).
    private func dropTarget(at y: CGFloat) -> Int? {
        let body = bodyRows()
        guard !body.isEmpty else { return nil }
        var best: (k: Int, d: CGFloat)?
        for k in 0...body.count {
            let gy = gapY(k, body)
            let d = abs(gy - y)
            if best == nil || d < best!.d { best = (k, d) }
        }
        return best?.k
    }

    private func gapY(_ k: Int, _ body: [ArticleSegmentRow]) -> CGFloat {
        if k == 0 { return body[0].convert(body[0].bounds, to: scroll).minY }
        let above = body[k - 1].convert(body[k - 1].bounds, to: scroll)
        if k == body.count { return above.maxY }
        let below = body[k].convert(body[k].bounds, to: scroll)
        return (above.maxY + below.minY) / 2
    }

    private func showDropMarker(_ k: Int?) {
        guard let k else { dropMarker.isHidden = true; return }
        let body = bodyRows()
        let y = gapY(k, body)
        let column = ArticleTheme.columnWidth(for: view.bounds.width, safeInsets: view.safeAreaInsets)
        dropMarker.backgroundColor = theme.accent
        dropMarker.layer.cornerRadius = 2
        dropMarker.frame = CGRect(x: (view.bounds.width - column) / 2, y: y - 2, width: column, height: 4)
        if dropMarker.superview == nil { scroll.addSubview(dropMarker) }
        dropMarker.isHidden = false
    }

    private func autoScrollForDrag(_ g: UILongPressGestureRecognizer) {
        let p = g.location(in: view)
        let top = scroll.frame.minY + 60
        let bottom = scroll.frame.maxY - 60
        var dy: CGFloat = 0
        if p.y < top { dy = -12 } else if p.y > bottom { dy = 12 }
        guard dy != 0 else { return }
        let maxY = max(0, scroll.contentSize.height + scroll.adjustedContentInset.bottom - scroll.bounds.height)
        let y = min(max(-scroll.adjustedContentInset.top, scroll.contentOffset.y + dy), maxY)
        scroll.contentOffset.y = y
    }

    private func finishDrag(commit: Bool) {
        guard let d = drag else { return }
        drag = nil
        dropMarker.isHidden = true
        let body = bodyRows()
        if commit, let k = d.target, let from = doc.index(of: d.blockId) {
            var dest = doc.state.blocks.count
            if k < body.count {
                let row = body[k]
                if let seg = row.content as? ArticleTextSegment, let first = seg.blocks.first, let i = doc.index(of: first.id) {
                    dest = i
                } else if let obj = row.content as? ArticleObjectView, let i = doc.index(of: obj.blockId) {
                    dest = i
                }
            }
            if dest != from, dest != from + 1 {
                doc.perform("Move", caret: nil) { st in
                    ArticleEdits.move(&st.blocks, range: from..<(from + 1), to: dest)
                }
                Haptics.impact(.light)
            }
        }
        UIView.animate(withDuration: 0.2, animations: {
            d.snapshot.alpha = 0
            d.row.alpha = 1
            if let r = self.rows["o:" + d.blockId] { r.alpha = 1 }
        }) { _ in d.snapshot.removeFromSuperview() }
    }
}
