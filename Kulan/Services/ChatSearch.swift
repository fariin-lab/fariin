import Foundation

// In-conversation search engine — the standard search pipeline semantics (an FTS5 unicode61 tokenizer +
// prefix-match AND queries), reimplemented as our own code over Fariin's in-memory decrypted corpus.
// E2EE means the server can never search messages; the only possible index is client-side, built from
// text we've already decrypted, and never persisted as plaintext.
// TODO(groups v2, 2026-10-19): groups that switched off end-to-end encryption (`e2ee == false`) store
// new messages as plain text on the server, so their search could later run server-side over the whole
// history. Not built; group search is still this local one, over what this phone has loaded.
//
// Semantics replicated exactly:
//  • Normalization: NFC compose, case-fold, diacritic-fold (café ≡ cafe), width-fold (CJK), then strip
//    punctuation/symbols/control chars and collapse whitespace. (The reference implementation strips punctuation in
//    normalization and lets SQLite's unicode61 tokenizer do the case/diacritic folding — with no SQLite
//    we do both in code.)
//  • Query building: terms = words (with digits split out, so "abc123" → "abc") + a digits-only term
//    ("abc123" → "123", so numeric search works), deduped.
//  • Matching: EVERY query term must PREFIX-match at least one message token ("hel" matches "hello");
//    terms are ANDed. No OR, no phrase operators — the standard behavior.
enum ChatSearch {
    /// Fold + strip a string down to searchable form (applied identically to messages and queries).
    static func normalize(_ text: String) -> String {
        let folded = text.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        var out = String()
        out.reserveCapacity(folded.count)
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
            } else {
                out.append(" ")   // punctuation/symbols/controls → separators (stripped out)
            }
        }
        return out
    }

    /// ⛔ THE REFERENCE APP'S NAME MATCH — owner, 2026-10-04. Their local people search tokenises the
    /// name and the query into words (case and accents folded) and keeps a peer only when EVERY query
    /// word is the START of some name word, in any order: "abd" and "abdi ad" find "Adnan Abdi",
    /// "bdi" does not. (Was: the whole query anywhere inside the name.)
    static func namePrefixMatch(query: String, name: String) -> Bool {
        let q = normalize(query).split(separator: " ")
        guard !q.isEmpty else { return symbolOnlyMatch(query: query, names: [name]) }
        let words = normalize(name).split(separator: " ")
        return q.allSatisfy { part in words.contains { $0.hasPrefix(part) } }
    }

    /// ⛔ THE SEARCH PAGE'S PEER MATCH (2026-12-01, the reference app's local search): the same
    /// every-word-starts-a-word rule as `namePrefixMatch`, over ALL the words a peer answers to:
    /// its shown name, its own profile name, its @username, a group's public @name. A leading "@"
    /// is dropped with the rest of the punctuation. A name in another script also answers to its
    /// Latin spelling ("Абди" to "abdi"), and so does a query typed in another script, so either
    /// way round finds it.
    static func peerMatch(query: String, names: [String]) -> Bool {
        let plain = normalize(query).split(separator: " ").map(String.init)
        guard !plain.isEmpty else { return symbolOnlyMatch(query: query, names: names) }
        var words: [String] = []
        for n in names where !n.isEmpty {
            words.append(contentsOf: nameWords(n))
        }
        guard !words.isEmpty else { return false }
        func all(_ q: [String]) -> Bool { q.allSatisfy { part in words.contains { $0.hasPrefix(part) } } }
        if all(plain) { return true }
        guard let latinQuery = latin(query) else { return false }
        let q2 = normalize(latinQuery).split(separator: " ").map(String.init)
        return !q2.isEmpty && all(q2)
    }

    /// A query with no letters or digits at all: "@", "🔥", "_", "." or "-". It folds down to no
    /// words, and "no words" used to mean "everything matches", so a bare "@" (how a username
    /// search starts) listed every chat and contact. A blank query still matches everything (the
    /// callers treat an empty field as "no search"); any other symbol-only query keeps a name only
    /// when the name holds those exact symbols, so "🔥" still finds "🔥 squad".
    private static func symbolOnlyMatch(query: String, names: [String]) -> Bool {
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return true }
        return names.contains { n in
            !n.isEmpty && n.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
        }
    }

    /// The @name in a pasted fariin.com/<name> link ("https://fariin.com/abdi", "fariin.com/abdi/"),
    /// or nil when the query is not one. The search then looks up that name instead of the link's
    /// text (2026-12-01: the reference app opens a pasted link's chat from its search).
    static func linkName(_ query: String) -> String? {
        var s = query.trimmingCharacters(in: .whitespaces).lowercased()
        for p in ["https://", "http://"] where s.hasPrefix(p) { s.removeFirst(p.count) }
        if s.hasPrefix("www.") { s.removeFirst(4) }
        guard s.hasPrefix("fariin.com/") else { return nil }
        s.removeFirst("fariin.com/".count)
        if s.hasSuffix("/") { s.removeLast() }
        guard !s.isEmpty, s.count <= 32, s.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil else { return nil }
        return s
    }

    /// A name's searchable words (its own, then its Latin spelling's), kept per name: the chat list's
    /// search folds every chat's three names on every keystroke and every pass of the search page,
    /// which with 2000 chats is thousands of folds each time.
    private static let wordsLock = NSLock()
    nonisolated(unsafe) private static var wordsMemo: [String: [String]] = [:]

    private static func nameWords(_ name: String) -> [String] {
        wordsLock.lock()
        if let hit = wordsMemo[name] { wordsLock.unlock(); return hit }
        wordsLock.unlock()
        var out = normalize(name).split(separator: " ").map(String.init)
        if let latin = latin(name) {
            out.append(contentsOf: normalize(latin).split(separator: " ").map(String.init))
        }
        wordsLock.lock()
        if wordsMemo.count > 8000 { wordsMemo.removeAll() }
        wordsMemo[name] = out
        wordsLock.unlock()
        return out
    }

    /// The Latin spelling of text written in another script, or nil when it is Latin already.
    /// Kept per string: the chat list's search asks for the same names on every keystroke.
    private static let latinLock = NSLock()
    nonisolated(unsafe) private static var latinMemo: [String: String] = [:]

    static func latin(_ text: String) -> String? {
        // Latin, its accents and extensions end at U+024F; nothing past that, nothing to do.
        guard text.unicodeScalars.contains(where: { $0.value > 0x24F && CharacterSet.letters.contains($0) }) else {
            return nil
        }
        latinLock.lock()
        if let hit = latinMemo[text] { latinLock.unlock(); return hit }
        latinLock.unlock()
        let out = text.applyingTransform(.toLatin, reverse: false)?
            .applyingTransform(.stripDiacritics, reverse: false) ?? text
        latinLock.lock()
        if latinMemo.count > 4000 { latinMemo.removeAll() }
        latinMemo[text] = out
        latinLock.unlock()
        return out
    }

    /// A message's searchable tokens (compute ONCE per message when the corpus is built, not per keystroke).
    /// Each word is indexed whole AND split into its letter/digit runs, the same way `queryTerms` splits
    /// the query, so a word like "abc123" is indexed as "abc123", "abc" and "123" — matching a query for
    /// any of the three, including a digits-only query that isn't at the start of the word.
    static func tokens(_ text: String) -> [String] {
        var out: [String] = []
        // A number written in pieces ("061 234 5678", "061-234-5678") is also indexed joined, from
        // every piece onward ("0612345678", "2345678"), because a digits-only query is ONE joined
        // term (`queryTerms`): "234 5678" looks for "2345678". Capped so a long list of numbers
        // does not grow the index without end.
        var numberRun: [String] = []
        func flushNumberRun() {
            if numberRun.count > 1 {
                for start in 0..<(numberRun.count - 1) {
                    let joined = numberRun[start..<min(numberRun.count, start + 6)].joined()
                    if joined.count <= 32 { out.append(joined) }
                }
            }
            numberRun.removeAll()
        }
        for word in normalize(text).split(separator: " ") {
            let whole = String(word)
            out.append(whole)
            if whole.allSatisfy({ $0.isNumber }) {
                numberRun.append(whole)
            } else {
                flushNumberRun()
            }
            var runs: [String] = []
            var current = ""
            var currentIsDigit: Bool?
            for ch in whole {
                let isDigit = ch.isNumber
                if currentIsDigit == isDigit {
                    current.append(ch)
                } else {
                    if !current.isEmpty { runs.append(current) }
                    current = String(ch)
                    currentIsDigit = isDigit
                }
            }
            if !current.isEmpty { runs.append(current) }
            if runs.count > 1 { out.append(contentsOf: runs) }
        }
        flushNumberRun()
        return out
    }

    /// Query terms (the standard query builder): words with digits split out + a digits-only term, deduped.
    static func queryTerms(_ query: String) -> [String] {
        let norm = normalize(query)
        guard !norm.isEmpty else { return [] }
        var terms = Set<String>()
        let wordsOnly = String(norm.map { $0.isNumber ? " " : $0 })
        let words = wordsOnly.split(separator: " ").filter { !$0.isEmpty }
        for t in words { terms.insert(String(t)) }
        // Numbers alone ("555 123") stay one term, a number typed in pieces. Numbers between words
        // ("room 5 floor 2") are each their own term: joined, "52" matched nothing (audit 04 F6).
        if words.isEmpty {
            let digits = norm.filter { $0.isNumber }
            if !digits.isEmpty { terms.insert(String(digits)) }
        } else {
            let runs = String(norm.map { $0.isNumber ? $0 : " " }).split(separator: " ")
            for r in runs where !r.isEmpty { terms.insert(String(r)) }
        }
        return Array(terms)
    }

    /// AND-of-prefix-matches: every term must prefix-match at least one token.
    static func matches(tokens: [String], terms: [String]) -> Bool {
        guard !terms.isEmpty else { return false }
        return terms.allSatisfy { term in tokens.contains { $0.hasPrefix(term) } }
    }

    /// 2026-09-24 decision D2: where to highlight a query inside `text`, from the SAME terms `matches`
    /// uses. The bubbles used to look for the whole query as one literal string, so "hel wor" found
    /// "Hello World" and highlighted nothing. Each term is found case/diacritic/width-insensitively
    /// at the start of a word, which is exactly where the prefix matcher counts it.
    static func highlightRanges(in text: String, query: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var terms = queryTerms(query)
        // A number typed in pieces ("234 5678") is one joined term that is never in the text as
        // written; highlight its pieces instead.
        let norm = normalize(query)
        if !norm.contains(where: { $0.isLetter }) {
            let pieces = norm.split(separator: " ").map(String.init)
            if pieces.count > 1 { terms.append(contentsOf: pieces) }
        }
        for term in terms {
            var from = text.startIndex
            while from < text.endIndex,
                  let r = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                                     range: from..<text.endIndex), !r.isEmpty {
                let before = r.lowerBound == text.startIndex ? nil : text[text.index(before: r.lowerBound)]
                if before.map({ !($0.isLetter || $0.isNumber) }) ?? true { out.append(r) }
                from = r.upperBound
            }
        }
        return out
    }
}
