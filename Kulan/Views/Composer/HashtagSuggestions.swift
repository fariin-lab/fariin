import SwiftUI
import FirebaseAuth

// HASHTAG SUGGESTIONS IN THE COMPOSER (owner 2026-11-29: typing "#f" lists the tags I used before,
// #fanproj, #f2f2f2, #fan, most recent first; a tap puts the whole tag in with a space after it).
//
// The list is LOCAL ONLY: every text or caption this phone sends files its tags here (per signed-in
// account, at most `cap`, the newest first). Nothing goes to the server. '$' works as '#' (the tag
// search reads "$word" as "#word"), so a "$f" being typed is offered the same tags, as far as they
// can be a $tag at all (1 to 8 ASCII letters, `BubbleText`'s cashtag rule).

enum RecentTags {
    /// How many tags are kept.
    static let cap = 50
    /// How many rows the card offers at most.
    static let maxShown = 20

    @MainActor private static var cache: [String]?
    @MainActor private static var cacheKey = ""

    private static var key: String {
        "recentTags.v1." + (Auth.auth().currentUser?.uid ?? "anon")
    }

    /// Every account's list and the in-memory copy, for the sign-out wipe (`SessionWipe`). The list
    /// is the words this account tagged, so it does not outlive the account on this phone.
    @MainActor static func clearAll() {
        let d = UserDefaults.standard
        for k in d.dictionaryRepresentation().keys where k.hasPrefix("recentTags.v1.") { d.removeObject(forKey: k) }
        cache = nil
        cacheKey = ""
    }

    /// The tag bodies (no '#' or '$'), as last written, the newest first.
    @MainActor static var all: [String] {
        let k = key
        if let c = cache, cacheKey == k { return c }
        let list = (UserDefaults.standard.array(forKey: k) as? [String]) ?? []
        cache = list
        cacheKey = k
        return list
    }

    private static func canon(_ body: String) -> String {
        body.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// Files the tags in a sent text: each moves to the front, written as it was typed this time.
    @MainActor static func record(from text: String) {
        guard text.contains("#") || text.contains("$") else { return }
        let ns = text as NSString
        let found = BubbleText.tagRanges(in: text)
            .sorted { $0.location < $1.location }
            .map { ns.substring(with: $0) }
            .map { String($0.dropFirst()) }
            .filter { !$0.isEmpty && $0.count <= 64 }
        guard !found.isEmpty else { return }
        var list = all
        // The first tag in the message ends up first, the way it was typed.
        for body in found.reversed() {
            let c = canon(body)
            list.removeAll { canon($0) == c }
            list.insert(body, at: 0)
        }
        if list.count > cap { list = Array(list.prefix(cap)) }
        cache = list
        cacheKey = key
        UserDefaults.standard.set(list, forKey: cacheKey)
    }

    /// Off the main actor (the send paths): hops over to file the tags.
    static func recordSoon(_ text: String) {
        guard text.contains("#") || text.contains("$") else { return }
        Task { @MainActor in record(from: text) }
    }

    /// A body that can follow '$' (1 to 8 ASCII letters).
    private static func cashtagOK(_ body: String) -> Bool {
        (1...8).contains(body.count) && body.allSatisfy { $0.isASCII && $0.isLetter }
    }

    /// The tags for `token` ("#f", "$fa", or a bare "#"), the newest first, as full tags with the
    /// token's own sigil.
    @MainActor static func matches(_ token: String) -> [String] {
        guard let sigil = token.first else { return [] }
        let want = canon(String(token.dropFirst()))
        var out: [String] = []
        for body in all where canon(body).hasPrefix(want) {
            if sigil == "$" && !cashtagOK(body) { continue }
            out.append(String(sigil) + body)
            if out.count >= maxShown { break }
        }
        return out
    }

    // The tag being typed right before the caret: '#' then letters, digits or '_' (or nothing yet),
    // or '$' then at least one ASCII letter; not glued to a word before it ("a#b" is no tag).
    // Anchored with \z, not $: '$' also matches before a trailing newline, so "#fo\n" still read
    // as the token and the replace then ate the newline.
    private static let hashRegex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{M}\\p{N}_#$])#[\\p{L}\\p{M}\\p{N}_]*\\z")
    private static let cashRegex = try? NSRegularExpression(
        pattern: "(?<![\\p{L}\\p{M}\\p{N}_#$])\\$[A-Za-z]{1,8}\\z")

    /// The token ("#fa", "$f", "#") ending at the end of `head`, or nil.
    static func token(in head: String) -> String? {
        guard head.contains("#") || head.contains("$") else { return nil }
        let ns = head as NSString
        let whole = NSRange(location: 0, length: ns.length)
        for re in [hashRegex, cashRegex] {
            if let re, let m = re.firstMatch(in: head, range: whole) { return ns.substring(with: m.range) }
        }
        return nil
    }

    /// `head` with the token at its end replaced by `tag`, and a space unless `tail` starts with one.
    static func replacingToken(in head: String, tail: String, with tag: String) -> String? {
        guard let t = token(in: head) else { return nil }
        let keep = String(head.dropLast(t.count))
        return keep + tag + (tail.first?.isWhitespace == true ? "" : " ")
    }
}

/// The card over the composer: one row per tag, a round accent "#" (or "$") and the tag. The same
/// glass card, row height and four-row window as the @mention picker.
struct HashtagSuggestionCard: View {
    let tags: [String]
    let onPick: (String) -> Void
    @Environment(\.colorScheme) private var scheme

    static let rowHeight: CGFloat = 52

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(tags, id: \.self) { tag in
                    Button { onPick(tag) } label: {
                        HStack(spacing: 12) {
                            Text(String(tag.prefix(1)))
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(Theme.onAccent(dark))
                                .frame(width: 36, height: 36)
                                .background(Theme.accent(dark), in: Circle())
                            Text(tag)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: Self.rowHeight)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tag)
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollIndicators(.hidden)
        .frame(height: CGFloat(min(tags.count, 4)) * Self.rowHeight)
        .clipShape(shape)
        .liquidGlass(shape)
        .animation(.easeOut(duration: 0.18), value: tags)
    }
}
