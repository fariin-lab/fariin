import UIKit
import FirebaseFirestore

// THE READER'S OWN LAYER ON TOP OF THE SHARED BLOCK LAYOUT (SPEC.md 11.1), plus the post state the
// reader watches. Everything in `ArticleReaderLayout` is pure and thread-safe: it runs off the main
// thread with the body, the column width and an immutable `ArticleTheme`, like `ArticleLayout`.
//
// What it adds to `ArticleLayout.layoutBody`:
//   • the LEAD paragraph: the first block, when it is a paragraph, is drawn 20/28 with its first
//     sentence (or first six words when that sentence is longer) semibold in the text colour and the
//     rest of the paragraph in the secondary colour;
//   • `.textItemTag` on every link run, so the text view hands taps and long-presses on links to the
//     reader (the runs carry `.fariinLink`, never `.link`, so the system never opens them itself).

/// The card post as the reader watches it (one listener on `messages/{aid}` while the reader is open).
struct ArticlePostState: Equatable {
    var exists = true
    var deleted = false
    var removedByFariin = false
    var card: ArticleCard?
    var authorId = ""
    var createdAt: Date?
    var reactionCounts: [String: Int] = [:]
    var replyCount = 0
    /// The post's own replies switch; nil = the channel's default.
    var repliesOff: Bool?
    var postSeq: Int?
    var edited = false
    var imageUrl: String?
    var blurhash: String?

    init() {}

    init(data: [String: Any]) {
        deleted = data["deleted"] as? Bool ?? false
        // Removed by Fariin's moderators (V-16): the server writes `deletedBy: "fariin"`.
        removedByFariin = deleted && (data["deletedBy"] as? String) == "fariin"
        if !deleted, let raw = data["article"] as? [String: Any] { card = ArticleCard(map: raw) }
        authorId = data["authorId"] as? String ?? ""
        createdAt = ArticleTime.date(data["createdAt"])
        reactionCounts = ((data["reactionCounts"] as? [String: Any]) ?? [:])
            .compactMapValues { SafeNum.count($0) }.filter { $0.value > 0 }
        replyCount = SafeNum.count(data["replyCount"]) ?? 0
        repliesOff = data["repliesOff"] as? Bool
        postSeq = SafeNum.count(data["postSeq"]).flatMap { $0 > 0 ? $0 : nil }
        edited = data["edited"] as? Bool ?? false
        if let img = data["imageUrl"] as? String, !img.isEmpty { imageUrl = img }
        blurhash = ArticleCoding.blurhash(data["blurhash"])
    }

    init(message m: Message) {
        deleted = m.deleted
        removedByFariin = m.deleted && m.deletedBy == "fariin"
        card = m.deleted ? nil : m.article
        authorId = m.authorId
        createdAt = m.createdAt
        reactionCounts = m.reactionCounts
        replyCount = m.replyCount
        // true / false as the post set it, nil when it follows the channel.
        let whenOn = m.repliesOff(channelDefault: true)
        let whenOff = m.repliesOff(channelDefault: false)
        repliesOff = whenOn == whenOff ? whenOn : nil
        postSeq = m.postSeq
        edited = m.edited
        if let img = m.imageUrl, !img.isEmpty { imageUrl = img }
        blurhash = ArticleCoding.blurhash(m.blurhash)
    }
}

enum ArticleReaderLayout {
    /// Lays out `doc` (or its first `prefix` blocks, for the first screen) for the reader.
    static func build(_ doc: ArticleDoc, prefix: Int?, column: CGFloat, page: CGFloat, theme: ArticleTheme,
                      scale: CGFloat) -> [ArticleLaidBlock] {
        let blocks = prefix.map { Array(doc.blocks.prefix($0)) } ?? doc.blocks
        let dir = doc.dir ?? ArticleCodec.direction(of: doc)
        var laid = ArticleLayout.layoutBody(blocks, column: column, page: page, theme: theme,
                                            displayScale: scale, direction: dir)
        for i in laid.indices {
            var L = laid[i].layout
            if i == 0, isLead(laid[i].block) {
                let t = leadText(laid[i].block, theme: theme)
                let h = ArticleLayout.textHeight(t, width: column)
                L.text = t
                L.textFrame = CGRect(x: 0, y: 0, width: column, height: h)
                L.height = ceil(h)
            }
            if let t = L.text { L.text = tagLinks(t) }
            laid[i] = ArticleLaidBlock(block: laid[i].block, layout: L, gapAbove: laid[i].gapAbove, collapsed: laid[i].collapsed)
        }
        return laid
    }

    static func isLead(_ b: ArticleBlock) -> Bool {
        guard case .paragraph = b.kind else { return false }
        return !b.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The lead paragraph: 20/28, first sentence semibold in the text colour, the rest secondary.
    static func leadText(_ block: ArticleBlock, theme: ArticleTheme) -> NSAttributedString {
        let styler = ArticleStyler(theme: theme, mode: .reader)
        let out = NSMutableAttributedString(attributedString: ArticleText.attributed(block, styling: styler))
        let full = NSRange(location: 0, length: out.length)
        guard full.length > 0 else { return out }
        let ratio: CGFloat = 20.0 / 17.0
        let line = (28 * theme.scale).rounded()
        out.enumerateAttribute(.font, in: full) { v, r, _ in
            guard let f = v as? UIFont else { return }
            out.addAttribute(.font, value: f.withSize((f.pointSize * ratio * 2).rounded() / 2), range: r)
        }
        out.enumerateAttribute(.paragraphStyle, in: full) { v, r, _ in
            let p = ((v as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
            p.minimumLineHeight = line
            p.maximumLineHeight = line
            out.addAttribute(.paragraphStyle, value: p, range: r)
        }
        // Links keep their own colour; the rest of the paragraph goes secondary.
        out.enumerateAttribute(.fariinLink, in: full) { v, r, _ in
            if v == nil { out.addAttribute(.foregroundColor, value: theme.palette.secondary, range: r) }
        }
        let leadEnd = leadLength(out.string)
        if leadEnd > 0 {
            let lr = NSRange(location: 0, length: min(leadEnd, out.length))
            out.enumerateAttribute(.font, in: lr) { v, r, _ in
                guard let f = v as? UIFont, !f.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) else { return }
                out.addAttribute(.font, value: ArticleFonts.bold(f), range: r)
            }
            out.enumerateAttribute(.fariinLink, in: lr) { v, r, _ in
                if v == nil { out.addAttribute(.foregroundColor, value: theme.palette.text, range: r) }
            }
        }
        return out
    }

    /// UTF-16 length of the lead: the first sentence, or its first six words when it is longer.
    static func leadLength(_ s: String) -> Int {
        let ns = s as NSString
        let all = NSRange(location: 0, length: ns.length)
        guard all.length > 0 else { return 0 }
        var sentenceEnd = ns.length
        ns.enumerateSubstrings(in: all, options: [.bySentences, .substringNotRequired]) { _, r, _, stop in
            sentenceEnd = NSMaxRange(r)
            stop.pointee = true
        }
        var words = 0
        var sixthEnd = 0
        var longer = false
        ns.enumerateSubstrings(in: NSRange(location: 0, length: sentenceEnd), options: [.byWords, .substringNotRequired]) { _, r, _, stop in
            words += 1
            if words == 6 { sixthEnd = NSMaxRange(r) }
            if words == 7 {
                longer = true
                stop.pointee = true
            }
        }
        var end = longer ? sixthEnd : sentenceEnd
        // No trailing spaces or soft breaks in the bold part.
        while end > 0, let u = UnicodeScalar(ns.character(at: end - 1)),
              CharacterSet.whitespacesAndNewlines.contains(u) || u == "\u{2028}" {
            end -= 1
        }
        return end
    }

    /// Marks every link run as a text item, so the text view reports taps and long-presses on it.
    static func tagLinks(_ t: NSAttributedString) -> NSAttributedString {
        let full = NSRange(location: 0, length: t.length)
        var has = false
        t.enumerateAttribute(.fariinLink, in: full) { v, _, stop in
            if v != nil {
                has = true
                stop.pointee = true
            }
        }
        guard has else { return t }
        let m = NSMutableAttributedString(attributedString: t)
        t.enumerateAttribute(.fariinLink, in: full) { v, r, _ in
            if let url = v as? String { m.addAttribute(.textItemTag, value: url, range: r) }
        }
        return m
    }

    /// Words in each block (text and captions), for "4 min left".
    static func words(_ blocks: [ArticleBlock]) -> [Int] {
        blocks.map { b in
            if let img = b.image { return ArticleUnicode.wordCount(img.cap ?? "") }
            return b.isText ? ArticleUnicode.wordCount(b.text) : 0
        }
    }
}

// THE QUOTED PART (SPEC.md 11.7, quote flow step 12). A quote of an article opens the reader at the
// quoted sentence. The quote carries no block id or offset (the contract is unchanged), so the
// sentence is found again in the laid text: the whole quote first, then each of its lines (a quote
// message can hold the sentence and the sender's own words), longest first. A piece shorter than
// 12 characters is never searched alone, so a short "ok" of the sender's never lands anywhere.
enum ArticleQuoteFinder {
    static let minimumLength = 12

    /// The pieces of a quote to look for, longest first, without the quote marks around them.
    static func candidates(_ raw: String) -> [String] {
        let marks = CharacterSet(charactersIn: "\"'\u{201C}\u{201D}\u{2018}\u{2019}\u{00AB}\u{00BB}\u{201E}")
        let trim = CharacterSet.whitespacesAndNewlines.union(marks)
        let whole = raw.replacingOccurrences(of: "\u{2028}", with: "\n").trimmingCharacters(in: trim)
        var out: [String] = []
        if (whole as NSString).length >= minimumLength { out.append(whole) }
        let lines = whole.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: trim) }
            .filter { ($0 as NSString).length >= minimumLength }
            .sorted { ($0 as NSString).length > ($1 as NSString).length }
        for l in lines where !out.contains(l) { out.append(l) }
        return out
    }

    /// The first block holding the quote and its UTF-16 range there; nil when it is nowhere.
    /// `texts` are the laid blocks' strings, in order.
    static func find(_ quote: String, in texts: [String]) -> (index: Int, range: NSRange)? {
        let pieces = candidates(quote)
        guard !pieces.isEmpty else { return nil }
        // A soft break is one UTF-16 unit either way, so the ranges stay those of the laid text.
        let hay = texts.map { $0.replacingOccurrences(of: "\u{2028}", with: "\n") as NSString }
        for piece in pieces {
            for (i, t) in hay.enumerated() where t.length > 0 {
                let r = t.range(of: piece, options: [.caseInsensitive, .diacriticInsensitive])
                if r.location != NSNotFound, r.length > 0 { return (i, r) }
            }
        }
        return nil
    }
}
