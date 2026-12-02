import UIKit
import UniformTypeIdentifiers

// PASTE AND COPY (SPEC.md 4.3.9).
// 1. Our own pasteboard type (JSON blocks, written on every copy inside the editor): lossless, fresh
//    block ids, pictures only when they belong to this article.
// 2. Rich text from other apps (HTML, RTF): mapped to OUR blocks only. Headings by size, lists by
//    their markers, b / i / u / s / links / monospace kept; remote pictures dropped with a note.
// 3. Plain text: one paragraph per line, blank lines collapsed; Markdown converts only when it adds
//    structure.
// Refused characters and bidi overrides are stripped, text is NFC, limits cut the paste with a note.
// Each paste is ONE undo step.

struct ArticlePasteResult {
    var blocks: [ArticleBlock] = []
    var droppedPictures = false
    var droppedRemotePictures = false
}

enum ArticlePaste {
    /// Reads the general pasteboard, richest form first: our own blocks, HTML (or a web archive),
    /// RTFD / RTF, plain text. `ownPicture` says whether a picture key may come along (it belongs
    /// to this article and is not in it already).
    @MainActor static func read(_ pb: UIPasteboard, ownPicture: (String) -> Bool) -> ArticlePasteResult {
        if let data = pb.data(forPasteboardType: ArticleContract.pasteboardType),
           let doc = ArticleCodec.decodeDoc(json: data, context: .local) {
            var out = ArticlePasteResult()
            for var b in doc.blocks {
                if case .unknown = b.kind { continue }
                if let img = b.image, !ownPicture(img.k) {
                    out.droppedPictures = true
                    continue
                }
                b.id = ArticleContract.newBlockId()
                out.blocks.append(b)
            }
            return out
        }
        let hasImages = pb.hasImages
        if let html = htmlString(pb) {
            let converted = ArticlePasteHTML.convert(html)
            if !converted.blocks.isEmpty {
                return ArticlePasteResult(blocks: converted.blocks, droppedPictures: false,
                                          droppedRemotePictures: converted.droppedPictures || hasImages)
            }
        }
        let rich: [(String, NSAttributedString.DocumentType)] = [(UTType.flatRTFD.identifier, .rtfd),
                                                                 (UTType.rtf.identifier, .rtf)]
        for (type, docType) in rich {
            guard let data = pb.data(forPasteboardType: type),
                  let attr = try? NSAttributedString(data: data, options: [.documentType: docType],
                                                     documentAttributes: nil) else { continue }
            var out = ArticlePasteResult(blocks: blocks(fromRich: attr))
            out.droppedRemotePictures = hasImages || attr.containsAttachments(in: NSRange(location: 0, length: attr.length))
            if !out.blocks.isEmpty { return out }
        }
        if let s = pb.string {
            var out = ArticlePasteResult(blocks: blocks(fromPlain: s))
            out.droppedRemotePictures = hasImages && out.blocks.isEmpty
            return out
        }
        return ArticlePasteResult(blocks: [], droppedPictures: false, droppedRemotePictures: hasImages)
    }

    /// The HTML another app put on the pasteboard: as text, as data, or inside a web archive.
    @MainActor private static func htmlString(_ pb: UIPasteboard) -> String? {
        let type = UTType.html.identifier
        if pb.contains(pasteboardTypes: [type]) {
            if let s = pb.value(forPasteboardType: type) as? String, !s.isEmpty { return s }
            if let d = pb.data(forPasteboardType: type), let s = decodeHTML(d), !s.isEmpty { return s }
        }
        for type in [UTType.webArchive.identifier, "Apple Web Archive pasteboard type"] {
            guard let d = pb.data(forPasteboardType: type), let s = webArchiveHTML(d) else { continue }
            return s
        }
        return nil
    }

    static func decodeHTML(_ d: Data) -> String? {
        guard !d.isEmpty else { return nil }
        if d.starts(with: [0xFF, 0xFE]) || d.starts(with: [0xFE, 0xFF]) { return String(data: d, encoding: .utf16) }
        return String(data: d, encoding: .utf8) ?? String(data: d, encoding: .isoLatin1)
    }

    /// The main page of a web archive (a property list): its HTML, nothing it links to.
    static func webArchiveHTML(_ d: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: d, options: [], format: nil) as? [String: Any],
              let main = plist["WebMainResource"] as? [String: Any],
              let body = main["WebResourceData"] as? Data else { return nil }
        if let mime = main["WebResourceMIMEType"] as? String, !mime.lowercased().contains("html") { return nil }
        if (main["WebResourceTextEncodingName"] as? String)?.lowercased().hasPrefix("utf-16") == true {
            return String(data: body, encoding: .utf16)
        }
        return decodeHTML(body)
    }

    // MARK: Plain text

    static func blocks(fromPlain raw: String) -> [ArticleBlock] {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = text.components(separatedBy: CharacterSet(charactersIn: "\n\u{2028}\u{2029}"))
        if looksLikeMarkdown(lines) { return markdownBlocks(lines) }
        return lines.compactMap { line in
            let t = cleanLine(cellJoined(line))
            return t.trimmingCharacters(in: .whitespaces).isEmpty ? nil : ArticleBlock.paragraph(t)
        }
    }

    static func cleanLine(_ s: String, allowTab: Bool = false) -> String {
        let stripped = ArticleHygiene.stripRefused(s, allowNewline: false, allowTab: allowTab)
        return stripped.precomposedStringWithCanonicalMapping
    }

    /// Table cells copied as text are split by tabs: they are joined with " \u{00B7} " instead of
    /// being glued together (a tab is refused outside code).
    static func cellJoined(_ s: String) -> String {
        guard s.contains("\t") else { return s }
        return s.replacingOccurrences(of: "(?<=\\S)[ ]*\\t[\\t ]*(?=\\S)", with: " \u{00B7} ", options: .regularExpression)
    }

    private static func looksLikeMarkdown(_ lines: [String]) -> Bool {
        var hits = 0
        for l in lines {
            if l.hasPrefix("# ") || l.hasPrefix("## ") || l.hasPrefix("> ") || l.hasPrefix("- ") || l.hasPrefix("* ")
                || l.hasPrefix("```") || l.range(of: "^[0-9]{1,4}\\. ", options: .regularExpression) != nil {
                hits += 1
            }
        }
        return hits > 0
    }

    private static func markdownBlocks(_ lines: [String]) -> [ArticleBlock] {
        var out: [ArticleBlock] = []
        var code: [String]?
        for raw in lines {
            if raw.hasPrefix("```") {
                if let c = code {
                    out.append(ArticleBlock(id: ArticleContract.newBlockId(), kind: .code,
                                            text: c.map { cleanLine($0, allowTab: true) }.joined(separator: "\n")))
                    code = nil
                } else {
                    code = []
                }
                continue
            }
            if code != nil {
                code?.append(raw)
                continue
            }
            let line = cleanLine(cellJoined(raw))
            if line.trimmingCharacters(in: .whitespaces).isEmpty { continue }
            let level = min(ArticleContract.maxListLevel, (line.prefix { $0 == " " }.count) / 2)
            let t = line.trimmingCharacters(in: .whitespaces)
            var block: ArticleBlock
            if t.hasPrefix("## ") {
                block = ArticleBlock(id: ArticleContract.newBlockId(), kind: .subheading, text: String(t.dropFirst(3)))
            } else if t.hasPrefix("# ") {
                block = ArticleBlock(id: ArticleContract.newBlockId(), kind: .heading, text: String(t.dropFirst(2)))
            } else if t.hasPrefix("> ") {
                block = ArticleBlock(id: ArticleContract.newBlockId(), kind: .quote(by: nil), text: String(t.dropFirst(2)))
            } else if t.hasPrefix("- ") || t.hasPrefix("* ") {
                block = ArticleBlock(id: ArticleContract.newBlockId(), kind: .bullet(level: level), text: String(t.dropFirst(2)))
            } else if let r = t.range(of: "^[0-9]{1,4}\\. ", options: .regularExpression) {
                block = ArticleBlock(id: ArticleContract.newBlockId(), kind: .numbered(level: level, start: nil),
                                     text: String(t[r.upperBound...]))
            } else {
                block = .paragraph(t)
            }
            out.append(block)
        }
        if let c = code, !c.isEmpty {
            out.append(ArticleBlock(id: ArticleContract.newBlockId(), kind: .code,
                                    text: c.map { cleanLine($0, allowTab: true) }.joined(separator: "\n")))
        }
        // The first numbered item of a run keeps its number when it is not 1.
        return ArticleCodec.canonicalBlocks(out, dropEmptyText: false)
    }

    // MARK: Rich text (RTF, RTFD)

    static func blocks(fromRich attr: NSAttributedString) -> [ArticleBlock] {
        let ns = attr.string as NSString
        let base = bodySize(attr)
        let marker = try? NSRegularExpression(pattern: "^\\t?([\\u2022\\u25E6\\u25AA\\u2023\\u2043\\-*]|[0-9]{1,4}[.)]|[a-z][.)])\\t")
        var out: [ArticleBlock] = []
        for range in ArticleText.paragraphRanges(ns) where range.length > 0 {
            let raw = ns.substring(with: range)
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            if raw.trimmingCharacters(in: .whitespaces) == "\u{FFFC}" { continue }   // a picture
            let font = attr.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
            let style = attr.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle
            let traits = font?.fontDescriptor.symbolicTraits ?? []
            let size = font?.pointSize ?? base

            // List items arrive with their marker in the text ("\t\u{2022}\t", "\t1.\t").
            var textStart = range.location
            var kind: ArticleBlock.Kind = .paragraph
            if let m = marker?.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) {
                let sym = (raw as NSString).substring(with: m.range(at: 1))
                // Nesting from the indent (about 36 pt a level).
                let indent = style?.headIndent ?? 0
                let depth = min(ArticleContract.maxListLevel, max(0, Int(indent / 36) - 1))
                kind = sym.first?.isNumber == true || sym.first?.isLetter == true
                    ? .numbered(level: depth, start: nil) : .bullet(level: depth)
                textStart += m.range.length
            } else if traits.contains(.traitMonoSpace) {
                kind = .code
            } else if size >= max(base * 1.4, base + 5) {
                kind = .heading
            } else if size >= base * 1.15, traits.contains(.traitBold) {
                kind = .subheading
            } else if let style, style.headIndent >= 20, style.firstLineHeadIndent >= 20 {
                kind = .quote(by: nil)
            }
            let body = NSRange(location: textStart, length: range.location + range.length - textStart)
            let isCode = kind == .code
            var builder = ArticlePasteBuilder(kind: kind)
            attr.enumerateAttributes(in: body, options: []) { a, r, _ in
                let marks = ArticlePaste.richMarks(a)
                let piece = ns.substring(with: r).replacingOccurrences(of: "\u{FFFC}", with: "")
                if isCode {
                    builder.append(piece, marks)
                    return
                }
                // Table cells come tab-separated: " \u{00B7} " between them, never glued.
                for (i, cell) in piece.components(separatedBy: "\t").enumerated() {
                    if i > 0 { builder.request(.cell) }
                    if !cell.isEmpty { builder.append(cell, marks) }
                }
            }
            out += builder.blocks()
        }
        return out
    }

    /// The size most of the text has (headings are measured against it, not a fixed size).
    private static func bodySize(_ attr: NSAttributedString) -> CGFloat {
        var weights: [CGFloat: Int] = [:]
        attr.enumerateAttribute(.font, in: NSRange(location: 0, length: attr.length), options: []) { v, r, _ in
            guard let f = v as? UIFont else { return }
            weights[f.pointSize.rounded(), default: 0] += r.length
        }
        return weights.max { $0.value < $1.value }?.key ?? 17
    }

    /// Bold, italic, underline, strike, monospace and web / mail links of one attribute run.
    private static func richMarks(_ a: [NSAttributedString.Key: Any]) -> ArticlePasteMarks {
        var m = ArticlePasteMarks()
        if let f = a[.font] as? UIFont {
            let t = f.fontDescriptor.symbolicTraits
            m.bold = t.contains(.traitBold)
            m.italic = t.contains(.traitItalic)
            m.code = t.contains(.traitMonoSpace)
        }
        if let s = a[.strikethroughStyle] as? Int, s != 0 { m.strike = true }
        var link: String?
        if let url = a[.link] as? URL { link = url.absoluteString } else if let s = a[.link] as? String { link = s }
        if let link, let clean = ArticlePasteHTML.link(link) {
            m.link = clean
            m.linkId = 1
        }
        if m.link == nil, let u = a[.underlineStyle] as? Int, u != 0 { m.underline = true }
        return m
    }
}

// MARK: - Editor side

extension ArticleEditorController {

    /// Copy inside the editor: our blocks (lossless) plus plain text and HTML for other apps.
    func segmentCopy(_ seg: ArticleTextSegment) {
        let sel = seg.selectedRange
        guard sel.length > 0 else { return }
        var blocks: [ArticleBlock] = []
        for r in touchedRanges(seg) where r.range.length > 0 {
            guard var b = doc.block(r.id) else { continue }
            let len = (b.text as NSString).length
            let a = r.range.location, z = min(len, r.range.location + r.range.length)
            b.spans = ArticleEdits.clip(b.spans, from: a, to: z, shift: 0)
            b.text = ArticleEdits.substring(b.text, a, z)
            blocks.append(b)
        }
        let plain = ((seg.textStorage.string as NSString).substring(with: sel))
            .replacingOccurrences(of: "\u{2028}", with: "\n")
        var item: [String: Any] = [UTType.utf8PlainText.identifier: plain]
        var copy = ArticleDoc()
        copy.blocks = blocks
        if let json = ArticleCodec.localJSON(copy) { item[ArticleContract.pasteboardType] = json }
        // Other apps (Notes, Mail, a web form) get the headings, lists, marks and links as HTML.
        item[UTType.html.identifier] = ArticleCopyHTML.html(blocks)
        UIPasteboard.general.setItems([item], options: [:])
    }

    func segmentPaste(_ seg: ArticleTextSegment) {
        guard !session.readOnly else { return }
        let existing = Set(doc.state.blocks.compactMap { $0.image?.k })
        let cid = context.cid
        let aid = session.aid
        let result = ArticlePaste.read(UIPasteboard.general) { [weak self] k in
            guard !existing.contains(k) else { return false }
            if k.hasPrefix(ArticleImage.localPrefix) {
                return self?.session.localFile(forKey: String(k.dropFirst(ArticleImage.localPrefix.count))) != nil
            }
            return aid != nil && ArticleFiles.bodyPictureNumber(k, cid: cid, aid: aid) != nil
        }
        if result.droppedRemotePictures { ToastNotice.show("Pictures from other apps weren't added. Add them with +.") }
        if result.droppedPictures { ToastNotice.show("Pictures from another article weren't added.") }
        guard !result.blocks.isEmpty else { return }
        insertBlocks(result.blocks, in: seg)
    }

    /// Several lines arriving through typing (dictation, a keyboard's paste): the plain-text rules.
    func insertPlainText(_ text: String, in seg: ArticleTextSegment, range: NSRange) {
        let blocks = ArticlePaste.blocks(fromPlain: text)
        seg.selectedRange = range
        guard !blocks.isEmpty else { return }
        insertBlocks(blocks, in: seg)
    }

    /// Puts pasted blocks at the caret as ONE undo step, cut to the limits.
    func insertBlocks(_ pasted: [ArticleBlock], in seg: ArticleTextSegment) {
        let sel = seg.selectedRange
        if sel.length > 0 { deleteRange(seg, sel) }
        guard let caret = currentCaret(), caret.blockId != ArticleCaret.titleId, let target = doc.block(caret.blockId) else { return }

        // Limits: blocks, pictures, characters.
        var blocks: [ArticleBlock] = []
        var room = ArticleLimits.charsMax - charCount
        var blockRoom = ArticleLimits.blocksMax - doc.state.blocks.count - 1
        var pictureRoom = ArticleLimits.imgsMax - doc.pictureCount
        var cut = false
        var picturesCut = false
        for var b in pasted {
            if b.isText {
                let n = b.text.unicodeScalars.count
                if n > room {
                    guard room > 0 else { cut = true; break }
                    let keep = String(String.UnicodeScalarView(b.text.unicodeScalars.prefix(room)))
                    let units = (keep as NSString).length
                    b.text = keep
                    b.spans = ArticleEdits.clip(b.spans, from: 0, to: units, shift: 0)
                    cut = true
                }
                room -= b.text.unicodeScalars.count
                if let limit = b.textLimit, b.text.unicodeScalars.count > limit, b.kind != .paragraph {
                    b = ArticleEdits.converted(b, to: .paragraph)
                }
            } else if b.image != nil {
                guard pictureRoom > 0 else { picturesCut = true; continue }
                pictureRoom -= 1
            }
            guard blockRoom > 0 else { cut = true; break }
            blockRoom -= 1
            blocks.append(b)
            if cut { break }
        }
        if cut { ToastNotice.show("Pasted text was cut to fit \(ArticleLimits.charsMax.formatted()) characters.") }
        if picturesCut { ToastNotice.show("\(ArticleLimits.imgsMax) pictures max") }
        guard !blocks.isEmpty else { return }

        let id = target.id
        let off = caret.offset

        // One plain paragraph into a text block: inline, marks kept.
        if blocks.count == 1, case .paragraph = blocks[0].kind, target.isText {
            var piece = blocks[0]
            // A heading or list item takes no soft break: a space instead (same length, marks stay put).
            if !target.takesSoftBreaks { piece.text = piece.text.replacingOccurrences(of: "\n", with: " ") }
            let n = (piece.text as NSString).length
            doc.perform("Paste", caret: nil) { st in
                guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
                var nb = Self.insertText(st.blocks[i], text: piece.text, at: off)
                if nb.takesSpans {
                    let moved = piece.spans.map { s -> ArticleSpan in var s = s; s.start += off; return s }
                    nb.spans = ArticleCodec.canonicalSpans(nb.spans + moved, dropOverlappingLinks: true)
                } else {
                    nb.spans = []
                }
                st.blocks[i] = nb
            }
            setCaret(ArticleCaret(blockId: id, offset: off + n))
            return
        }

        var caretAfter: ArticleCaret?
        doc.perform("Paste", caret: nil) { st in
            guard let i = st.blocks.firstIndex(where: { $0.id == id }) else { return }
            let rightId = ArticleEdits.split(&st.blocks, at: i, offset: off)
            st.blocks.insert(contentsOf: blocks, at: i + 1)
            let rightIndex = i + 1 + blocks.count
            let lastPasted = blocks[blocks.count - 1]
            if lastPasted.isText, rightIndex < st.blocks.count, st.blocks[rightIndex].text.isEmpty,
               st.blocks[rightIndex].id == rightId {
                st.blocks.remove(at: rightIndex)
            }
            if st.blocks[i].isText, st.blocks[i].text.isEmpty {
                st.blocks.remove(at: i)
            }
            if lastPasted.isText {
                caretAfter = ArticleCaret(blockId: lastPasted.id, offset: (lastPasted.text as NSString).length)
            } else if st.blocks.contains(where: { $0.id == rightId }) {
                caretAfter = ArticleCaret(blockId: rightId, offset: 0)
            }
        }
        if let caretAfter { setCaret(caretAfter) }
    }
}
