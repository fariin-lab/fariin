import Foundation
import UIKit

// ARTICLE TEXT <-> ATTRIBUTED STRING (SPEC.md 4.1). One conversion for the reader and the editor.
//
// In an attributed string every paragraph is ONE text block: paragraphs are separated by "\n", and a
// soft break inside a paragraph is U+2028 (both one UTF-16 unit, so a span offset never moves when
// one is swapped for the other). Each paragraph carries `.fariinBlock` (id, type, level, start, by)
// on every character including its "\n". Inline marks ride as `.fariinSpan` (bold, italic, ...) and
// links as `.fariinLink` (the URL string); fonts, colours and the like come from a styler, so the
// model never depends on how it is drawn. `blocks(from:)` reads it all back: the round trip is exact.

extension NSAttributedString.Key {
    /// `ArticleBlockAttribute`: which block a paragraph is.
    static let fariinBlock = NSAttributedString.Key("fariinBlock")
    /// `ArticleMarks`: the b / i / u / st / c marks on a run.
    static let fariinSpan = NSAttributedString.Key("fariinSpan")
    /// String: the link URL on a run.
    static let fariinLink = NSAttributedString.Key("fariinLink")
    /// String: the list marker drawn for a numbered paragraph ("1.", "a.", "iv."), set by the builder.
    static let fariinListLabel = NSAttributedString.Key("fariinListLabel")
}

/// The block a paragraph belongs to. An NSObject with value equality, so attribute runs coalesce and
/// compare reliably (a bridged Swift struct compares by identity in some paths).
final class ArticleBlockAttribute: NSObject {
    let id: String
    /// Wire `t`: p, h1, h2, quote, pull, ul, ol, code.
    let type: String
    let level: Int
    let start: Int?
    let by: String?

    init(id: String, type: String, level: Int = 0, start: Int? = nil, by: String? = nil) {
        self.id = id
        self.type = type
        self.level = level
        self.start = start
        self.by = by
    }

    convenience init?(block: ArticleBlock) {
        switch block.kind {
        case .paragraph: self.init(id: block.id, type: "p")
        case .heading: self.init(id: block.id, type: "h1")
        case .subheading: self.init(id: block.id, type: "h2")
        case .pull: self.init(id: block.id, type: "pull")
        case .code: self.init(id: block.id, type: "code")
        case .quote(let by): self.init(id: block.id, type: "quote", by: by)
        case .bullet(let l): self.init(id: block.id, type: "ul", level: l)
        case .numbered(let l, let n): self.init(id: block.id, type: "ol", level: l, start: n)
        case .image, .divider, .unknown: return nil
        }
    }

    /// The block kind this attribute names (an unexpected type reads as a paragraph).
    var kind: ArticleBlock.Kind {
        switch type {
        case "h1": return .heading
        case "h2": return .subheading
        case "pull": return .pull
        case "code": return .code
        case "quote": return .quote(by: by)
        case "ul": return .bullet(level: min(max(level, 0), ArticleContract.maxListLevel))
        case "ol": return .numbered(level: min(max(level, 0), ArticleContract.maxListLevel), start: start)
        default: return .paragraph
        }
    }

    func with(id: String? = nil, type: String? = nil, level: Int? = nil, start: Int?? = nil,
              by: String?? = nil) -> ArticleBlockAttribute {
        ArticleBlockAttribute(id: id ?? self.id, type: type ?? self.type, level: level ?? self.level,
                              start: start ?? self.start, by: by ?? self.by)
    }

    override func isEqual(_ object: Any?) -> Bool {
        guard let o = object as? ArticleBlockAttribute else { return false }
        return id == o.id && type == o.type && level == o.level && start == o.start && by == o.by
    }

    override var hash: Int {
        var h = Hasher()
        h.combine(id)
        h.combine(type)
        h.combine(level)
        h.combine(start)
        h.combine(by)
        return h.finalize()
    }
}

/// The inline marks on a run (links are separate: `.fariinLink`).
final class ArticleMarks: NSObject {
    static let bold = 1, italic = 2, underline = 4, strike = 8, code = 16
    let bits: Int

    init(bits: Int) { self.bits = bits }

    static func bit(_ kind: ArticleSpan.Kind) -> Int {
        switch kind {
        case .bold: return bold
        case .italic: return italic
        case .underline: return underline
        case .strike: return strike
        case .code: return code
        case .link: return 0
        }
    }

    func contains(_ kind: ArticleSpan.Kind) -> Bool { bits & Self.bit(kind) != 0 }
    func adding(_ kind: ArticleSpan.Kind) -> ArticleMarks { ArticleMarks(bits: bits | Self.bit(kind)) }
    func removing(_ kind: ArticleSpan.Kind) -> ArticleMarks { ArticleMarks(bits: bits & ~Self.bit(kind)) }
    var isEmpty: Bool { bits == 0 }

    override func isEqual(_ object: Any?) -> Bool { (object as? ArticleMarks)?.bits == bits }
    override var hash: Int { bits }
}

/// How text is drawn: the reader and the editor pass `ArticleStyler` (ArticleBlockRendering.swift);
/// tests pass a styler that adds nothing.
protocol ArticleInlineStyling {
    /// Font, colour, paragraph style and kern for a whole block. `previous` = the block above in the
    /// same text (nil = first, or the reader's one-block cells): the gap above comes from it.
    func baseAttributes(for block: ArticleBlock, previous: ArticleBlock?) -> [NSAttributedString.Key: Any]
    /// Turns marks and a link into visual attributes on top of `attrs` (the base of this block).
    func applyInline(marks: ArticleMarks?, link: String?, to attrs: inout [NSAttributedString.Key: Any],
                     block: ArticleBlock)
}

/// Adds nothing: the model attributes alone (tests, pasteboard).
struct ArticlePlainStyling: ArticleInlineStyling {
    func baseAttributes(for block: ArticleBlock, previous: ArticleBlock?) -> [NSAttributedString.Key: Any] { [:] }
    func applyInline(marks: ArticleMarks?, link: String?, to attrs: inout [NSAttributedString.Key: Any],
                     block: ArticleBlock) {}
}

enum ArticleText {
    static let lineSeparator: Character = "\u{2028}"
    static let paragraphSeparatorScalar: Unicode.Scalar = "\u{2029}"

    /// Wire "\n" -> U+2028 for drawing and editing. Same UTF-16 length.
    static func displayText(_ wire: String) -> String {
        wire.contains("\n") ? wire.replacingOccurrences(of: "\n", with: "\u{2028}") : wire
    }

    /// U+2028 back to "\n" where the type takes soft breaks, to a space where it does not (headings,
    /// list items, pull quotes). Same UTF-16 length either way, so spans stay put.
    static func wireText(_ displayed: String, kind: ArticleBlock.Kind) -> String {
        guard displayed.contains("\u{2028}") else { return displayed }
        let allows: Bool
        switch kind {
        case .paragraph, .quote, .code: allows = true
        default: allows = false
        }
        return displayed.replacingOccurrences(of: "\u{2028}", with: allows ? "\n" : " ")
    }

    // MARK: Blocks -> attributed

    /// One text block, no trailing separator (a reader cell, the measurer).
    static func attributed(_ block: ArticleBlock, styling: ArticleInlineStyling, previous: ArticleBlock? = nil,
                           listLabel: String? = nil) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        append(block, to: out, styling: styling, previous: previous, listLabel: listLabel, separator: false)
        return out
    }

    /// Several text blocks as one text (the editor's segment): one paragraph per block, "\n" between.
    /// Object blocks (pictures, dividers, unknown) are skipped; the editor keeps those in their own
    /// segments. List labels are worked out from `context` (the whole body), so numbering continues
    /// across segments; pass nil to number within `blocks` only.
    static func attributed(blocks: [ArticleBlock], styling: ArticleInlineStyling, previousOfFirst: ArticleBlock? = nil,
                           context: [ArticleBlock]? = nil) -> NSMutableAttributedString {
        let out = NSMutableAttributedString()
        let labels = ArticleNumbering.labels(context ?? blocks)
        let text = blocks.filter(\.isText)
        var previous = previousOfFirst
        for (i, b) in text.enumerated() {
            append(b, to: out, styling: styling, previous: previous, listLabel: labels[b.id],
                   separator: i < text.count - 1)
            previous = b
        }
        return out
    }

    private static func append(_ block: ArticleBlock, to out: NSMutableAttributedString, styling: ArticleInlineStyling,
                               previous: ArticleBlock?, listLabel: String?, separator: Bool) {
        guard let blockAttr = ArticleBlockAttribute(block: block) else { return }
        var base = styling.baseAttributes(for: block, previous: previous)
        base[.fariinBlock] = blockAttr
        if let listLabel { base[.fariinListLabel] = listLabel }
        let text = displayText(block.text) as NSString
        let start = out.length
        out.append(NSAttributedString(string: text as String, attributes: base))
        if separator { out.append(NSAttributedString(string: "\n", attributes: base)) }
        guard block.takesSpans, !block.spans.isEmpty, text.length > 0 else { return }
        // Cut the text at every span edge; each piece gets the marks and link that cover it.
        var edges = Set<Int>([0, text.length])
        for s in block.spans where s.start >= 0 && s.end <= text.length {
            edges.insert(s.start)
            edges.insert(s.end)
        }
        let sorted = edges.sorted()
        for i in 0..<(sorted.count - 1) {
            let a = sorted[i], b = sorted[i + 1]
            guard b > a else { continue }
            var bits = 0
            var link: String?
            for s in block.spans where s.start <= a && s.end >= b {
                if s.kind == .link { link = s.url } else { bits |= ArticleMarks.bit(s.kind) }
            }
            guard bits != 0 || link != nil else { continue }
            var attrs = base
            let marks = bits != 0 ? ArticleMarks(bits: bits) : nil
            if let marks { attrs[.fariinSpan] = marks }
            if let link { attrs[.fariinLink] = link }
            styling.applyInline(marks: marks, link: link, to: &attrs, block: block)
            out.setAttributes(attrs, range: NSRange(location: start + a, length: b - a))
        }
    }

    // MARK: Attributed -> blocks

    /// Every paragraph back to a block: id and type from `.fariinBlock`, text with "\n" soft breaks,
    /// canonical spans from `.fariinSpan` / `.fariinLink`. A paragraph without the attribute (typed
    /// into an empty text, pasted) becomes a new paragraph block with a fresh id. Ids seen twice (a
    /// split paragraph keeps the attribute on both halves) keep the first and give the rest new ids.
    static func blocks(from text: NSAttributedString, fallbackAttribute: ArticleBlockAttribute? = nil) -> [ArticleBlock] {
        let ns = text.string as NSString
        var out: [ArticleBlock] = []
        var seen = Set<String>()
        for range in paragraphRanges(ns) {
            var attr: ArticleBlockAttribute?
            if range.length > 0 {
                attr = text.attribute(.fariinBlock, at: range.location, effectiveRange: nil) as? ArticleBlockAttribute
            } else if range.location < ns.length {
                attr = text.attribute(.fariinBlock, at: range.location, effectiveRange: nil) as? ArticleBlockAttribute
            }
            // The last paragraph, when empty, has no character to carry the attribute: the caller
            // passes what it knows (the editor: its typing attributes).
            if attr == nil, range.length == 0, range.location == ns.length {
                attr = fallbackAttribute
            }
            var b = block(from: text, range: range, attribute: attr)
            if seen.contains(b.id) { b.id = ArticleContract.newBlockId() }
            seen.insert(b.id)
            out.append(b)
        }
        return out
    }

    /// One paragraph (its range excludes the separator) as a block.
    static func block(from text: NSAttributedString, range: NSRange, attribute: ArticleBlockAttribute?) -> ArticleBlock {
        let kind = attribute?.kind ?? .paragraph
        let id = attribute.map(\.id).flatMap { ArticleContract.isBlockId($0) ? $0 : nil } ?? ArticleContract.newBlockId()
        let raw = (text.string as NSString).substring(with: range)
        var b = ArticleBlock(id: id, kind: kind, text: wireText(raw, kind: kind))
        if b.takesSpans, range.length > 0 {
            b.spans = spans(from: text, range: range)
        }
        return b
    }

    /// Spans of one paragraph, offsets relative to its start, canonical, never splitting a surrogate.
    static func spans(from text: NSAttributedString, range: NSRange) -> [ArticleSpan] {
        var out: [ArticleSpan] = []
        text.enumerateAttribute(.fariinSpan, in: range, options: []) { value, r, _ in
            guard let marks = value as? ArticleMarks, !marks.isEmpty else { return }
            for kind in [ArticleSpan.Kind.bold, .italic, .underline, .strike, .code] where marks.contains(kind) {
                out.append(ArticleSpan(start: r.location - range.location, len: r.length, kind: kind))
            }
        }
        var links: [ArticleSpan] = []
        text.enumerateAttribute(.fariinLink, in: range, options: []) { value, r, _ in
            guard let url = value as? String, !url.isEmpty else { return }
            let s = ArticleSpan(start: r.location - range.location, len: r.length, kind: .link, url: url)
            // One link cut into runs by another attribute is still one link.
            if let last = links.last, last.end == s.start, last.url == url {
                links[links.count - 1].len += s.len
            } else {
                links.append(s)
            }
        }
        out.append(contentsOf: links)
        let units = Array((text.string as NSString).substring(with: range).utf16)
        let safe = out.compactMap { s -> ArticleSpan? in
            var s = s
            if ArticleUnicode.splitsSurrogate(units, at: s.start) { s.start -= 1; s.len += 1 }
            if ArticleUnicode.splitsSurrogate(units, at: s.end) { s.len += 1 }
            return s.len > 0 && s.end <= units.count ? s : nil
        }
        return ArticleCodec.canonicalSpans(safe, dropOverlappingLinks: true)
    }

    /// Paragraph ranges split on "\n" and U+2029 only (U+2028 stays inside a paragraph). Ranges
    /// exclude the separator. A text ending in a separator has a last, empty paragraph.
    static func paragraphRanges(_ ns: NSString) -> [NSRange] {
        var out: [NSRange] = []
        var start = 0
        let n = ns.length
        var i = 0
        while i < n {
            let c = ns.character(at: i)
            if c == 0x0A || c == 0x2029 {
                out.append(NSRange(location: start, length: i - start))
                start = i + 1
            }
            i += 1
        }
        out.append(NSRange(location: start, length: n - start))
        return out
    }
}
