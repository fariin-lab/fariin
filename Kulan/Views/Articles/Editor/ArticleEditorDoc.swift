import UIKit

// ARTICLE EDITOR MODEL (SPEC.md 4.3.1). The editing model is the ONLY source of truth: the text views
// report what was typed, every other change (Enter, a style, a picture, a move, paste, undo) is an
// operation here, and the views are rebuilt from the result. Each operation saves the state before it
// on ONE undo manager, so undo and redo are whole snapshots: nothing can drift between the model and a
// text view's own undo stack (the text views' registrations are switched off, see ArticleUndoManager).

/// Where the caret is, by block: survives every rebuild of the views.
struct ArticleCaret: Equatable {
    /// A block id, or `ArticleCaret.titleId` for the title field.
    var blockId: String
    /// UTF-16 offset in the block's text.
    var offset: Int
    /// A selection inside the same block (0 = a caret).
    var length: Int = 0

    static let titleId = "#title"
}

/// The one undo manager of the editor. Registration stays OFF, so the UITextViews (which return this
/// manager, so shake and the three-finger gestures reach it) cannot add their own typing records;
/// only `record` switches it on for a moment. Snapshots restore the whole model.
final class ArticleUndoManager: UndoManager {
    override init() {
        super.init()
        levelsOfUndo = 200
        disableUndoRegistration()
    }

    func record(named name: String?, _ action: @escaping () -> Void) {
        enableUndoRegistration()
        registerUndo(withTarget: self) { _ in action() }
        if let name { setActionName(name) }
        disableUndoRegistration()
    }
}

@MainActor final class ArticleEditorDoc {
    struct State: Equatable {
        var title: String
        var cover: ArticleCover?
        var blocks: [ArticleBlock]
        /// The summary as written in the publish sheet; only sent when `sumEdited`.
        var sum: String
        var sumEdited: Bool
    }

    enum Change {
        /// Typing inside a text segment: that view already shows it, nothing is rebuilt.
        case typing
        /// The title field changed (typing).
        case title
        /// Blocks, cover or picture fields changed: views are rebuilt, the caret goes to `caret`.
        case structure(caret: ArticleCaret?)
    }

    private(set) var state: State
    /// Fields the editor never changes (v, rev, files, times): kept for `makeDoc`.
    private var base: ArticleDoc
    let undo = ArticleUndoManager()

    /// Every change, after it is applied.
    var onChange: ((Change) -> Void)?
    /// After undo / redo / a reload: the views rebuild everything and put the caret back.
    var onRestore: ((ArticleCaret?) -> Void)?
    /// The caret right now (for the snapshot an operation saves).
    var caretProvider: (() -> ArticleCaret?)?

    // Typing groups (4.3.1: word / 1 s pause / caret jump).
    private var typingOpen = false
    private var lastTypingAt = Date.distantPast
    private var lastTypingCaret: ArticleCaret?
    private var lastTypedSpace = false

    init(doc: ArticleDoc) {
        base = doc
        let edited = !doc.sumAuto && !doc.sum.isEmpty
        state = State(title: doc.title, cover: doc.cover, blocks: Self.normalized(doc.blocks),
                      sum: doc.sum, sumEdited: edited)
    }

    // MARK: Export

    /// The document as it is on screen: what autosave and Publish send (R10).
    func makeDoc() -> ArticleDoc {
        var d = base
        d.title = state.title
        d.cover = state.cover
        d.blocks = state.blocks
        // An unedited summary goes as "" so the server builds it (and keeps `sumAuto`).
        d.sum = state.sumEdited ? state.sum : ""
        d.sumAuto = !state.sumEdited
        return d
    }

    /// A new document from the session (conflict resolved, restored, picture landed elsewhere):
    /// undo history is dropped, because its snapshots belong to the old text.
    func reload(_ doc: ArticleDoc, caret: ArticleCaret?) {
        base = doc
        state = State(title: doc.title, cover: doc.cover, blocks: Self.normalized(doc.blocks),
                      sum: state.sumEdited ? state.sum : doc.sum, sumEdited: state.sumEdited)
        undo.removeAllActions()
        closeTypingGroup()
        onRestore?(caret)
    }

    // MARK: Lookups

    func index(of id: String) -> Int? { state.blocks.firstIndex { $0.id == id } }
    func block(_ id: String) -> ArticleBlock? { index(of: id).map { state.blocks[$0] } }

    var pictureCount: Int { state.blocks.reduce(0) { $0 + ($1.image != nil ? 1 : 0) } }

    // MARK: Typing

    /// A text segment's blocks after typing (ids `oldIds`, contiguous in the model) are now `new`.
    func applyTyping(replacing oldIds: [String], with new: [ArticleBlock], caret: ArticleCaret?, typed: String?) {
        guard let first = oldIds.first, let start = index(of: first) else { return }
        let end = start + oldIds.count
        guard end <= state.blocks.count else { return }
        var next = state
        next.blocks.replaceSubrange(start..<end, with: new)
        guard next != state else { return }
        openTypingGroupIfNeeded(caret: caret, typed: typed)
        state = next
        onChange?(.typing)
    }

    func applyTitleTyping(_ title: String, caret: ArticleCaret?, typed: String?) {
        guard title != state.title else { return }
        openTypingGroupIfNeeded(caret: caret, typed: typed)
        state.title = title
        onChange?(.title)
    }

    /// Typing in a field that is not body text (a caption, alt text): grouped like typing, no rebuild.
    /// `key` names the field for grouping (one group per field and pause).
    func applyFieldTyping(key: String, _ body: (inout State) -> Void) {
        var next = state
        body(&next)
        guard next != state else { return }
        openTypingGroupIfNeeded(caret: ArticleCaret(blockId: key, offset: 0), typed: nil)
        state = next
        onChange?(.typing)
    }

    private func openTypingGroupIfNeeded(caret: ArticleCaret?, typed: String?) {
        let now = Date()
        var start = !typingOpen || now.timeIntervalSince(lastTypingAt) > 1.0
        if let caret, let last = lastTypingCaret {
            if caret.blockId != last.blockId || abs(caret.offset - last.offset) > 8 { start = true }
        }
        let isSpace = typed.map { !$0.isEmpty && $0.allSatisfy(\.isWhitespace) } ?? false
        // A new word after a space starts a new group, like the system keyboard's undo.
        if lastTypedSpace, !isSpace, typed != nil { start = true }
        if start {
            let before = state
            let beforeCaret = lastTypingCaret ?? caretProvider?()
            register(before, caret: beforeCaret, name: "Typing")
            typingOpen = true
        }
        lastTypedSpace = isSpace
        lastTypingAt = now
        lastTypingCaret = caret
    }

    /// The caret moved by itself (a tap, an arrow key): the next keystroke starts a new undo step.
    func closeTypingGroup() {
        typingOpen = false
        lastTypingCaret = nil
        lastTypedSpace = false
    }

    // MARK: Operations (each one is a named undo step)

    /// Applies `body` to a copy of the state; registers the old state for undo when anything changed.
    @discardableResult
    func perform(_ name: String?, caret: ArticleCaret?, _ body: (inout State) -> Void) -> Bool {
        let before = state
        var next = state
        body(&next)
        next.blocks = Self.normalized(next.blocks)
        guard next != before else { return false }
        closeTypingGroup()
        register(before, caret: caretProvider?(), name: name)
        state = next
        onChange?(.structure(caret: caret))
        return true
    }

    /// A change that is not an undo step (a picture's upload landed: `local:` -> real reference).
    func silentlyReplaceImageKey(_ old: String, with new: String) {
        var changed = false
        for i in state.blocks.indices {
            if case .image(var img) = state.blocks[i].kind, img.k == old {
                img.k = new
                state.blocks[i].kind = .image(img)
                changed = true
            }
        }
        if state.cover?.k == old { state.cover?.k = new; changed = true }
        if changed { onChange?(.typing) }
    }

    func setSummary(_ text: String, edited: Bool) {
        state.sum = text
        state.sumEdited = edited
    }

    private func register(_ snapshot: State, caret: ArticleCaret?, name: String?) {
        // Undo and redo always run on the main thread (the island, shake, the three-finger gestures).
        undo.record(named: name) { [weak self] in
            MainActor.assumeIsolated { self?.restore(snapshot, caret: caret, name: name) }
        }
    }

    private func restore(_ snapshot: State, caret: ArticleCaret?, name: String?) {
        let current = state
        let currentCaret = caretProvider?()
        register(current, caret: currentCaret, name: name)
        state = snapshot
        closeTypingGroup()
        onRestore?(caret)
    }

    /// Always at least one block, and a text block at the end (the caret needs somewhere to go after
    /// the last picture or divider).
    static func normalized(_ blocks: [ArticleBlock]) -> [ArticleBlock] {
        var out = blocks
        if out.last.map({ !$0.isText }) ?? true { out.append(.paragraph()) }
        return out
    }
}

// MARK: - Block edits (pure; used inside `perform`)

enum ArticleEdits {
    /// The part of `spans` inside [a, b), moved so `a` lands on `shift`.
    static func clip(_ spans: [ArticleSpan], from a: Int, to b: Int, shift: Int) -> [ArticleSpan] {
        var out: [ArticleSpan] = []
        for s in spans {
            let lo = max(s.start, a), hi = min(s.end, b)
            guard hi > lo else { continue }
            var c = s
            c.start = lo - a + shift
            c.len = hi - lo
            out.append(c)
        }
        return out
    }

    static func utf16Count(_ s: String) -> Int { (s as NSString).length }

    static func substring(_ s: String, _ from: Int, _ to: Int) -> String {
        let ns = s as NSString
        let a = max(0, min(from, ns.length)), b = max(a, min(to, ns.length))
        return ns.substring(with: NSRange(location: a, length: b - a))
    }

    /// Splits block `i` at `offset`: the left half keeps the id, the right half gets a new id and
    /// `rightKind` (nil = the same kind). Returns the right half's id.
    @discardableResult
    static func split(_ blocks: inout [ArticleBlock], at i: Int, offset: Int, rightKind: ArticleBlock.Kind? = nil) -> String {
        let b = blocks[i]
        let n = utf16Count(b.text)
        let o = max(0, min(offset, n))
        var left = b
        left.text = substring(b.text, 0, o)
        left.spans = clip(b.spans, from: 0, to: o, shift: 0)
        var rightKindValue = rightKind ?? b.kind
        // A numbered run keeps counting: only the first item may carry a start number.
        if case .numbered(let l, _) = rightKindValue { rightKindValue = .numbered(level: l, start: nil) }
        var right = ArticleBlock(id: ArticleContract.newBlockId(), kind: rightKindValue)
        right.text = substring(b.text, o, n)
        right.spans = clip(b.spans, from: o, to: n, shift: 0)
        // The attribution goes with the end of a quote (it is drawn under the last line).
        if case .quote(let by) = b.kind, rightKind == nil {
            left.kind = .quote(by: nil)
            right.kind = .quote(by: by)
        }
        right = converted(right, to: right.kind)
        blocks[i] = left
        blocks.insert(right, at: i + 1)
        return right.id
    }

    /// Merges block `i` into block `i - 1` (the earlier block's type wins). Returns the caret offset
    /// in the merged block (the join).
    @discardableResult
    static func mergeIntoPrevious(_ blocks: inout [ArticleBlock], at i: Int) -> Int {
        guard i > 0, blocks[i - 1].isText, blocks[i].isText else { return 0 }
        var prev = blocks[i - 1]
        let cur = blocks[i]
        let join = utf16Count(prev.text)
        let curText = prev.takesSoftBreaks ? cur.text : cur.text.replacingOccurrences(of: "\n", with: " ")
        prev.text += curText
        if prev.takesSpans {
            let shifted = cur.spans.map { s -> ArticleSpan in var s = s; s.start += join; return s }
            prev.spans = ArticleCodec.canonicalSpans(prev.spans + shifted, dropOverlappingLinks: true)
        }
        if case .quote(let by) = prev.kind, case .quote(let curBy) = cur.kind, by == nil {
            prev.kind = .quote(by: curBy)
        }
        blocks[i - 1] = prev
        blocks.remove(at: i)
        return join
    }

    /// The block as `kind`: spans dropped where the type takes none, soft breaks turned into spaces
    /// where the type takes none (same UTF-16 length, so nothing else moves).
    static func converted(_ b: ArticleBlock, to kind: ArticleBlock.Kind) -> ArticleBlock {
        var out = b
        out.kind = kind
        if !out.takesSpans { out.spans = [] }
        if !out.takesSoftBreaks, out.text.contains("\n") {
            out.text = out.text.replacingOccurrences(of: "\n", with: " ")
        }
        return out
    }

    // MARK: Marks

    /// Spans of `kind` cover every UTF-16 unit of `range` (a non-empty range).
    static func covers(_ b: ArticleBlock, _ range: NSRange, kind: ArticleSpan.Kind) -> Bool {
        guard range.length > 0 else { return false }
        var pos = range.location
        let end = range.location + range.length
        let same = b.spans.filter { $0.kind == kind }.sorted { $0.start < $1.start }
        for s in same where s.start <= pos && s.end > pos {
            pos = s.end
            if pos >= end { return true }
        }
        // Touching spans of the same kind are merged canonically, but check the rest anyway.
        var changed = true
        while changed && pos < end {
            changed = false
            for s in same where s.start <= pos && s.end > pos {
                pos = s.end
                changed = true
            }
        }
        return pos >= end
    }

    /// Removes `kind` from `range` (cuts spans around it).
    static func subtract(_ spans: [ArticleSpan], kind: ArticleSpan.Kind?, range: NSRange) -> [ArticleSpan] {
        let a = range.location, z = range.location + range.length
        var out: [ArticleSpan] = []
        for s in spans {
            guard kind == nil || s.kind == kind, s.end > a, s.start < z else {
                out.append(s)
                continue
            }
            if s.start < a { var l = s; l.len = a - s.start; out.append(l) }
            if s.end > z { var r = s; r.start = z; r.len = s.end - z; out.append(r) }
        }
        return out
    }

    /// Adds `kind` over `range` (canonical merge), keeping inline code and links apart (1.4).
    static func adding(_ b: ArticleBlock, kind: ArticleSpan.Kind, range: NSRange, url: String? = nil) -> ArticleBlock {
        guard b.takesSpans, range.length > 0 else { return b }
        var out = b
        var spans = b.spans
        if kind == .code { spans = subtract(spans, kind: .link, range: range) }
        if kind == .link { spans = subtract(subtract(spans, kind: .link, range: range), kind: .code, range: range) }
        spans.append(ArticleSpan(start: range.location, len: range.length, kind: kind, url: kind == .link ? url : nil))
        out.spans = ArticleCodec.canonicalSpans(spans, dropOverlappingLinks: true)
        return out
    }

    static func removing(_ b: ArticleBlock, kind: ArticleSpan.Kind?, range: NSRange) -> ArticleBlock {
        var out = b
        out.spans = ArticleCodec.canonicalSpans(subtract(b.spans, kind: kind, range: range), dropOverlappingLinks: true)
        return out
    }

    // MARK: Sections (outline moves)

    /// The heading level for section moves: h1 = 1, h2 = 2, others nil.
    static func headingLevel(_ b: ArticleBlock) -> Int? {
        switch b.kind {
        case .heading: return 1
        case .subheading: return 2
        default: return nil
        }
    }

    /// The range a heading carries when it moves: itself up to the next heading of the same or a
    /// higher level. Any other block is just itself.
    static func sectionRange(_ blocks: [ArticleBlock], at i: Int) -> Range<Int> {
        guard let level = headingLevel(blocks[i]) else { return i..<(i + 1) }
        var j = i + 1
        while j < blocks.count {
            if let l = headingLevel(blocks[j]), l <= level { break }
            j += 1
        }
        return i..<j
    }

    /// Moves `range` so it starts before the block that is at `destination` now (indices of the
    /// array before the move; `destination == count` = the end).
    static func move(_ blocks: inout [ArticleBlock], range: Range<Int>, to destination: Int) {
        guard !range.isEmpty, destination < range.lowerBound || destination > range.upperBound else { return }
        let moving = Array(blocks[range])
        blocks.removeSubrange(range)
        let dest = destination > range.upperBound ? destination - range.count : destination
        blocks.insert(contentsOf: moving, at: max(0, min(dest, blocks.count)))
    }
}
