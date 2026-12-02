import Foundation

// RICH PASTE (SPEC.md 4.3.9, owner 2026-12-02: "if I copy article text that has everything, then
// paste into my article input it just shows normal").
// HTML from a web page or another app becomes OUR blocks and marks with a small, tolerant tokenizer
// (no WebKit, no network, a few milliseconds on the main thread):
//   h1..h6 -> heading / subheading (the highest level in the paste is the heading), p and friends
//   -> paragraph, ul / ol / li with nesting -> bullet / numbered (level capped), blockquote -> quote,
//   pre -> code, hr -> divider, br -> soft break, table -> one paragraph per row with the cells
//   joined by " · ", b / i / u / s / code / a -> marks. Only http, https and mailto links survive,
//   through `ArticleLinks.clean`. Pictures are never fetched: they are reported as dropped.
//   Scripts, styles, comments, hidden parts, colours and fonts are ignored (the theme styles text).
// `ArticlePasteBuilder` is shared with the RTF path: it cleans every run, keeps the marks and cuts a
// block to the article limits (blank lines, soft-break count, characters per type).

/// The inline marks one run of pasted text carries.
struct ArticlePasteMarks: Equatable {
    var bold = false
    var italic = false
    var underline = false
    var strike = false
    var code = false
    var link: String? = nil
    /// Which link the run came from: two neighbouring links to the same address stay two.
    var linkId = 0

    static let plain = ArticlePasteMarks()

    /// The marks two runs share (what a space between them takes).
    func common(_ o: ArticlePasteMarks) -> ArticlePasteMarks {
        var m = ArticlePasteMarks()
        m.bold = bold && o.bold
        m.italic = italic && o.italic
        m.underline = underline && o.underline
        m.strike = strike && o.strike
        m.code = code && o.code
        if let link, link == o.link, linkId == o.linkId {
            m.link = link
            m.linkId = linkId
        }
        return m
    }
}

/// Builds one pasted block from runs of text. Separators (a space, a soft break, a table cell) are
/// asked for and only written when more text follows, so a block never starts or ends with one.
struct ArticlePasteBuilder {
    enum Sep: Int {
        case none = 0, space, softBreak, cell
    }

    private struct Run {
        var start: Int
        var len: Int
        var marks: ArticlePasteMarks
    }

    let kind: ArticleBlock.Kind
    private(set) var text = ""
    /// Something other than white space was written.
    private(set) var hasContent = false
    private var length = 0          // UTF-16 units of `text`
    private var runs: [Run] = []
    private var pending: Sep = .none
    private var last: Unicode.Scalar?
    private var formatRun = 0

    init(kind: ArticleBlock.Kind) {
        self.kind = kind
    }

    mutating func request(_ sep: Sep) {
        if sep.rawValue > pending.rawValue { pending = sep }
    }

    /// Text with its marks. Refused characters are dropped; "\n" only where the type takes soft
    /// breaks, "\t" only in code.
    mutating func append(_ raw: String, _ marks: ArticlePasteMarks) {
        let s = clean(raw)
        guard !s.isEmpty else { return }
        if hasContent, pending != .none, s.unicodeScalars.contains(where: { !Self.isSpace($0) }) {
            writePending(before: marks)
        }
        if s.unicodeScalars.contains(where: { !Self.isSpace($0) }) { pending = .none }
        add(s, marks)
    }

    /// A `<br>`: a soft break where the type takes one, else a space.
    mutating func appendBreak() {
        guard hasContent else { return }
        if kind.pasteTakesSoftBreaks {
            if pending != .cell { pending = .none }
            add("\n", .plain)
        } else {
            request(.space)
        }
    }

    private mutating func writePending(before next: ArticlePasteMarks) {
        let sep = pending
        pending = .none
        let lastMarks = runs.last?.marks ?? ArticlePasteMarks.plain
        switch sep {
        case .none:
            break
        case .space:
            if let last, !Self.isSpace(last) { add(" ", lastMarks.common(next)) }
        case .softBreak:
            if kind.pasteTakesSoftBreaks {
                if last != "\n" { add("\n", .plain) }
            } else if let last, !Self.isSpace(last) {
                add(" ", lastMarks.common(next))
            }
        case .cell:
            add(last.map { Self.isSpace($0) } == true ? "\u{00B7} " : " \u{00B7} ", .plain)
        }
    }

    private mutating func add(_ s: String, _ marks: ArticlePasteMarks) {
        let n = s.utf16.count
        guard n > 0 else { return }
        if var r = runs.last, r.marks == marks, r.start + r.len == length {
            r.len += n
            runs[runs.count - 1] = r
        } else {
            runs.append(Run(start: length, len: n, marks: marks))
        }
        text += s
        length += n
        for u in s.unicodeScalars {
            last = u
            if !Self.isSpace(u) { hasContent = true }
        }
    }

    private mutating func clean(_ raw: String) -> String {
        var out = String.UnicodeScalarView()
        let isCode = kind == .code
        let softBreaks = kind.pasteTakesSoftBreaks
        for scalar in raw.unicodeScalars {
            var u = scalar
            switch u.value {
            case 0x0D, 0xAD:                       // CR (callers turn CRLF into LF), soft hyphen
                continue
            case 0x0A, 0x2028, 0x2029:
                u = softBreaks ? "\n" : " "
            case 0x09:
                if !isCode { u = " " }
            case 0xA0:
                u = " "
            default:
                break
            }
            if ArticleHygiene.isRefused(u, allowNewline: true, allowTab: true) { continue }
            if u.properties.generalCategory == .format {
                formatRun += 1
                if formatRun > ArticleContract.maxFormatCharsInARow { continue }
            } else {
                formatRun = 0
            }
            out.append(u)
        }
        return String(out)
    }

    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        u == " " || u == "\n" || u == "\t"
    }

    /// The finished block(s): trimmed, NFC, canonical marks, cut to the limits. Empty = nothing.
    func blocks() -> [ArticleBlock] {
        guard hasContent else { return [] }
        var spans: [ArticleSpan] = []
        if kind.pasteTakesSpans {
            var link: (start: Int, end: Int, url: String, id: Int)?
            func closeLink() {
                if let l = link, l.end > l.start {
                    spans.append(ArticleSpan(start: l.start, len: l.end - l.start, kind: .link, url: l.url))
                }
                link = nil
            }
            for r in runs {
                let m = r.marks
                if m.bold { spans.append(ArticleSpan(start: r.start, len: r.len, kind: .bold)) }
                if m.italic { spans.append(ArticleSpan(start: r.start, len: r.len, kind: .italic)) }
                if m.underline, m.link == nil { spans.append(ArticleSpan(start: r.start, len: r.len, kind: .underline)) }
                if m.strike { spans.append(ArticleSpan(start: r.start, len: r.len, kind: .strike)) }
                if m.code { spans.append(ArticleSpan(start: r.start, len: r.len, kind: .code)) }
                if let url = m.link {
                    if let l = link, l.url == url, l.id == m.linkId, l.end == r.start {
                        link?.end = r.start + r.len
                    } else {
                        closeLink()
                        link = (r.start, r.start + r.len, url, m.linkId)
                    }
                } else {
                    closeLink()
                }
            }
            closeLink()
            // Links win over inline code (they may not overlap).
            for l in spans where l.kind == .link {
                spans = ArticleEdits.subtract(spans, kind: .code, range: l.range)
            }
            spans = ArticleCodec.canonicalSpans(spans, dropOverlappingLinks: true)
        }
        let nfc = ArticleNFC.normalize(text, spans: spans)
        var block = ArticleBlock(id: ArticleContract.newBlockId(), kind: kind)
        block.text = nfc.text
        block.spans = kind.pasteTakesSpans ? ArticleCodec.canonicalSpans(nfc.spans, dropOverlappingLinks: true) : []
        return ArticlePasteFit.fitted(block)
    }
}

extension ArticleBlock.Kind {
    var pasteTakesSpans: Bool { ArticleBlock(id: "", kind: self).takesSpans }
    var pasteTakesSoftBreaks: Bool { ArticleBlock(id: "", kind: self).takesSoftBreaks }
    var pasteIsList: Bool { ArticleBlock(id: "", kind: self).isList }
}

// MARK: - Fitting a block to the limits

enum ArticlePasteFit {
    /// White space off both ends (code keeps the first line's indent). nil = nothing left.
    static func trimmed(_ b: ArticleBlock) -> ArticleBlock? {
        let ns = b.text as NSString
        let isCode = b.kind == .code
        func edge(_ c: unichar, leading: Bool) -> Bool {
            if c == 0x0A { return true }
            if isCode && leading { return false }
            return c == 0x20 || c == 0x09
        }
        var a = 0
        var z = ns.length
        while a < z, edge(ns.character(at: a), leading: true) { a += 1 }
        while z > a, edge(ns.character(at: z - 1), leading: false) { z -= 1 }
        guard z > a else { return nil }
        let body = ns.substring(with: NSRange(location: a, length: z - a))
        guard body.unicodeScalars.contains(where: { !$0.properties.isWhitespace }) else { return nil }
        if a == 0, z == ns.length { return b }
        var out = b
        out.text = body
        out.spans = ArticleEdits.clip(b.spans, from: a, to: z, shift: 0)
        return out
    }

    /// One pasted block as the article can hold it: a blank line starts a new paragraph, more than
    /// 50 soft breaks become one paragraph per line, text over the type's limit is cut at a space
    /// (a heading that long becomes a paragraph first).
    static func fitted(_ b: ArticleBlock) -> [ArticleBlock] {
        guard let first = trimmed(b) else { return [] }
        var parts = [first]
        if first.takesSoftBreaks, first.kind != .code {
            parts = cut(first, at: "\n{2,}")
            parts = parts.flatMap { p -> [ArticleBlock] in
                p.text.utf16.filter { $0 == 0x0A }.count > ArticleContract.maxSoftBreaksPerBlock ? cut(p, at: "\n") : [p]
            }
        }
        return parts.flatMap(chunked).map { p -> ArticleBlock in
            guard p.spans.count > ArticleContract.maxSpansPerBlock else { return p }
            var q = p
            q.spans = Array(p.spans.prefix(ArticleContract.maxSpansPerBlock))   // marks past the cap drop
            return q
        }
    }

    private static func cut(_ b: ArticleBlock, at pattern: String) -> [ArticleBlock] {
        let ns = b.text as NSString
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [b] }
        let matches = re.matches(in: b.text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return [b] }
        var out: [ArticleBlock] = []
        var start = 0
        for r in matches.map(\.range) + [NSRange(location: ns.length, length: 0)] {
            out += piece(b, from: start, to: r.location, first: out.isEmpty)
            start = r.location + r.length
        }
        return out
    }

    private static func piece(_ b: ArticleBlock, from a: Int, to z: Int, first: Bool) -> [ArticleBlock] {
        guard z > a else { return [] }
        var p = b
        p.text = ArticleEdits.substring(b.text, a, z)
        p.spans = ArticleEdits.clip(b.spans, from: a, to: z, shift: 0)
        if !first {
            p.id = ArticleContract.newBlockId()
            if case .numbered(let level, _) = p.kind { p.kind = .numbered(level: level, start: nil) }
        }
        guard let t = trimmed(p) else { return [] }
        return [t]
    }

    private static func chunked(_ block: ArticleBlock) -> [ArticleBlock] {
        guard var limit = block.textLimit else { return [block] }
        var b = block
        let scalars = Array(b.text.unicodeScalars)
        guard scalars.count > limit else { return [b] }
        switch b.kind {
        case .heading, .subheading, .pull:
            b = ArticleEdits.converted(b, to: .paragraph)
            limit = b.textLimit ?? limit
            if scalars.count <= limit { return [b] }
        default:
            break
        }
        var offsets = [0]
        offsets.reserveCapacity(scalars.count + 1)
        for u in scalars { offsets.append(offsets[offsets.count - 1] + (u.value > 0xFFFF ? 2 : 1)) }
        var out: [ArticleBlock] = []
        var s = 0
        while scalars.count - s > limit {
            var e = s + limit
            let lowest = max(s + 1, s + limit - 300)
            var k = e
            while k > lowest, !isBreakable(scalars[k]) { k -= 1 }
            if k > s, isBreakable(scalars[k]) { e = k }
            out += piece(b, from: offsets[s], to: offsets[e], first: out.isEmpty)
            s = e
        }
        out += piece(b, from: offsets[s], to: offsets[scalars.count], first: out.isEmpty)
        return out
    }

    private static func isBreakable(_ u: Unicode.Scalar) -> Bool { u == " " || u == "\n" }
}

// MARK: - HTML -> blocks

enum ArticlePasteHTML {
    struct Output {
        var blocks: [ArticleBlock] = []
        /// The paste held pictures; they were not added (nothing is downloaded behind the writer's back).
        var droppedPictures = false
    }

    /// Longer HTML is cut (a whole web page is far past the article limit anyway).
    static let maxInputScalars = 3_000_000

    static func convert(_ html: String) -> Output {
        var source = html
        // A Windows clipboard header ("Version:0.9 StartHTML:...") before the markup.
        if source.hasPrefix("Version:"), source.contains("StartHTML:"), let lt = source.firstIndex(of: "<") {
            source = String(source[lt...])
        }
        let tokens = ArticleHTMLTokenizer(source).tokens()
        var minHeading = 7
        for t in tokens {
            if case .start(let name, _, _) = t, let level = ArticleHTMLConverter.headingLevel(name) {
                minHeading = min(minHeading, level)
            }
        }
        var converter = ArticleHTMLConverter(minHeading: minHeading)
        for t in tokens { converter.handle(t) }
        return converter.finish()
    }

    /// A link a pasted page may keep: http, https or mailto, cleaned like a typed link.
    static func link(_ href: String) -> String? {
        let t = href.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("mailto:") else { return nil }
        return ArticleLinks.clean(t)
    }

    // MARK: Entities

    static func decodeEntities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        let u = Array(s.unicodeScalars)
        var out = String.UnicodeScalarView()
        var i = 0
        while i < u.count {
            if u[i] == "&" {
                var j = i + 1
                while j < u.count, j - i <= 32, u[j] != ";", u[j] != "&", u[j] != "<", !ArticlePasteBuilder.isSpace(u[j]) {
                    j += 1
                }
                if j < u.count, u[j] == ";", j > i + 1 {
                    let name = String(String.UnicodeScalarView(u[(i + 1)..<j]))
                    if let r = entity(name) {
                        out.append(contentsOf: r.unicodeScalars)
                        i = j + 1
                        continue
                    }
                }
            }
            out.append(u[i])
            i += 1
        }
        return String(out)
    }

    private static func entity(_ name: String) -> String? {
        if name.hasPrefix("#") {
            var digits = Substring(name.dropFirst())
            var radix = 10
            if digits.first == "x" || digits.first == "X" {
                radix = 16
                digits = digits.dropFirst()
            }
            guard !digits.isEmpty, digits.count <= 8, let v = UInt32(digits, radix: radix) else { return nil }
            if let mapped = windows1252[v] { return mapped }
            if v == 0 || (0x80...0x9F).contains(v) { return "\u{FFFD}" }
            guard let scalar = Unicode.Scalar(v) else { return "\u{FFFD}" }
            return String(Character(scalar))
        }
        return named[name]
    }

    /// Numeric references in 0x80-0x9F mean Windows-1252 (as browsers read them).
    private static let windows1252: [UInt32: String] = [
        0x80: "\u{20AC}", 0x85: "\u{2026}", 0x91: "\u{2018}", 0x92: "\u{2019}", 0x93: "\u{201C}",
        0x94: "\u{201D}", 0x95: "\u{2022}", 0x96: "\u{2013}", 0x97: "\u{2014}", 0x99: "\u{2122}",
    ]

    private static let named: [String: String] = [
        "amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{00A0}",
        "ensp": "\u{2002}", "emsp": "\u{2003}", "thinsp": "\u{2009}", "zwnj": "\u{200C}", "zwj": "\u{200D}",
        "lrm": "\u{200E}", "rlm": "\u{200F}", "shy": "\u{00AD}",
        "ndash": "\u{2013}", "mdash": "\u{2014}", "lsquo": "\u{2018}", "rsquo": "\u{2019}", "sbquo": "\u{201A}",
        "ldquo": "\u{201C}", "rdquo": "\u{201D}", "bdquo": "\u{201E}", "laquo": "\u{00AB}", "raquo": "\u{00BB}",
        "lsaquo": "\u{2039}", "rsaquo": "\u{203A}", "hellip": "\u{2026}", "middot": "\u{00B7}", "bull": "\u{2022}",
        "deg": "\u{00B0}", "copy": "\u{00A9}", "reg": "\u{00AE}", "trade": "\u{2122}", "times": "\u{00D7}",
        "divide": "\u{00F7}", "plusmn": "\u{00B1}", "minus": "\u{2212}", "frac12": "\u{00BD}", "frac14": "\u{00BC}",
        "frac34": "\u{00BE}", "euro": "\u{20AC}", "pound": "\u{00A3}", "yen": "\u{00A5}", "cent": "\u{00A2}",
        "sect": "\u{00A7}", "para": "\u{00B6}", "dagger": "\u{2020}", "Dagger": "\u{2021}", "prime": "\u{2032}",
        "Prime": "\u{2033}", "larr": "\u{2190}", "rarr": "\u{2192}", "uarr": "\u{2191}", "darr": "\u{2193}",
        "harr": "\u{2194}", "lArr": "\u{21D0}", "rArr": "\u{21D2}", "hArr": "\u{21D4}", "check": "\u{2713}",
        "le": "\u{2264}", "ge": "\u{2265}", "ne": "\u{2260}", "asymp": "\u{2248}", "infin": "\u{221E}",
        "micro": "\u{00B5}", "iexcl": "\u{00A1}", "iquest": "\u{00BF}", "ordf": "\u{00AA}", "ordm": "\u{00BA}",
        "sup1": "\u{00B9}", "sup2": "\u{00B2}", "sup3": "\u{00B3}", "hearts": "\u{2665}", "star": "\u{2606}",
        "aacute": "\u{00E1}", "agrave": "\u{00E0}", "acirc": "\u{00E2}", "auml": "\u{00E4}", "atilde": "\u{00E3}",
        "aring": "\u{00E5}", "aelig": "\u{00E6}", "ccedil": "\u{00E7}", "eacute": "\u{00E9}", "egrave": "\u{00E8}",
        "ecirc": "\u{00EA}", "euml": "\u{00EB}", "iacute": "\u{00ED}", "igrave": "\u{00EC}", "icirc": "\u{00EE}",
        "iuml": "\u{00EF}", "ntilde": "\u{00F1}", "oacute": "\u{00F3}", "ograve": "\u{00F2}", "ocirc": "\u{00F4}",
        "ouml": "\u{00F6}", "otilde": "\u{00F5}", "oslash": "\u{00F8}", "uacute": "\u{00FA}", "ugrave": "\u{00F9}",
        "ucirc": "\u{00FB}", "uuml": "\u{00FC}", "yacute": "\u{00FD}", "yuml": "\u{00FF}", "szlig": "\u{00DF}",
        "Aacute": "\u{00C1}", "Agrave": "\u{00C0}", "Acirc": "\u{00C2}", "Auml": "\u{00C4}", "Atilde": "\u{00C3}",
        "Aring": "\u{00C5}", "AElig": "\u{00C6}", "Ccedil": "\u{00C7}", "Eacute": "\u{00C9}", "Egrave": "\u{00C8}",
        "Ecirc": "\u{00CA}", "Iacute": "\u{00CD}", "Ntilde": "\u{00D1}", "Oacute": "\u{00D3}", "Ouml": "\u{00D6}",
        "Oslash": "\u{00D8}", "Uacute": "\u{00DA}", "Uuml": "\u{00DC}",
    ]
}

// MARK: - Tokenizer

enum ArticleHTMLToken: Equatable {
    case text(String)
    case start(String, [String: String], selfClosing: Bool)
    case end(String)
}

/// Splits HTML into text and tags. Never fails: anything that is not a tag is text, an unfinished
/// tag at the very end is dropped. Comments, doctypes and processing instructions are skipped;
/// script, style, title, textarea and iframe bodies are skipped whole.
struct ArticleHTMLTokenizer {
    private let s: [Unicode.Scalar]
    private let n: Int

    static let rawText: Set<String> = ["script", "style", "title", "textarea", "xmp", "iframe", "noembed", "noframes"]

    init(_ html: String) {
        let all = Array(html.unicodeScalars.prefix(ArticlePasteHTML.maxInputScalars))
        s = all
        n = all.count
    }

    func tokens() -> [ArticleHTMLToken] {
        var out: [ArticleHTMLToken] = []
        var text = String.UnicodeScalarView()
        var i = 0
        while i < n {
            if s[i] == "<", let tag = readTag(at: i) {
                if !text.isEmpty {
                    out.append(.text(ArticlePasteHTML.decodeEntities(String(text))))
                    text = String.UnicodeScalarView()
                }
                i = tag.next
                if let token = tag.token {
                    out.append(token)
                    if case .start(let name, _, let selfClosing) = token, !selfClosing, Self.rawText.contains(name) {
                        i = skipRaw(name, from: i)
                        out.append(.end(name))
                    }
                }
                continue
            }
            text.append(s[i])
            i += 1
        }
        if !text.isEmpty { out.append(.text(ArticlePasteHTML.decodeEntities(String(text)))) }
        return out
    }

    private static func isSpace(_ u: Unicode.Scalar) -> Bool {
        u == " " || u == "\n" || u == "\t" || u == "\r" || u == "\u{0C}"
    }

    private static func isAlpha(_ u: Unicode.Scalar) -> Bool {
        (u.value >= 0x41 && u.value <= 0x5A) || (u.value >= 0x61 && u.value <= 0x7A)
    }

    private static func lower(_ u: Unicode.Scalar) -> Unicode.Scalar {
        guard u.value >= 0x41, u.value <= 0x5A, let l = Unicode.Scalar(u.value + 32) else { return u }
        return l
    }

    private func string(_ a: Int, _ z: Int) -> String {
        guard z > a else { return "" }
        return String(String.UnicodeScalarView(s[a..<z]))
    }

    private func find(_ needle: String, from p: Int) -> Int? {
        let t = Array(needle.unicodeScalars)
        guard !t.isEmpty else { return nil }
        var j = p
        while j + t.count <= n {
            if s[j] == t[0] {
                var ok = true
                for k in 1..<t.count where s[j + k] != t[k] {
                    ok = false
                    break
                }
                if ok { return j }
            }
            j += 1
        }
        return nil
    }

    /// The tag starting at `p` ("<"): where reading goes on, and the token (nil = skipped, like a
    /// comment). nil = this "<" is just text.
    private func readTag(at p: Int) -> (next: Int, token: ArticleHTMLToken?)? {
        var j = p + 1
        guard j < n else { return nil }
        if s[j] == "!" {
            if j + 2 < n, s[j + 1] == "-", s[j + 2] == "-" {
                if let e = find("-->", from: j + 3) { return (e + 3, nil) }
                return (n, nil)
            }
            if let e = find(">", from: j) { return (e + 1, nil) }
            return (n, nil)
        }
        if s[j] == "?" {
            if let e = find(">", from: j) { return (e + 1, nil) }
            return (n, nil)
        }
        var closing = false
        if s[j] == "/" {
            closing = true
            j += 1
        }
        guard j < n, Self.isAlpha(s[j]) else { return nil }
        let nameStart = j
        while j < n, !Self.isSpace(s[j]), s[j] != "/", s[j] != ">" { j += 1 }
        let name = string(nameStart, j).lowercased()
        var attrs: [String: String] = [:]
        var selfClosing = false
        while j < n {
            while j < n, Self.isSpace(s[j]) { j += 1 }
            guard j < n else { break }
            if s[j] == ">" {
                let token: ArticleHTMLToken = closing ? .end(name) : .start(name, attrs, selfClosing: selfClosing)
                return (j + 1, token)
            }
            if s[j] == "/" {
                selfClosing = true
                j += 1
                continue
            }
            selfClosing = false
            let attrStart = j
            while j < n, !Self.isSpace(s[j]), s[j] != "=", s[j] != ">", s[j] != "/" { j += 1 }
            if j == attrStart {
                j += 1   // a stray character
                continue
            }
            let attrName = string(attrStart, j).lowercased()
            while j < n, Self.isSpace(s[j]) { j += 1 }
            var value = ""
            if j < n, s[j] == "=" {
                j += 1
                while j < n, Self.isSpace(s[j]) { j += 1 }
                if j < n, s[j] == "\"" || s[j] == "'" {
                    let quote = s[j]
                    j += 1
                    let valueStart = j
                    while j < n, s[j] != quote { j += 1 }
                    value = string(valueStart, j)
                    if j < n { j += 1 }
                } else {
                    let valueStart = j
                    while j < n, !Self.isSpace(s[j]), s[j] != ">" { j += 1 }
                    value = string(valueStart, j)
                }
            }
            if attrs[attrName] == nil { attrs[attrName] = ArticlePasteHTML.decodeEntities(value) }
        }
        return (n, nil)   // an unfinished tag at the very end
    }

    /// Past the end tag of a raw-text element (case-insensitive), or the end of the input.
    private func skipRaw(_ name: String, from p: Int) -> Int {
        let target = Array(("</" + name).unicodeScalars)
        var j = p
        while j + target.count <= n {
            if s[j] == "<" {
                var ok = true
                for k in 1..<target.count where Self.lower(s[j + k]) != target[k] {
                    ok = false
                    break
                }
                if ok {
                    if let e = find(">", from: j) { return e + 1 }
                    return n
                }
            }
            j += 1
        }
        return n
    }
}

// MARK: - Converter

struct ArticleHTMLConverter {
    private struct Overrides {
        var bold: Bool?
        var italic: Bool?
        var underline: Bool?
        var strike: Bool?
        var code: Bool?
        var link: String?
        var linkId: Int?
    }

    private struct Element {
        let name: String
        var ov = Overrides()
        var ordered = false
        var start = 1
        var items = 0
        var itemKind: ArticleBlock.Kind?
    }

    static let voidTags: Set<String> = ["br", "hr", "img", "input", "meta", "link", "wbr", "area", "base", "col",
                                    "embed", "param", "source", "track", "keygen"]
    /// Elements whose content is never pasted (controls, media, drawings, the page head).
    static let skipContent: Set<String> = ["head", "svg", "math", "button", "select", "noscript", "template",
                                           "object", "video", "audio", "canvas", "map", "datalist", "picture"]
    static let lists: Set<String> = ["ul", "ol", "menu"]
    static let headings: Set<String> = ["h1", "h2", "h3", "h4", "h5", "h6"]
    static let preLike: Set<String> = ["pre", "listing", "plaintext"]
    static let blockNames: Set<String> = [
        "p", "div", "section", "article", "header", "footer", "main", "aside", "nav", "figure", "figcaption",
        "address", "details", "summary", "center", "form", "fieldset", "legend", "dl", "dt", "dd", "hgroup",
        "h1", "h2", "h3", "h4", "h5", "h6", "ul", "ol", "menu", "li", "blockquote", "pre", "listing", "plaintext",
        "table", "thead", "tbody", "tfoot", "tr", "td", "th", "caption", "body", "html",
    ]

    static func headingLevel(_ name: String) -> Int? {
        guard headings.contains(name), let d = Int(String(name.dropFirst())) else { return nil }
        return d
    }

    private let minHeading: Int
    private var out: [ArticleBlock] = []
    private var cur: ArticlePasteBuilder?
    private var stack: [Element] = []
    private var skip: [String] = []
    private var linkCounter = 0
    private var droppedPictures = false
    /// Just after `<pre>`: its first newline is not content.
    private var preFresh = false

    init(minHeading: Int) {
        self.minHeading = minHeading
    }

    mutating func handle(_ token: ArticleHTMLToken) {
        switch token {
        case .text(let s):
            if skip.isEmpty { text(s) }
        case .start(let name, let attrs, let selfClosing):
            if let skipping = skip.last {
                if name == skipping, !selfClosing { skip.append(name) }
                return
            }
            if name == "img" {
                if !(attrs["src"] ?? "").isEmpty || !(attrs["srcset"] ?? "").isEmpty { droppedPictures = true }
                return
            }
            if Self.skipContent.contains(name) || Self.hidden(attrs) {
                if name == "picture" { droppedPictures = true }
                if !selfClosing, !Self.voidTags.contains(name) { skip.append(name) }
                return
            }
            start(name, attrs)
            if selfClosing, !Self.voidTags.contains(name) { end(name) }
        case .end(let name):
            if let skipping = skip.last {
                if name == skipping { skip.removeLast() }
                return
            }
            end(name)
        }
    }

    mutating func finish() -> ArticlePasteHTML.Output {
        flush()
        while let first = out.first, first.kind == .divider { out.removeFirst() }
        while let last = out.last, last.kind == .divider { out.removeLast() }
        return ArticlePasteHTML.Output(blocks: ArticleCodec.canonicalBlocks(out, dropEmptyText: true),
                                       droppedPictures: droppedPictures)
    }

    // MARK: Tags

    private mutating func start(_ name: String, _ attrs: [String: String]) {
        switch name {
        case "br":
            lineBreak()
            return
        case "hr":
            closeOpen(["p"], stopAt: Self.blockNames.subtracting(["p"]))
            flush()
            if let last = out.last, last.kind == .divider { return }
            out.append(ArticleBlock(id: ArticleContract.newBlockId(), kind: .divider))
            return
        default:
            break
        }
        if Self.voidTags.contains(name) { return }

        // What a browser closes by itself.
        if Self.blockNames.contains(name) { closeOpen(["p"], stopAt: Self.blockNames.subtracting(["p"])) }
        if Self.headings.contains(name) { closeOpen(Self.headings, stopAt: Self.blockNames.subtracting(Self.headings)) }
        switch name {
        case "li": closeOpen(["li"], stopAt: Self.lists)
        case "td", "th": closeOpen(["td", "th"], stopAt: ["tr", "table"])
        case "tr": closeOpen(["tr"], stopAt: ["table"])
        case "thead", "tbody", "tfoot": closeOpen(["thead", "tbody", "tfoot"], stopAt: ["table"])
        case "dt", "dd": closeOpen(["dt", "dd"], stopAt: ["dl"])
        default: break
        }

        var el = Element(name: name)
        el.ov = Self.overrides(name, attrs)
        switch name {
        case "ul", "menu":
            el.ordered = false
        case "ol":
            el.ordered = true
            let raw = (attrs["start"] ?? "").trimmingCharacters(in: .whitespaces)
            el.start = min(max(Int(raw) ?? 1, 1), ArticleContract.maxListStart)
        case "a":
            if let href = attrs["href"], let url = ArticlePasteHTML.link(href) {
                linkCounter += 1
                el.ov.link = url
                el.ov.linkId = linkCounter
            }
        default:
            break
        }
        if Self.blockNames.contains(name) { boundary(name, opening: true) }
        if name == "li" {
            let depth = stack.filter { Self.lists.contains($0.name) }.count
            let level = min(ArticleContract.maxListLevel, max(0, depth - 1))
            if let li = stack.lastIndex(where: { Self.lists.contains($0.name) }) {
                if stack[li].ordered {
                    let first = stack[li].items == 0 && stack[li].start != 1
                    el.itemKind = .numbered(level: level, start: first ? stack[li].start : nil)
                } else {
                    el.itemKind = .bullet(level: level)
                }
                stack[li].items += 1
            } else {
                el.itemKind = .bullet(level: 0)
            }
        }
        stack.append(el)
        if Self.preLike.contains(name) { preFresh = true }
    }

    private mutating func end(_ name: String) {
        guard let idx = stack.lastIndex(where: { $0.name == name }) else {
            if name == "br" { lineBreak() }            // "</br>" reads as a break in browsers
            if name == "p" { boundary("p", opening: false) }
            return
        }
        popTo(idx)
    }

    /// Closes the innermost open `names` element unless one of `stopAt` is open inside it.
    private mutating func closeOpen(_ names: Set<String>, stopAt: Set<String>) {
        guard let idx = stack.lastIndex(where: { names.contains($0.name) || stopAt.contains($0.name) }),
              names.contains(stack[idx].name) else { return }
        popTo(idx)
    }

    private mutating func popTo(_ idx: Int) {
        let popped = Array(stack[idx...])
        stack.removeSubrange(idx...)
        if let outer = popped.first(where: { Self.blockNames.contains($0.name) }) {
            boundary(outer.name, opening: false)
        }
    }

    // MARK: Structure

    private var inCell: Bool { stack.contains { $0.name == "td" || $0.name == "th" } }

    /// The block type text gets here: a table cell is always a row paragraph, else the innermost of
    /// pre / heading / list item / quote.
    private func desiredKind() -> ArticleBlock.Kind {
        if inCell { return .paragraph }
        for el in stack.reversed() {
            if Self.preLike.contains(el.name) { return .code }
            if let level = Self.headingLevel(el.name) { return level <= minHeading ? .heading : .subheading }
            if el.name == "li" { return el.itemKind ?? .bullet(level: 0) }
            if el.name == "blockquote" { return .quote(by: nil) }
        }
        return .paragraph
    }

    /// A block element opens or closes.
    private mutating func boundary(_ name: String, opening: Bool) {
        switch name {
        case "td", "th":
            if opening { cur?.request(.cell) }
            return
        case "tr", "table", "thead", "tbody", "tfoot", "caption":
            flush()
            return
        default:
            break
        }
        if inCell {
            cur?.request(.space)
            return
        }
        if Self.lists.contains(name) || Self.headings.contains(name) || Self.preLike.contains(name)
            || name == "li" || name == "blockquote" {
            flush()
            return
        }
        guard let c = cur else { return }
        let here = desiredKind()
        if c.kind.pasteIsList, stack.contains(where: { $0.name == "li" }) {
            cur?.request(.space)            // <p> inside a list item: same item
        } else if case .quote = c.kind, case .quote = here {
            cur?.request(.softBreak)        // paragraphs of one quote: one quote, a line each
        } else if c.kind == .code, here == .code {
            cur?.request(.softBreak)        // a line of a code viewer
        } else {
            flush()
        }
    }

    private mutating func ensure(_ kind: ArticleBlock.Kind) {
        if let c = cur, c.kind == kind { return }
        flush()
        cur = ArticlePasteBuilder(kind: kind)
    }

    private mutating func flush() {
        guard let c = cur else { return }
        cur = nil
        out.append(contentsOf: c.blocks())
    }

    private mutating func lineBreak() {
        if desiredKind() == .code {
            ensure(.code)
            cur?.append("\n", .plain)
            return
        }
        if inCell {
            cur?.request(.space)
            return
        }
        cur?.appendBreak()
    }

    // MARK: Text

    private static func collapsible(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x20, 0x09, 0x0A, 0x0D, 0x0C, 0xA0, 0x2028, 0x2029: return true
        default: return false
        }
    }

    private mutating func text(_ s: String) {
        let kind = desiredKind()
        if kind == .code {
            var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            if preFresh, t.hasPrefix("\n") { t.removeFirst() }
            preFresh = false
            guard !t.isEmpty else { return }
            ensure(.code)
            // Marks first: `marks()` reads self while `cur?.append` mutates it (exclusive access).
            let m = marks()
            cur?.append(t, m)
            return
        }
        preFresh = false
        var words = String.UnicodeScalarView()
        var leading = false
        var trailing = false
        var sawText = false
        for u in s.unicodeScalars {
            if Self.collapsible(u) {
                if sawText { trailing = true } else { leading = true }
            } else {
                if trailing {
                    words.append(" ")
                    trailing = false
                }
                words.append(u)
                sawText = true
            }
        }
        if leading { cur?.request(.space) }
        guard sawText else { return }
        ensure(kind)
        let m = marks()
        cur?.append(String(words), m)
        if trailing { cur?.request(.space) }
    }

    private func marks() -> ArticlePasteMarks {
        var m = ArticlePasteMarks()
        for el in stack {
            let o = el.ov
            if let v = o.bold { m.bold = v }
            if let v = o.italic { m.italic = v }
            if let v = o.underline { m.underline = v }
            if let v = o.strike { m.strike = v }
            if let v = o.code { m.code = v }
            if let id = o.linkId {
                m.link = o.link
                m.linkId = id
            }
        }
        if m.link != nil { m.underline = false }   // a link is drawn underlined already
        return m
    }

    // MARK: Attributes

    private static func hidden(_ attrs: [String: String]) -> Bool {
        if attrs["hidden"] != nil { return true }
        if attrs["aria-hidden"]?.lowercased() == "true" { return true }
        guard let style = attrs["style"]?.lowercased().replacingOccurrences(of: " ", with: "") else { return false }
        return style.contains("display:none") || style.contains("visibility:hidden")
    }

    private static func overrides(_ name: String, _ attrs: [String: String]) -> Overrides {
        var o = Overrides()
        switch name {
        case "b", "strong", "th", "dt": o.bold = true
        case "i", "em", "cite", "dfn", "var": o.italic = true
        case "u", "ins": o.underline = true
        case "s", "strike", "del": o.strike = true
        case "code", "kbd", "samp", "tt": o.code = true
        default: break
        }
        guard let style = attrs["style"] else { return o }
        for decl in style.split(separator: ";") {
            guard let colon = decl.firstIndex(of: ":") else { continue }
            let key = decl[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = decl[decl.index(after: colon)...].lowercased()
                .replacingOccurrences(of: "!important", with: "")
                .trimmingCharacters(in: .whitespaces)
            switch key {
            case "font-weight":
                if value.hasPrefix("bold") {
                    o.bold = true
                } else if value == "normal" || value == "lighter" {
                    o.bold = false
                } else if let w = Int(value) {
                    o.bold = w >= 600
                }
            case "font-style":
                if value.hasPrefix("italic") || value.hasPrefix("oblique") {
                    o.italic = true
                } else if value == "normal" {
                    o.italic = false
                }
            case "text-decoration", "text-decoration-line":
                // "none" cannot take away a parent's line in CSS either, so only "on" counts.
                if value.contains("underline") { o.underline = true }
                if value.contains("line-through") { o.strike = true }
            case "font-family":
                if ["monospace", "courier", "consolas", "menlo", "monaco"].contains(where: { value.contains($0) }) {
                    o.code = true
                }
            default:
                break
            }
        }
        return o
    }
}

// MARK: - Blocks -> HTML (copy, for other apps)

enum ArticleCopyHTML {
    static func html(_ blocks: [ArticleBlock]) -> String {
        var h = "<meta charset=\"utf-8\">"
        var lists: [String] = []
        func closeLists(to depth: Int) {
            while lists.count > depth { h += "</\(lists.removeLast())>" }
        }
        for b in blocks {
            switch b.kind {
            case .bullet(let level), .numbered(let level, _):
                var tag = "ul"
                var start: Int?
                if case .numbered(_, let n) = b.kind {
                    tag = "ol"
                    start = n
                }
                let depth = min(max(level, 0), ArticleContract.maxListLevel) + 1
                if lists.count >= depth, lists[depth - 1] != tag { closeLists(to: depth - 1) }
                closeLists(to: depth)
                while lists.count < depth {
                    let t = lists.count == depth - 1 ? tag : "ul"
                    if t == "ol", let start, start != 1 {
                        h += "<ol start=\"\(start)\">"
                    } else {
                        h += "<\(t)>"
                    }
                    lists.append(t)
                }
                h += "<li>" + inline(b) + "</li>"
            case .paragraph:
                closeLists(to: 0)
                h += "<p>" + inline(b) + "</p>"
            case .heading:
                closeLists(to: 0)
                h += "<h1>" + escape(b.text, breaks: false) + "</h1>"
            case .subheading:
                closeLists(to: 0)
                h += "<h2>" + escape(b.text, breaks: false) + "</h2>"
            case .quote(let by):
                closeLists(to: 0)
                h += "<blockquote><p>" + inline(b) + "</p>"
                if let by, !by.isEmpty { h += "<p><cite>" + escape(by, breaks: false) + "</cite></p>" }
                h += "</blockquote>"
            case .pull:
                closeLists(to: 0)
                h += "<blockquote><p>" + escape(b.text, breaks: true) + "</p></blockquote>"
            case .code:
                closeLists(to: 0)
                h += "<pre><code>" + escape(b.text, breaks: false) + "</code></pre>"
            case .divider:
                closeLists(to: 0)
                h += "<hr>"
            case .image, .unknown:
                closeLists(to: 0)
            }
        }
        closeLists(to: 0)
        return h
    }

    private static func inline(_ b: ArticleBlock) -> String {
        let ns = b.text as NSString
        let spans = b.takesSpans ? b.spans : []
        var cuts: Set<Int> = [0, ns.length]
        for s in spans {
            cuts.insert(max(0, min(s.start, ns.length)))
            cuts.insert(max(0, min(s.end, ns.length)))
        }
        let points = cuts.sorted()
        let tags: [(ArticleSpan.Kind, String)] = [(.code, "code"), (.strike, "s"), (.underline, "u"),
                                                  (.italic, "em"), (.bold, "strong")]
        var h = ""
        for k in 0..<max(0, points.count - 1) {
            let a = points[k], z = points[k + 1]
            guard z > a else { continue }
            var piece = escape(ns.substring(with: NSRange(location: a, length: z - a)), breaks: true)
            let on = spans.filter { $0.start <= a && $0.end >= z }
            for (kind, tag) in tags where on.contains(where: { $0.kind == kind }) {
                piece = "<\(tag)>" + piece + "</\(tag)>"
            }
            if let l = on.first(where: { $0.kind == .link }), let url = l.url {
                piece = "<a href=\"" + escape(url, breaks: false) + "\">" + piece + "</a>"
            }
            h += piece
        }
        return h
    }

    private static func escape(_ s: String, breaks: Bool) -> String {
        var out = s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
        if breaks { out = out.replacingOccurrences(of: "\n", with: "<br>") }
        return out
    }
}
