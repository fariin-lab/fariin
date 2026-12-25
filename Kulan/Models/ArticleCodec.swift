import Foundation

// THE ARTICLE WIRE FORMAT (contract v1, SPEC.md section 1). Three jobs, one file:
//   1. DECODE, total: whatever arrives (a Firestore read, a callable reply, the local draft file) turns
//      into an `ArticleDoc` without a crash. A bad block becomes `.unknown`, a bad span is dropped,
//      and the read caps (1.8) stop a body that is too big.
//   2. ENCODE, canonical: spans sorted and merged, `n` only on the first numbered item of a run, keys
//      only from each type's allowlist. What the server stores is what we send.
//   3. VALIDATE, the server's rules mirrored for the editor (3.3), so the editor can say what is
//      wrong before a round trip. The server still checks everything; this never replaces it.
//
// Firestore cannot hold an array directly inside an array, so the stored body may carry a block's
// spans as a JSON STRING (the way a post's `fmt` is stored) instead of `[[start,len,kind]]`. The
// decoder reads both shapes; callables send and receive the array shape.

// MARK: - Decode

enum ArticleCodec {

    /// Where a body came from, for the file-name checks. nil cid/aid = do not check (local file).
    struct Context {
        var cid: String?
        var aid: String?
        /// The local draft file and the editor pasteboard keep `local:` pictures.
        var allowLocal: Bool = false
        static let local = Context(cid: nil, aid: nil, allowLocal: true)
    }

    /// A body or draft map (`conversations/{cid}/articles/{aid}` data, or the `draft` of a callable
    /// reply). `rawBytes`, when known, enforces the 512 KB read cap before anything else.
    static func decodeDoc(_ d: [String: Any], context: Context, rawBytes: Int? = nil) -> ArticleDoc {
        var doc = ArticleDoc()
        if let rawBytes, rawBytes > ArticleContract.readMaxBytes {
            doc.cutOff = true
            doc.title = oneLine(d["title"], max: 120)
            return doc
        }
        let v = ArticleCoding.int(d["v"], in: 0...1_000_000) ?? ArticleContract.version
        doc.v = v
        doc.rev = ArticleCoding.int(d["rev"], in: 1...1_000_000)
        doc.title = oneLine(d["title"], max: 120)
        doc.sum = oneLine(d["sum"], max: 280)
        doc.sumAuto = ArticleCoding.bool(d["sumAuto"]) ?? false
        doc.cover = decodeCover(d["cover"], context: context)
        doc.dir = (d["dir"] as? String).flatMap(ArticleDirection.init(rawValue:))
        doc.stats = decodeStats(d["stats"])
        doc.files = ((d["files"] as? [Any]) ?? []).compactMap { $0 as? String }
        doc.by = d["by"] as? String
        doc.eb = d["eb"] as? String
        doc.publishedAt = ArticleTime.date(d["publishedAt"])
        doc.editedAt = ArticleTime.date(d["editedAt"])
        if v > ArticleContract.version {
            doc.needsNewerApp = true   // header only (1.8)
            return doc
        }
        let raw = (d["blocks"] as? [Any]) ?? []
        let (blocks, cut) = decodeBlocks(raw, context: context)
        doc.blocks = blocks
        doc.cutOff = cut
        return doc
    }

    /// A JSON body (the local draft file, a pasteboard, a test fixture).
    static func decodeDoc(json: Data, context: Context) -> ArticleDoc? {
        guard let obj = try? JSONSerialization.jsonObject(with: json), let d = obj as? [String: Any] else { return nil }
        // The phone's own draft file is never cut: a read cap there would lose the writer's words.
        return decodeDoc(d, context: context, rawBytes: context.allowLocal ? nil : json.count)
    }

    /// Blocks with the read caps (1.8): 1,000 blocks, 50,000 scalars, 30 pictures. Returns whether a
    /// cap stopped the walk.
    static func decodeBlocks(_ raw: [Any], context: Context) -> (blocks: [ArticleBlock], cutOff: Bool) {
        var out: [ArticleBlock] = []
        out.reserveCapacity(min(raw.count, ArticleContract.readMaxBlocks))
        var scalars = 0
        var pictures = 0
        var seen = Set<String>()
        // Read caps protect a READER from a hostile or broken body. The phone's own draft is never cut.
        let capped = !context.allowLocal
        for (i, item) in raw.enumerated() {
            if capped, out.count >= ArticleContract.readMaxBlocks { return (out, true) }
            var b = decodeBlock(item, index: i, context: context)
            // Two blocks with one id would confuse every list keyed by id: the later one gets a
            // stand-in id (reading position falls back to the earlier one, which is right).
            if seen.contains(b.id) { b.id = "dup\(i)" }
            seen.insert(b.id)
            scalars += b.text.unicodeScalars.count
            if let img = b.image {
                pictures += 1
                scalars += (img.cap?.unicodeScalars.count ?? 0) + (img.cr?.unicodeScalars.count ?? 0)
                if capped, pictures > ArticleContract.readMaxPictures { return (out, true) }
            }
            if capped, scalars > ArticleContract.readMaxScalars { return (out, true) }
            out.append(b)
        }
        return (out, false)
    }

    /// One block, never nil: anything that is not a known, well-formed block is `.unknown`.
    static func decodeBlock(_ any: Any, index: Int, context: Context) -> ArticleBlock {
        guard let d = any as? [String: Any] else {
            return unknown(type: "?", id: "unk\(index)", raw: [:])
        }
        let t = d["t"] as? String ?? "?"
        guard let id = d["id"] as? String, ArticleContract.isBlockId(id) else {
            return unknown(type: t, id: "unk\(index)", raw: d)
        }
        func text() -> String? { d["x"] as? String }
        switch t {
        case "p", "h1", "h2", "pull", "code", "quote", "ul", "ol":
            guard let x = text() else { return unknown(type: t, id: id, raw: d) }
            let kind: ArticleBlock.Kind
            switch t {
            case "p": kind = .paragraph
            case "h1": kind = .heading
            case "h2": kind = .subheading
            case "pull": kind = .pull
            case "code": kind = .code
            case "quote":
                let by = (d["by"] as? String).map { oneLine($0, max: ArticleContract.maxByLength) }
                kind = .quote(by: (by?.isEmpty ?? true) ? nil : by)
            case "ul":
                kind = .bullet(level: level(d["lvl"]))
            default:
                kind = .numbered(level: level(d["lvl"]),
                                 start: ArticleCoding.int(d["n"], in: 1...ArticleContract.maxListStart))
            }
            var b = ArticleBlock(id: id, kind: kind, text: x)
            if b.takesSpans { b.spans = decodeSpans(d["s"], text: x) }
            return b
        case "img":
            guard let k = d["k"] as? String, imageKeyReadable(k, context: context),
                  let w = ArticleCoding.int(d["w"], in: 1...ArticleContract.maxImageSide),
                  let h = ArticleCoding.int(d["h"], in: 1...ArticleContract.maxImageSide) else {
                return unknown(type: t, id: id, raw: d)
            }
            var img = ArticleImage(k: k, w: w, h: h)
            img.bh = ArticleCoding.blurhash(d["bh"])
            img.cap = optionalLine(d["cap"], max: ArticleContract.maxCaptionLength)
            img.cr = optionalLine(d["cr"], max: ArticleContract.maxCreditLength)
            img.alt = optionalLine(d["alt"], max: ArticleContract.maxAltLength)
            img.wide = ArticleCoding.bool(d["wide"]) ?? false
            return ArticleBlock(id: id, kind: .image(img))
        case "hr":
            return ArticleBlock(id: id, kind: .divider)
        default:
            return unknown(type: t, id: id, raw: d)
        }
    }

    static func decodeCover(_ any: Any?, context: Context) -> ArticleCover? {
        guard let d = any as? [String: Any], let k = d["k"] as? String, coverKeyReadable(k, context: context),
              let w = ArticleCoding.int(d["w"], in: 1...ArticleContract.maxImageSide),
              let h = ArticleCoding.int(d["h"], in: 1...ArticleContract.maxImageSide) else { return nil }
        var c = ArticleCover(k: k, w: w, h: h)
        c.bh = ArticleCoding.blurhash(d["bh"])
        c.fx = ArticleCoding.unit(d["fx"])
        c.fy = ArticleCoding.unit(d["fy"])
        c.tint = ArticleCoding.tint(d["tint"])
        c.cap = optionalLine(d["cap"], max: ArticleContract.maxCaptionLength)
        c.cr = optionalLine(d["cr"], max: ArticleContract.maxCreditLength)
        c.alt = optionalLine(d["alt"], max: ArticleContract.maxAltLength)
        return c
    }

    static func decodeStats(_ any: Any?) -> ArticleStats? {
        guard let d = any as? [String: Any] else { return nil }
        return ArticleStats(chars: ArticleCoding.int(d["chars"], in: 0...10_000_000) ?? 0,
                            words: ArticleCoding.int(d["words"], in: 0...10_000_000) ?? 0,
                            imgs: ArticleCoding.int(d["imgs"], in: 0...10_000) ?? 0,
                            mins: ArticleCoding.int(d["mins"], in: 1...250) ?? 1)
    }

    /// Spans as stored: `[[start, len, kind(, url)]]`, or that list as a JSON string. Each bad span
    /// is dropped alone (1.8); at most 200 are kept; the result is canonical.
    static func decodeSpans(_ any: Any?, text: String) -> [ArticleSpan] {
        var list: [Any] = []
        if let a = any as? [Any] {
            list = a
        } else if let s = any as? String, !s.isEmpty, s.utf8.count <= 64_000,
                  let data = s.data(using: .utf8),
                  let a = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
            list = a
        }
        guard !list.isEmpty else { return [] }
        let units = Array(text.utf16)
        var out: [ArticleSpan] = []
        for item in list {
            if out.count >= ArticleContract.maxSpansPerBlock { break }
            guard let e = item as? [Any], e.count == 3 || e.count == 4,
                  let start = ArticleCoding.strictInt(e[0]), let len = ArticleCoding.strictInt(e[1]),
                  let k = e[2] as? String, let kind = ArticleSpan.Kind(rawValue: k) else { continue }
            guard start >= 0, len >= 1, start + len <= units.count,
                  !ArticleUnicode.splitsSurrogate(units, at: start),
                  !ArticleUnicode.splitsSurrogate(units, at: start + len) else { continue }
            if kind == .link {
                guard e.count == 4, let raw = e[3] as? String, let url = TextLink.cleanURL(raw) else { continue }
                out.append(ArticleSpan(start: start, len: len, kind: .link, url: url))
            } else {
                guard e.count == 3 else { continue }
                out.append(ArticleSpan(start: start, len: len, kind: kind))
            }
        }
        return canonicalSpans(out, dropOverlappingLinks: true)
    }

    // MARK: Read helpers

    private static func unknown(type: String, id: String, raw: [String: Any]) -> ArticleBlock {
        let data = (try? JSONSerialization.data(withJSONObject: jsonSafe(raw), options: [.sortedKeys])) ?? Data()
        return ArticleBlock(id: id, kind: .unknown(ArticleUnknownBlock(type: type, raw: data)))
    }

    /// Firestore values that JSON cannot hold (Timestamp, references) are dropped from an unknown
    /// block's kept copy; the server refuses such a block anyway.
    private static func jsonSafe(_ any: Any) -> Any {
        switch any {
        case let d as [String: Any]:
            var out: [String: Any] = [:]
            for (k, v) in d { if let s = jsonSafeOrNil(v) { out[k] = s } }
            return out
        case let a as [Any]:
            return a.compactMap(jsonSafeOrNil)
        default:
            return jsonSafeOrNil(any) ?? NSNull()
        }
    }
    private static func jsonSafeOrNil(_ v: Any) -> Any? {
        switch v {
        case is String, is NSNumber, is NSNull: return v
        case let d as [String: Any]: return jsonSafe(d)
        case let a as [Any]: return jsonSafe(a)
        default: return nil
        }
    }

    private static func level(_ any: Any?) -> Int {
        ArticleCoding.int(any, in: 0...ArticleContract.maxListLevel) ?? 0
    }

    /// One line of at most `max` scalars (read side: cut, never refused).
    static func oneLine(_ any: Any?, max: Int) -> String {
        guard var s = any as? String else { return "" }
        if s.contains("\n") || s.contains("\r") {
            s = s.replacingOccurrences(of: "\r\n", with: " ")
                .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        if s.unicodeScalars.count > max { s = String(String.UnicodeScalarView(s.unicodeScalars.prefix(max))) }
        return s
    }

    private static func optionalLine(_ any: Any?, max: Int) -> String? {
        let s = oneLine(any, max: max)
        return s.isEmpty ? nil : s
    }

    /// Read side: a body picture is `r2:chat/{cid}/{aid}-a{N}.enc` (never an https link, 1.3).
    static func imageKeyReadable(_ k: String, context: Context) -> Bool {
        if context.allowLocal, k.hasPrefix(ArticleImage.localPrefix) { return k.count > ArticleImage.localPrefix.count }
        return ArticleFiles.bodyPictureNumber(k, cid: context.cid, aid: context.aid) != nil
    }

    static func coverKeyReadable(_ k: String, context: Context) -> Bool {
        if context.allowLocal, k.hasPrefix(ArticleImage.localPrefix) { return k.count > ArticleImage.localPrefix.count }
        return ArticleFiles.coverNumber(k, cid: context.cid, aid: context.aid) != nil
    }

    // MARK: - Encode

    /// The `doc` a draft save / publish / update sends: `{title, sum, cover, blocks}`.
    /// Pictures still on this phone (`local:`) are left out (a draft is saved again once they are
    /// uploaded; Publish is not offered while any is pending). `forPublish` also drops text blocks
    /// that are empty after trimming, which the server would drop anyway (1.3).
    static func wireDoc(_ doc: ArticleDoc, forPublish: Bool) -> [String: Any] {
        let title = forPublish ? publishTitle(doc.title) : doc.title
        var out: [String: Any] = ["title": title, "sum": doc.sum]
        if let c = doc.cover, !c.isLocal { out["cover"] = encodeCover(c) } else { out["cover"] = NSNull() }
        var blocks = doc.blocks.filter { !($0.image?.isLocal ?? false) }
        blocks = canonicalBlocks(blocks, dropEmptyText: forPublish)
        out["blocks"] = blocks.map(encodeBlock)
        return out
    }

    /// The title as Publish / Update send it: no spaces or line breaks at either end. The server
    /// refuses a published title that is not trimmed (ART_TITLE "spaces"), and a word picked from
    /// the keyboard's suggestions leaves a space after the last word.
    static func publishTitle(_ title: String) -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The whole document as JSON for the local draft file or the pasteboard: local pictures kept,
    /// nothing dropped, keys sorted (stable bytes, so "changed since the last save" is a byte test).
    static func localJSON(_ doc: ArticleDoc) -> Data? {
        var out: [String: Any] = ["v": ArticleContract.version, "title": doc.title, "sum": doc.sum,
                                  "blocks": doc.blocks.map(encodeBlock)]
        if let c = doc.cover { out["cover"] = encodeCover(c) }
        return try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    /// Sorted-key JSON bytes of a wire doc: its size is the server's 512 KB measure (slashes not
    /// escaped, the way the server's JSON.stringify counts).
    static func jsonBytes(_ wire: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func encodeCover(_ c: ArticleCover) -> [String: Any] {
        var d: [String: Any] = ["k": c.k, "w": c.w, "h": c.h]
        if let bh = c.bh { d["bh"] = bh }
        if let fx = c.fx { d["fx"] = fx }
        if let fy = c.fy { d["fy"] = fy }
        if let tint = c.tint { d["tint"] = tint }
        if let cap = c.cap, !cap.isEmpty { d["cap"] = cap }
        if let cr = c.cr, !cr.isEmpty { d["cr"] = cr }
        if let alt = c.alt, !alt.isEmpty { d["alt"] = alt }
        return d
    }

    /// One block in canonical wire form. An unknown block goes back exactly as it came.
    static func encodeBlock(_ b: ArticleBlock) -> [String: Any] {
        var d: [String: Any] = ["t": b.type, "id": b.id]
        switch b.kind {
        case .paragraph, .heading, .subheading, .pull, .code:
            d["x"] = b.text
        case .quote(let by):
            d["x"] = b.text
            if let by, !by.isEmpty { d["by"] = by }
        case .bullet(let level):
            d["x"] = b.text
            if level > 0 { d["lvl"] = level }
        case .numbered(let level, let start):
            d["x"] = b.text
            if level > 0 { d["lvl"] = level }
            if let start { d["n"] = start }
        case .image(let img):
            d["k"] = img.k
            d["w"] = img.w
            d["h"] = img.h
            if let bh = img.bh { d["bh"] = bh }
            if let cap = img.cap, !cap.isEmpty { d["cap"] = cap }
            if let cr = img.cr, !cr.isEmpty { d["cr"] = cr }
            if let alt = img.alt, !alt.isEmpty { d["alt"] = alt }
            if img.wide { d["wide"] = true }
        case .divider:
            break
        case .unknown(let u):
            if let obj = try? JSONSerialization.jsonObject(with: u.raw), let raw = obj as? [String: Any] {
                return raw
            }
            return d
        }
        if b.takesSpans, !b.spans.isEmpty {
            d["s"] = canonicalSpans(b.spans, dropOverlappingLinks: false).map(encodeSpan)
        }
        return d
    }

    static func encodeSpan(_ s: ArticleSpan) -> [Any] {
        if s.kind == .link { return [s.start, s.len, s.kind.rawValue, s.url ?? ""] }
        return [s.start, s.len, s.kind.rawValue]
    }

    // MARK: - Canonical structure (1.4)

    /// Sorted by start, then kind order (b, i, u, st, c, l). Touching or overlapping spans of the
    /// same kind among b/i/u/st/c are merged. Links are never merged; with `dropOverlappingLinks`
    /// (read side) a link that overlaps an earlier one is dropped.
    static func canonicalSpans(_ spans: [ArticleSpan], dropOverlappingLinks: Bool) -> [ArticleSpan] {
        guard spans.count > 1 else { return spans.filter { $0.len > 0 } }
        var out: [ArticleSpan] = []
        for kind in ArticleSpan.Kind.allCases {
            let same = spans.filter { $0.kind == kind && $0.len > 0 }.sorted { ($0.start, $0.len) < ($1.start, $1.len) }
            if kind == .link {
                var lastEnd = -1
                for s in same {
                    if dropOverlappingLinks, s.start < lastEnd { continue }
                    out.append(s)
                    lastEnd = max(lastEnd, s.end)
                }
                continue
            }
            var cur: ArticleSpan?
            for s in same {
                if var c = cur, s.start <= c.end {
                    c.len = max(c.end, s.end) - c.start
                    cur = c
                } else {
                    if let c = cur { out.append(c) }
                    cur = s
                }
            }
            if let c = cur { out.append(c) }
        }
        return out.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            if $0.kind.order != $1.kind.order { return $0.kind.order < $1.kind.order }
            if $0.len != $1.len { return $0.len < $1.len }
            return ($0.url ?? "") < ($1.url ?? "")
        }
    }

    /// Block structure as the server stores it: canonical spans, `n` only on the first numbered item
    /// of a run, and (publish) text blocks empty after trimming dropped whole.
    static func canonicalBlocks(_ blocks: [ArticleBlock], dropEmptyText: Bool) -> [ArticleBlock] {
        var out: [ArticleBlock] = []
        out.reserveCapacity(blocks.count)
        for var b in blocks {
            if dropEmptyText, b.isText, b.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if !b.takesSpans { b.spans = [] } else { b.spans = canonicalSpans(b.spans, dropOverlappingLinks: false) }
            out.append(b)
        }
        let firsts = ArticleNumbering.runStarts(out)
        for i in out.indices {
            if case .numbered(let level, let start) = out[i].kind, start != nil, !firsts.contains(i) {
                out[i].kind = .numbered(level: level, start: nil)
            }
        }
        return out
    }

    // MARK: - Text made from a body

    /// Every word in reading order, for "Copy all text" and the sign-out "Copy text" button:
    /// title, then each block on its own line(s), a picture as "[picture: alt or caption]".
    static func plainText(_ doc: ArticleDoc) -> String {
        var lines: [String] = []
        if !doc.title.isEmpty { lines.append(doc.title); lines.append("") }
        if !doc.sum.isEmpty, !doc.sumAuto { lines.append(doc.sum); lines.append("") }
        let labels = ArticleNumbering.labels(doc.blocks)
        for b in doc.blocks {
            let indent = String(repeating: "    ", count: b.listLevel)
            switch b.kind {
            case .bullet: lines.append(indent + "\u{2022} " + b.text)
            case .numbered: lines.append(indent + (labels[b.id] ?? "1.") + " " + b.text)
            case .quote(let by):
                lines.append("\u{201C}" + b.text + "\u{201D}")
                if let by { lines.append("  " + by) }
            case .image(let img):
                let words = (img.alt?.isEmpty == false ? img.alt : img.cap) ?? ""
                lines.append(words.isEmpty ? "[picture]" : "[picture: \(words)]")
            case .divider: lines.append("* * *")
            case .unknown: continue
            default: lines.append(b.text)
            }
        }
        return lines.joined(separator: "\n")
    }

    /// The card post's text and `fmt` exactly as the server writes them (2.2): bold title, summary,
    /// the update line and the post link. Used for the pending card right after Publish and in tests.
    static func fallbackText(title: String, sum: String, cid: String, aid: String) -> (text: String, fmt: String) {
        let link = "https://fariin.com/c/\(cid)/\(aid)"
        var text = title + "\n\n"
        if !sum.isEmpty { text += sum + "\n\n" }
        text += "Update Fariin to read the full article:\n"
        let linkStart = text.utf16.count
        text += link
        let spans: [[Any]] = [[0, title.utf16.count, "b"], [linkStart, link.utf16.count, "l", link]]
        let data = (try? JSONSerialization.data(withJSONObject: spans, options: [.withoutEscapingSlashes])) ?? Data()
        return (text, String(data: data, encoding: .utf8) ?? "[]")
    }

    /// Counts as the server makes them (1.9), for the editor's "Article info" and counters. The
    /// server's `stats` always win once it has answered.
    static func localStats(_ doc: ArticleDoc) -> ArticleStats {
        var words = 0
        var imgs = 0
        for b in doc.blocks {
            if b.isText { words += ArticleUnicode.wordCount(b.text) }
            if let img = b.image {
                imgs += 1
                words += ArticleUnicode.wordCount(img.cap ?? "")
            }
        }
        let mins = min(250, max(1, Int((Double(words) / 200 + Double(imgs) / 6).rounded())))
        return ArticleStats(chars: ArticleValidator.countedScalars(doc), words: words, imgs: imgs, mins: mins)
    }

    /// The body's direction from the title's first strong character, else the first text block's.
    static func direction(of doc: ArticleDoc) -> ArticleDirection {
        if let d = ArticleUnicode.direction(of: doc.title) { return d }
        for b in doc.blocks where b.isText {
            if let d = ArticleUnicode.direction(of: b.text) { return d }
        }
        return .ltr
    }
}

// MARK: - File names (1.3, 1.5, 2.1)

enum ArticleFiles {
    /// N of `r2:chat/{cid}/{aid}-a{N}.enc` (1...399), or nil. cid/aid nil = any.
    static func bodyPictureNumber(_ k: String, cid: String?, aid: String?) -> Int? {
        guard k.hasPrefix("r2:") else { return nil }
        return number(path: String(k.dropFirst(3)), letter: "a", max: ArticleContract.maxBodyPictureNumber, cid: cid, aid: aid)
    }

    /// N of a cover reference (1...99): `r2:chat/{cid}/{aid}-c{N}.enc`, or a Firebase Storage
    /// download URL whose object path is `chat/{cid}/{aid}-c{N}.enc`.
    static func coverNumber(_ k: String, cid: String?, aid: String?) -> Int? {
        if k.hasPrefix("r2:") {
            return number(path: String(k.dropFirst(3)), letter: "c", max: ArticleContract.maxCoverNumber, cid: cid, aid: aid)
        }
        guard k.hasPrefix("https://firebasestorage.googleapis.com/"), let path = storagePath(k) else { return nil }
        return number(path: path, letter: "c", max: ArticleContract.maxCoverNumber, cid: cid, aid: aid)
    }

    /// The decoded object path of a Storage download URL (`.../o/<path>?alt=media...`).
    static func storagePath(_ url: String) -> String? {
        guard let path = URLComponents(string: url)?.percentEncodedPath,
              let r = path.range(of: "/o/") else { return nil }
        return String(path[r.upperBound...]).removingPercentEncoding
    }

    /// The file name part of a reference ("{aid}-a3.enc"), for `files` and purge bookkeeping.
    static func fileName(_ k: String) -> String? {
        let path: String?
        if k.hasPrefix("r2:") { path = String(k.dropFirst(3)) } else { path = storagePath(k) }
        return path?.split(separator: "/").last.map(String.init)
    }

    private static func number(path: String, letter: Character, max: Int, cid: String?, aid: String?) -> Int? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "chat", !parts[1].isEmpty else { return nil }
        if let cid, parts[1] != cid { return nil }
        let name = parts[2]
        guard name.hasSuffix(".enc"), let dash = name.lastIndex(of: "-") else { return nil }
        let fileAid = name[..<dash]
        guard !fileAid.isEmpty, fileAid.count <= 64,
              fileAid.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        if let aid, fileAid != aid { return nil }
        let tail = name[name.index(after: dash)..<name.index(name.endIndex, offsetBy: -4)]
        guard tail.first == letter else { return nil }
        let digits = tail.dropFirst()
        guard !digits.isEmpty, digits.first != "0", digits.count <= 3,
              digits.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(digits), n >= 1, n <= max else { return nil }
        return n
    }
}

// MARK: - List numbering (1.3)

enum ArticleNumbering {
    /// Indexes of numbered items that start a run (the only ones whose `n` counts). Consecutive
    /// numbered items at one level are one run; a non-list block ends every run; a deeper list item
    /// does not break an outer run; a bullet at the same level does.
    static func runStarts(_ blocks: [ArticleBlock]) -> Set<Int> {
        var starts = Set<Int>()
        var active = [false, false, false]
        for (i, b) in blocks.enumerated() {
            switch b.kind {
            case .numbered(let level, _):
                let l = min(max(level, 0), 2)
                for deeper in (l + 1)..<3 { active[deeper] = false }
                if !active[l] { starts.insert(i) }
                active[l] = true
            case .bullet(let level):
                let l = min(max(level, 0), 2)
                for deeper in l..<3 { active[deeper] = false }
            default:
                active = [false, false, false]
            }
        }
        return starts
    }

    /// Block id -> marker: level 0 "1.", level 1 "a.", level 2 "i." (lower roman).
    static func labels(_ blocks: [ArticleBlock]) -> [String: String] {
        var out: [String: String] = [:]
        var counter = [0, 0, 0]
        let starts = runStarts(blocks)
        for (i, b) in blocks.enumerated() {
            guard case .numbered(let level, let start) = b.kind else { continue }
            let l = min(max(level, 0), 2)
            if starts.contains(i) { counter[l] = start ?? 1 } else { counter[l] += 1 }
            out[b.id] = marker(counter[l], level: l)
        }
        return out
    }

    static func marker(_ n: Int, level: Int) -> String {
        switch level {
        case 1: return alpha(n) + "."
        case 2: return roman(n) + "."
        default: return "\(n)."
        }
    }

    /// 1 -> a, 26 -> z, 27 -> aa.
    static func alpha(_ n: Int) -> String {
        guard n > 0 else { return "\(n)" }
        var n = n
        var out = ""
        while n > 0 {
            n -= 1
            out = String(Character(UnicodeScalar(UInt8(97 + n % 26)))) + out
            n /= 26
        }
        return out
    }

    /// Lower-case roman numerals up to 3,999; plain digits beyond.
    static func roman(_ n: Int) -> String {
        guard n > 0, n < 4_000 else { return "\(n)" }
        let table: [(Int, String)] = [(1000, "m"), (900, "cm"), (500, "d"), (400, "cd"), (100, "c"), (90, "xc"),
                                      (50, "l"), (40, "xl"), (10, "x"), (9, "ix"), (5, "v"), (4, "iv"), (1, "i")]
        var n = n
        var out = ""
        for (v, s) in table { while n >= v { out += s; n -= v } }
        return out
    }
}

// MARK: - Unicode helpers

enum ArticleUnicode {
    /// True when a span edge at `i` would fall between the two halves of a surrogate pair.
    static func splitsSurrogate(_ units: [UInt16], at i: Int) -> Bool {
        guard i > 0, i < units.count else { return false }
        return UTF16.isLeadSurrogate(units[i - 1]) && UTF16.isTrailSurrogate(units[i])
    }

    static func scalars(_ s: String) -> Int { s.unicodeScalars.count }

    /// Words as the server counts them (1.9): whitespace-separated tokens holding a letter or digit.
    static func wordCount(_ s: String) -> Int {
        var count = 0
        var inToken = false
        var tokenHasWord = false
        for u in s.unicodeScalars {
            if u.properties.isWhitespace {
                if inToken, tokenHasWord { count += 1 }
                inToken = false
                tokenHasWord = false
            } else {
                inToken = true
                if isLetterOrDigit(u) { tokenHasWord = true }
            }
        }
        if inToken, tokenHasWord { count += 1 }
        return count
    }

    /// `\p{L}` or `\p{N}`.
    static func isLetterOrDigit(_ u: Unicode.Scalar) -> Bool {
        switch u.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    static func hasLetterOrDigit(_ s: String) -> Bool { s.unicodeScalars.contains(where: isLetterOrDigit) }

    /// Direction of the first strong character; nil when the text has none.
    static func direction(of s: String) -> ArticleDirection? {
        for u in s.unicodeScalars {
            if isRTL(u) { return .rtl }
            if u.properties.isAlphabetic { return .ltr }
        }
        return nil
    }

    /// Scripts written right to left (Hebrew, Arabic, Syriac, Thaana, NKo, Samaritan, Mandaic and
    /// their presentation forms and supplementary blocks).
    static func isRTL(_ u: Unicode.Scalar) -> Bool {
        let v = u.value
        return (0x0590...0x08FF).contains(v) || (0xFB1D...0xFDFF).contains(v) || (0xFE70...0xFEFF).contains(v)
            || (0x10800...0x10FFF).contains(v) || (0x1E800...0x1EFFF).contains(v)
    }
}

// MARK: - Whole-block NFC with span remap (1.1, R23)

enum ArticleNFC {
    /// Byte-exact test. (Swift's `==` on String compares canonical equivalence, so it cannot tell.)
    static func isNFC(_ s: String) -> Bool {
        s.utf16.elementsEqual(s.precomposedStringWithCanonicalMapping.utf16)
    }

    /// The WHOLE text of a block in NFC, with every span edge moved to the same place in the new
    /// text. Normalising per attribute run would leave a combining mark split from its base (Arabic
    /// script); here a cluster is normalised as a whole, and an edge that fell inside a cluster that
    /// changed moves to the cluster's start (a span start) or end (a span end).
    static func normalize(_ text: String, spans: [ArticleSpan]) -> (text: String, spans: [ArticleSpan]) {
        if isNFC(text) { return (text, spans) }
        struct Piece { let o0: Int; let o1: Int; let n0: Int; let n1: Int; let same: Bool }
        var pieces: [Piece] = []
        var out = ""
        var o = 0
        var n = 0
        for ch in text {
            let old = String(ch)
            let new = old.precomposedStringWithCanonicalMapping
            let ol = old.utf16.count
            let nl = new.utf16.count
            pieces.append(Piece(o0: o, o1: o + ol, n0: n, n1: n + nl, same: old.utf16.elementsEqual(new.utf16)))
            out += new
            o += ol
            n += nl
        }
        let whole = text.precomposedStringWithCanonicalMapping
        guard out.utf16.elementsEqual(whole.utf16) else {
            // Never seen in practice: clusters are closed under composition. Keep the text right
            // and drop the spans rather than draw them on the wrong letters.
            return (whole, [])
        }
        func map(_ x: Int, isEnd: Bool) -> Int {
            // Binary search for the piece holding x.
            var lo = 0, hi = pieces.count - 1
            if x <= 0 { return 0 }
            if x >= o { return n }
            while lo <= hi {
                let mid = (lo + hi) / 2
                let p = pieces[mid]
                if x < p.o0 { hi = mid - 1 } else if x >= p.o1 { lo = mid + 1 } else {
                    if x == p.o0 { return p.n0 }
                    if p.same { return p.n0 + (x - p.o0) }
                    return isEnd ? p.n1 : p.n0
                }
            }
            return n
        }
        var mapped: [ArticleSpan] = []
        for s in spans {
            let a = map(s.start, isEnd: false)
            let b = map(s.end, isEnd: true)
            guard b > a else { continue }
            var m = s
            m.start = a
            m.len = b - a
            mapped.append(m)
        }
        return (out, ArticleCodec.canonicalSpans(mapped, dropOverlappingLinks: false))
    }
}

// MARK: - Links (3.4)

enum ArticleLinks {
    static let schemes: Set<String> = ["https", "http", "mailto", "tel", "fariin"]
    private static let zeroWidth = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{2060}\u{FEFF}")

    /// What the editor stores for what a person typed or pasted: trimmed, `https://` added when there
    /// is no scheme, scheme lower-cased, host in punycode. nil = this link can't be used.
    static func clean(_ typed: String) -> String? {
        let edge = CharacterSet(charactersIn: "\u{200E}\u{200F}\u{061C}").union(.whitespacesAndNewlines)
        var s = typed.trimmingCharacters(in: edge)
        guard !s.isEmpty else { return nil }
        if let r = s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression),
           schemes.contains(String(s[r].dropLast()).lowercased()) {
            s = s[r].lowercased() + s[r.upperBound...]
        } else if s.contains("@"), !s.contains("/"), !s.contains(":") {
            s = "mailto:" + s
        } else if s.range(of: "^[A-Za-z][A-Za-z0-9+.-]*:", options: .regularExpression) != nil,
                  s.range(of: "^[A-Za-z0-9.-]+:[0-9]", options: .regularExpression) == nil {
            return nil   // another scheme: javascript:, data:, file:, kulan: ...
        } else {
            s = "https://" + s
        }
        if s.hasPrefix("http://") || s.hasPrefix("https://") {
            guard let ascii = asciiHost(s) else { return nil }
            s = ascii
        }
        return isValid(s) ? s : nil
    }

    /// The strict wire rule the server applies to every `l` span (3.4).
    static func isValid(_ url: String) -> Bool {
        let units = url.utf16.count
        guard units >= 1, units <= ArticleContract.maxLinkLength else { return false }
        for u in url.unicodeScalars {
            if u.properties.isWhitespace || u.properties.generalCategory == .control { return false }
            if zeroWidth.contains(u) || BidiControls.set.contains(u) { return false }
        }
        guard let r = url.range(of: "^[a-z][a-z0-9+.-]*:", options: .regularExpression) else { return false }
        let scheme = String(url[r].dropLast())
        guard schemes.contains(scheme) else { return false }
        let rest = url[r.upperBound...]
        switch scheme {
        case "http", "https":
            // URLComponents.host decodes IDNs on recent systems. Check ASCII
            // rules against the serialized authority that clean() will send.
            guard rest.hasPrefix("//"), let comps = URLComponents(string: url),
                  comps.user == nil, comps.password == nil, comps.host?.isEmpty == false else { return false }
            let authority = rest.dropFirst(2).prefix { $0 != "/" && $0 != "?" && $0 != "#" }
            let host = String(authority.prefix { $0 != ":" })
            guard !authority.contains("@"), host.contains("."), host.utf8.count <= 253,
                  host.range(of: "^[A-Za-z0-9.-]+$", options: .regularExpression) != nil,
                  !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else { return false }
            if let port = comps.port, port != 80, port != 443 { return false }
            return true
        case "mailto":
            return url.filter { $0 == "@" }.count == 1 && !rest.isEmpty
        case "tel":
            return !rest.isEmpty && rest.count <= 32
                && rest.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "+" || $0 == "-" || $0 == " ") }
        case "fariin":
            return !rest.isEmpty
        default:
            return false
        }
    }

    /// The host to name in "One of the links can't be used: <host>."
    static func host(of url: String) -> String? {
        if let h = URLComponents(string: url)?.host, !h.isEmpty { return h }
        return nil
    }

    /// `https://bücher.de/x` -> `https://xn--bcher-kva.de/x`. nil when the host cannot be converted.
    static func asciiHost(_ url: String) -> String? {
        guard let schemeEnd = url.range(of: "://") else { return nil }
        let head = url[..<schemeEnd.upperBound]
        let afterScheme = url[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = String(afterScheme[..<authorityEnd])
        let tail = afterScheme[authorityEnd...]
        if authority.unicodeScalars.allSatisfy({ $0.isASCII }) {
            return String(head) + authority.lowercased() + tail
        }
        guard !authority.contains("@") else { return nil }
        var host = authority
        var port = ""
        if let colon = authority.lastIndex(of: ":"),
           authority[authority.index(after: colon)...].allSatisfy({ $0.isASCII && $0.isNumber }) {
            host = String(authority[..<colon])
            port = String(authority[colon...])
        }
        let dots: Set<Character> = ["\u{3002}", "\u{FF0E}", "\u{FF61}"]
        host = String(host.map { dots.contains($0) ? "." : $0 }).lowercased().precomposedStringWithCanonicalMapping
        var labels: [String] = []
        for label in host.split(separator: ".", omittingEmptySubsequences: false) {
            guard let p = Punycode.encodeLabel(String(label)) else { return nil }
            labels.append(p)
        }
        return String(head) + labels.joined(separator: ".") + port + tail
    }
}

/// RFC 3492 encoder for one host label (the server uses `url.domainToASCII`).
enum Punycode {
    private static let base = 36, tmin = 1, tmax = 26, skew = 38, damp = 700
    private static let initialBias = 72, initialN = 128

    static func encodeLabel(_ label: String) -> String? {
        let input = label.unicodeScalars.map { Int($0.value) }
        if input.allSatisfy({ $0 < 0x80 }) { return label }
        var output = String(String.UnicodeScalarView(label.unicodeScalars.filter { $0.isASCII }))
        let b = output.unicodeScalars.count
        var h = b
        if b > 0 { output += "-" }
        var n = initialN
        var delta = 0
        var bias = initialBias
        while h < input.count {
            guard let m = input.filter({ $0 >= n }).min() else { return nil }
            let (mul, o1) = (m - n).multipliedReportingOverflow(by: h + 1)
            guard !o1 else { return nil }
            delta += mul
            n = m
            for c in input {
                if c < n { delta += 1 }
                if c == n {
                    var q = delta
                    var k = base
                    while true {
                        let t = k <= bias ? tmin : (k >= bias + tmax ? tmax : k - bias)
                        if q < t { break }
                        output.append(digit(t + (q - t) % (base - t)))
                        q = (q - t) / (base - t)
                        k += base
                    }
                    output.append(digit(q))
                    bias = adapt(delta, numPoints: h + 1, first: h == b)
                    delta = 0
                    h += 1
                }
            }
            delta += 1
            n += 1
        }
        return "xn--" + output
    }

    private static func digit(_ d: Int) -> Character {
        Character(UnicodeScalar(UInt8(d < 26 ? 97 + d : 22 + d)))   // 0-25 a-z, 26-35 0-9
    }

    private static func adapt(_ delta: Int, numPoints: Int, first: Bool) -> Int {
        var delta = first ? delta / damp : delta / 2
        delta += delta / numPoints
        var k = 0
        while delta > ((base - tmin) * tmax) / 2 {
            delta /= base - tmin
            k += base
        }
        return k + (base - tmin + 1) * delta / (delta + skew)
    }
}

// MARK: - Validator (the server's rules for the editor, 3.3)

/// One problem, in the server's words: the reason code plus where it is.
struct ArticleIssue: Equatable, Error {
    var reason: ArticleReason
    var blockId: String? = nil
    var field: String? = nil
    var host: String? = nil
    /// ART_TOO_LONG: how many scalars over.
    var over: Int? = nil
}

enum ArticleValidator {
    enum Mode { case draft, publish }

    /// The first problem the server would find in `doc` (after `ArticleCodec.wireDoc`), or nil.
    /// Same order as the server (3.3), minus the checks only the server can make (issued names,
    /// HEAD of files, rate limits). `cid`/`aid` nil skip the file-name ownership check.
    static func firstIssue(_ doc: ArticleDoc, mode: Mode, cid: String?, aid: String?) -> ArticleIssue? {
        var blocks = doc.blocks.filter { !($0.image?.isLocal ?? false) }
        blocks = ArticleCodec.canonicalBlocks(blocks, dropEmptyText: mode == .publish)
        var checked = doc
        checked.blocks = blocks
        if mode == .publish { checked.title = ArticleCodec.publishTitle(doc.title) }
        if let c = doc.cover, c.isLocal { checked.cover = nil }

        // 6. size
        let wire = ArticleCodec.wireDoc(checked, forPublish: mode == .publish)
        if let bytes = ArticleCodec.jsonBytes(wire), bytes.count > ArticleLimits.bytesMax {
            return ArticleIssue(reason: .tooBig)
        }
        // 7. version
        guard checked.v == ArticleContract.version else { return ArticleIssue(reason: .badDoc, field: "v") }
        // title / summary hygiene (shape only; the 1-120 rule is step 15)
        if !ArticleHygiene.isCleanLine(checked.title, strict: true) { return ArticleIssue(reason: .badText, field: "title") }
        if checked.title.unicodeScalars.count > ArticleLimits.titleMax { return ArticleIssue(reason: .title) }
        if !ArticleHygiene.isCleanLine(checked.sum, strict: true) { return ArticleIssue(reason: .badText, field: "sum") }
        if checked.sum.unicodeScalars.count > ArticleLimits.sumMax { return ArticleIssue(reason: .badDoc, field: "sum") }
        if let c = checked.cover, let issue = coverIssue(c, cid: cid, aid: aid) { return issue }

        // 9. blocks
        if blocks.count > ArticleLimits.blocksMax { return ArticleIssue(reason: .tooManyBlocks) }
        var ids = Set<String>()
        var total = countedScalars(checked, blocksOverride: nil, coverOnly: true)
        var spansTotal = 0
        var keys = Set<String>()
        var pictures = 0
        for b in blocks {
            if case .unknown = b.kind { return ArticleIssue(reason: .badBlock, blockId: b.id, field: "t") }
            guard ArticleContract.isBlockId(b.id), !ids.contains(b.id) else {
                return ArticleIssue(reason: .badBlock, blockId: b.id, field: "id")
            }
            ids.insert(b.id)
            if let issue = blockIssue(b, cid: cid, aid: aid) { return issue }
            total += blockScalars(b)
            if total > ArticleLimits.charsMax {
                return ArticleIssue(reason: .tooLong, over: total - ArticleLimits.charsMax)
            }
            // 11 / 12. spans and links
            if !b.spans.isEmpty {
                if !b.takesSpans || b.spans.count > ArticleContract.maxSpansPerBlock {
                    return ArticleIssue(reason: .badSpan, blockId: b.id)
                }
                if let issue = spanIssue(b) { return issue }
                spansTotal += b.spans.count
                if spansTotal > ArticleLimits.spansMax { return ArticleIssue(reason: .badSpan, blockId: b.id) }
            }
            // 13. files
            if let img = b.image {
                pictures += 1
                if keys.contains(img.k) { return ArticleIssue(reason: .badFile, blockId: b.id) }
                keys.insert(img.k)
                if pictures > ArticleLimits.imgsMax { return ArticleIssue(reason: .tooManyImgs, blockId: b.id) }
            }
        }
        // 15. publish: a title and some words
        if mode == .publish {
            let t = checked.title.trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { return ArticleIssue(reason: .title) }
            if !blocks.contains(where: { $0.isText && ArticleUnicode.hasLetterOrDigit($0.text) }) {
                return ArticleIssue(reason: .empty)
            }
        }
        return nil
    }

    /// The scalars that count toward `art_chars_max` (1.7): title, summary and every text value of
    /// the blocks and cover (x, by, cap, cr, alt). Ids, file keys, blurhash, tint and URLs do not count.
    static func countedScalars(_ doc: ArticleDoc) -> Int {
        countedScalars(doc, blocksOverride: nil, coverOnly: false)
    }

    private static func countedScalars(_ doc: ArticleDoc, blocksOverride: [ArticleBlock]?, coverOnly: Bool) -> Int {
        var n = doc.title.unicodeScalars.count + doc.sum.unicodeScalars.count
        if let c = doc.cover {
            n += (c.cap?.unicodeScalars.count ?? 0) + (c.cr?.unicodeScalars.count ?? 0) + (c.alt?.unicodeScalars.count ?? 0)
        }
        if coverOnly { return n }
        for b in blocksOverride ?? doc.blocks { n += blockScalars(b) }
        return n
    }

    static func blockScalars(_ b: ArticleBlock) -> Int {
        var n = b.text.unicodeScalars.count
        switch b.kind {
        case .quote(let by): n += by?.unicodeScalars.count ?? 0
        case .image(let img):
            n += (img.cap?.unicodeScalars.count ?? 0) + (img.cr?.unicodeScalars.count ?? 0) + (img.alt?.unicodeScalars.count ?? 0)
        default: break
        }
        return n
    }

    private static func coverIssue(_ c: ArticleCover, cid: String?, aid: String?) -> ArticleIssue? {
        guard ArticleFiles.coverNumber(c.k, cid: cid, aid: aid) != nil else { return ArticleIssue(reason: .badFile, field: "cover") }
        guard (1...ArticleContract.maxImageSide).contains(c.w), (1...ArticleContract.maxImageSide).contains(c.h) else {
            return ArticleIssue(reason: .badDoc, field: "cover")
        }
        // The server requires cover.bh (a body picture's bh stays optional).
        guard let bh = c.bh, ArticleCoding.blurhash(bh) != nil else { return ArticleIssue(reason: .badDoc, field: "cover.bh") }
        if let t = c.tint, ArticleCoding.tint(t) == nil { return ArticleIssue(reason: .badDoc, field: "cover.tint") }
        for v in [c.fx, c.fy] { if let v, !(v.isFinite && v >= 0 && v <= 1) { return ArticleIssue(reason: .badDoc, field: "cover.f") } }
        if let issue = metaIssue(c.cap, max: ArticleContract.maxCaptionLength, blockId: nil, field: "cover.cap") { return issue }
        if let issue = metaIssue(c.cr, max: ArticleContract.maxCreditLength, blockId: nil, field: "cover.cr") { return issue }
        if let issue = metaIssue(c.alt, max: ArticleContract.maxAltLength, blockId: nil, field: "cover.alt") { return issue }
        return nil
    }

    private static func metaIssue(_ s: String?, max: Int, blockId: String?, field: String) -> ArticleIssue? {
        guard let s, !s.isEmpty else { return nil }
        if !ArticleHygiene.isCleanLine(s, strict: false) { return ArticleIssue(reason: .badText, blockId: blockId, field: field) }
        if s.unicodeScalars.count > max { return ArticleIssue(reason: .badBlock, blockId: blockId, field: field) }
        return nil
    }

    private static func blockIssue(_ b: ArticleBlock, cid: String?, aid: String?) -> ArticleIssue? {
        switch b.kind {
        case .image(let img):
            guard ArticleFiles.bodyPictureNumber(img.k, cid: cid, aid: aid) != nil else {
                return ArticleIssue(reason: .badFile, blockId: b.id)
            }
            guard (1...ArticleContract.maxImageSide).contains(img.w), (1...ArticleContract.maxImageSide).contains(img.h) else {
                return ArticleIssue(reason: .badBlock, blockId: b.id, field: "w")
            }
            if let bh = img.bh, ArticleCoding.blurhash(bh) == nil { return ArticleIssue(reason: .badBlock, blockId: b.id, field: "bh") }
            if let i = metaIssue(img.cap, max: ArticleContract.maxCaptionLength, blockId: b.id, field: "cap") { return i }
            if let i = metaIssue(img.cr, max: ArticleContract.maxCreditLength, blockId: b.id, field: "cr") { return i }
            if let i = metaIssue(img.alt, max: ArticleContract.maxAltLength, blockId: b.id, field: "alt") { return i }
            return nil
        case .divider:
            return nil
        case .unknown:
            return ArticleIssue(reason: .badBlock, blockId: b.id, field: "t")
        case .quote(let by):
            if let i = metaIssue(by, max: ArticleContract.maxByLength, blockId: b.id, field: "by") { return i }
        case .bullet(let level):
            if !(0...ArticleContract.maxListLevel).contains(level) { return ArticleIssue(reason: .badBlock, blockId: b.id, field: "lvl") }
        case .numbered(let level, let start):
            if !(0...ArticleContract.maxListLevel).contains(level) { return ArticleIssue(reason: .badBlock, blockId: b.id, field: "lvl") }
            if let start, !(1...ArticleContract.maxListStart).contains(start) {
                return ArticleIssue(reason: .badBlock, blockId: b.id, field: "n")
            }
        default:
            break
        }
        if !ArticleHygiene.isCleanBody(b.text, kind: b.kind) { return ArticleIssue(reason: .badText, blockId: b.id) }
        if let limit = b.textLimit, b.text.unicodeScalars.count > limit {
            return ArticleIssue(reason: .badBlock, blockId: b.id, field: "x")
        }
        return nil
    }

    private static func spanIssue(_ b: ArticleBlock) -> ArticleIssue? {
        let units = Array(b.text.utf16)
        var lastEnd: [ArticleSpan.Kind: Int] = [:]
        var links: [ArticleSpan] = []
        var codes: [ArticleSpan] = []
        for s in b.spans {
            guard s.start >= 0, s.len >= 1, s.end <= units.count,
                  !ArticleUnicode.splitsSurrogate(units, at: s.start),
                  !ArticleUnicode.splitsSurrogate(units, at: s.end) else {
                return ArticleIssue(reason: .badSpan, blockId: b.id)
            }
            if s.kind == .link {
                guard let url = s.url, ArticleLinks.isValid(url) else {
                    return ArticleIssue(reason: .badLink, blockId: b.id, host: s.url.flatMap(ArticleLinks.host(of:)))
                }
                if let prev = links.last, s.start < prev.end || (s.start == prev.end && s.url == prev.url) {
                    return ArticleIssue(reason: .badSpan, blockId: b.id)
                }
                links.append(s)
            } else {
                // Canonical spans never overlap or touch within one kind.
                if let e = lastEnd[s.kind], s.start <= e { return ArticleIssue(reason: .badSpan, blockId: b.id) }
                lastEnd[s.kind] = s.end
                if s.kind == .code { codes.append(s) }
            }
        }
        for c in codes {
            for l in links where c.start < l.end && l.start < c.end {
                return ArticleIssue(reason: .badSpan, blockId: b.id)
            }
        }
        return nil
    }
}

// MARK: - Text hygiene (1.6)

enum ArticleHygiene {
    private static let zwj: Unicode.Scalar = "\u{200D}"
    private static let lrm: Unicode.Scalar = "\u{200E}"
    private static let rlm: Unicode.Scalar = "\u{200F}"

    /// A refused scalar anywhere: C0 controls (except "\n" / "\t" where the caller allows them),
    /// DEL, LRO/RLO overrides, and the line/paragraph separators (U+2028/9 never go on the wire).
    static func isRefused(_ u: Unicode.Scalar, allowNewline: Bool, allowTab: Bool) -> Bool {
        let v = u.value
        if v == 0x0A { return !allowNewline }
        if v == 0x09 { return !allowTab }
        if v < 0x20 || v == 0x7F { return true }
        return v == 0x202D || v == 0x202E || v == 0x2028 || v == 0x2029
    }

    /// Body text of a block (1.3, 1.6): NFC, no refused scalars, "\n" only where the type takes it
    /// (at most 50 in `p`/`quote`), "\t" only in `code`, at most 10 format characters in a row.
    static func isCleanBody(_ s: String, kind: ArticleBlock.Kind) -> Bool {
        let allowNewline: Bool
        var maxBreaks: Int? = nil
        var allowTab = false
        switch kind {
        case .paragraph, .quote:
            allowNewline = true
            maxBreaks = ArticleContract.maxSoftBreaksPerBlock
        case .code:
            allowNewline = true
            allowTab = true
        default:
            allowNewline = false
        }
        var breaks = 0
        var formatRun = 0
        for u in s.unicodeScalars {
            if isRefused(u, allowNewline: allowNewline, allowTab: allowTab) { return false }
            if u.value == 0x0A { breaks += 1 }
            if u.properties.generalCategory == .format {
                formatRun += 1
                if formatRun > ArticleContract.maxFormatCharsInARow { return false }
            } else {
                formatRun = 0
            }
        }
        if let maxBreaks, breaks > maxBreaks { return false }
        return ArticleNFC.isNFC(s)
    }

    /// One line (title, summary when `strict`; captions, credits, alt text, quote source otherwise).
    /// Strict lines also take no bidi controls except one LRM/RLM at either end, ZWJ only between two
    /// ordinary characters, and no other zero-width character (1.6, R36).
    static func isCleanLine(_ s: String, strict: Bool) -> Bool {
        let scalars = Array(s.unicodeScalars)
        var formatRun = 0
        for (i, u) in scalars.enumerated() {
            if isRefused(u, allowNewline: false, allowTab: false) { return false }
            let isFormat = u.properties.generalCategory == .format
            if isFormat {
                formatRun += 1
                if formatRun > ArticleContract.maxFormatCharsInARow { return false }
            } else {
                formatRun = 0
            }
            guard strict, isFormat else { continue }
            if u == zwj {
                guard i > 0, i < scalars.count - 1,
                      scalars[i - 1].properties.generalCategory != .format,
                      scalars[i + 1].properties.generalCategory != .format else { return false }
            } else if u == lrm || u == rlm {
                guard i == 0 || i == scalars.count - 1 else { return false }
            } else {
                return false
            }
        }
        return ArticleNFC.isNFC(s)
    }

    /// Paste and typing clean-up (4.3.9): drops the scalars the server refuses (keeping "\n"/"\t" as
    /// the caller allows). Never used on text already in a block (the server never fixes silently).
    static func stripRefused(_ s: String, allowNewline: Bool, allowTab: Bool) -> String {
        guard s.unicodeScalars.contains(where: { isRefused($0, allowNewline: allowNewline, allowTab: allowTab) }) else { return s }
        return String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !isRefused($0, allowNewline: allowNewline, allowTab: allowTab)
        }))
    }
}
