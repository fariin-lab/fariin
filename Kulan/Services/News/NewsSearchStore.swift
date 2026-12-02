import Foundation
import Observation

/// Search text maths shared by the server rule (SPEC 7.6) and the local match over Added: lower case,
/// accents stripped, split on anything that is not a letter or digit; a post matches when every
/// token is the start of a word of its text or its channel's title. Pure (tested).
enum NewsSearch {
    static let snippetLead = 24

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil).lowercased()
    }

    static func isWordChar(_ c: Character) -> Bool { c.isLetter || c.isNumber }

    /// The words of `s`, folded.
    static func words(_ s: String) -> [String] {
        fold(s).split(whereSeparator: { !isWordChar($0) }).map(String.init)
    }

    /// The query's tokens; none = no search.
    static func tokens(_ query: String) -> [String] { words(query) }

    static func matches(_ post: NewsPost, tokens: [String]) -> Bool {
        guard !tokens.isEmpty else { return false }
        let w = words(post.text.isEmpty ? post.summary : post.text) + words(post.channel.title)
        return tokens.allSatisfy { t in w.contains { $0.hasPrefix(t) } }
    }

    /// Added's rows matching `tokens`, newest first.
    static func local(_ posts: [NewsPost], tokens: [String]) -> [NewsPost] {
        guard !tokens.isEmpty else { return [] }
        return posts.filter { matches($0, tokens: tokens) }.sorted { $1.pos < $0.pos }
    }

    /// Server rows first in their order, then local rows not already there, newest first.
    static func merge(server: [NewsPost], local: [NewsPost], limit: Int = 80) -> [NewsPost] {
        var seen = Set<String>()
        var out: [NewsPost] = []
        for p in server {
            if seen.insert(p.pk).inserted { out.append(p) }
        }
        for p in local.sorted(by: { $1.pos < $0.pos }) {
            if seen.insert(p.pk).inserted { out.append(p) }
        }
        return Array(out.prefix(limit))
    }

    /// The parts of `text` that match a token (the start of a word, as long as the token).
    static func highlights(in text: String, tokens: [String]) -> [Range<String.Index>] {
        guard !tokens.isEmpty else { return [] }
        var out: [Range<String.Index>] = []
        var i = text.startIndex
        while i < text.endIndex {
            guard isWordChar(text[i]) else {
                i = text.index(after: i)
                continue
            }
            var j = i
            while j < text.endIndex, isWordChar(text[j]) { j = text.index(after: j) }
            let word = fold(String(text[i..<j]))
            if let tok = tokens.filter({ word.hasPrefix($0) }).max(by: { $0.count < $1.count }) {
                let end = text.index(i, offsetBy: tok.count, limitedBy: j) ?? j
                out.append(i..<end)
            }
            i = j
        }
        return out
    }

    /// The text a search row shows and the ranges (UTF-16, in that text) to draw in the accent colour.
    /// When the first match is more than 24 characters in, the text starts at that match's word,
    /// with "..." before it.
    static func snippet(_ text: String, tokens: [String]) -> (text: String, ranges: [NSRange]) {
        let hl = highlights(in: text, tokens: tokens)
        guard let first = hl.first else { return (text, []) }
        var start = text.startIndex
        var prefix = ""
        if text.distance(from: text.startIndex, to: first.lowerBound) > snippetLead {
            start = first.lowerBound
            prefix = "\u{2026}"
        }
        let shown = prefix + String(text[start...])
        let base = (prefix as NSString).length
        var ranges: [NSRange] = []
        for r in hl where r.lowerBound >= start {
            let loc = base + text.utf16.distance(from: start, to: r.lowerBound)
            let len = text.utf16.distance(from: r.lowerBound, to: r.upperBound)
            if len > 0 { ranges.append(NSRange(location: loc, length: len)) }
        }
        return (shown, ranges)
    }
}

/// Post search in news mode (newsfeed SPEC 7.6, 8.10): 0.3 s after the last change, the server's
/// matches (`newsForYou` with `query`, at most 50) merged with a local match over Added's rows.
/// Local matches show at once; a newer query drops an older answer.
@MainActor @Observable final class NewsSearchStore {
    static let shared = NewsSearchStore()
    static let delay: Double = 0.3

    /// Searches 0.3 s after the last change.
    var query: String = "" {
        didSet {
            guard query != oldValue else { return }
            schedule()
        }
    }
    var results: [NewsPost] = []
    var isLoading = false
    /// The server part failed (the local part is still shown).
    var failed = false

    /// The query's tokens (for highlighting rows).
    var tokens: [String] { NewsSearch.tokens(query) }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    /// Ends the search: reads stop, results go.
    func clear() {
        generation += 1
        task?.cancel()
        task = nil
        if !query.isEmpty { query = "" }
        results = []
        isLoading = false
        failed = false
    }

    func reset() { clear() }

    private func schedule() {
        generation += 1
        let gen = generation
        task?.cancel()
        task = nil
        failed = false
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let toks = NewsSearch.tokens(q)
        guard NewsFeature.isOn, !toks.isEmpty else {
            results = []
            isLoading = false
            return
        }
        let local = NewsSearch.local(NewsAddedStore.shared.entries, tokens: toks)
        results = local
        isLoading = true
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(NewsSearchStore.delay * 1_000_000_000))
            guard !Task.isCancelled, let self, self.generation == gen else { return }
            var server: [NewsPost]? = nil
            do {
                server = try await NewsAPI.forYou(refresh: false, restore: false, query: q, limit: 50).posts
            } catch {}
            guard !Task.isCancelled, self.generation == gen else { return }
            let hidden = NewsForYouStore.shared.hiddenChannels
            let hiddenPosts = NewsForYouStore.shared.hiddenPostKeys
            let fromServer = (server ?? []).filter {
                !hidden.contains($0.channel.cid) && !hiddenPosts.contains($0.pk)
            }
            let localNow = NewsSearch.local(NewsAddedStore.shared.entries, tokens: toks)
            self.results = NewsSearch.merge(server: fromServer, local: localNow)
            self.failed = server == nil
            self.isLoading = false
            self.task = nil
        }
    }
}
