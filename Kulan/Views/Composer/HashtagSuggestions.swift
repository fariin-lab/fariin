import SwiftUI
import FirebaseAuth
import Observation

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
        // Read so a view that listed the tags draws again once the first-run seed lands.
        _ = RecentTagsRevision.shared.n
        let k = key
        seedIfNeeded(k)
        if let c = cache, cacheKey == k { return c }
        let list = (UserDefaults.standard.array(forKey: k) as? [String]) ?? []
        cache = list
        cacheKey = k
        return list
    }

    private static func canon(_ body: String) -> String {
        body.precomposedStringWithCanonicalMapping.lowercased()
    }

    /// The tag bodies in `text`, in the order they were typed.
    private static func bodies(in text: String) -> [String] {
        guard text.contains("#") || text.contains("$") else { return [] }
        let ns = text as NSString
        return BubbleText.tagRanges(in: text)
            .sorted { $0.location < $1.location }
            .map { ns.substring(with: $0) }
            .map { String($0.dropFirst()) }
            .filter { !$0.isEmpty && $0.count <= 64 }
    }

    // MARK: First run: the tags I already used

    /// How many stored rows the one-off seed looks at (newest first).
    private static let seedRowLimit = 3000
    @MainActor private static var seeding: Set<String> = []

    /// Once per account on this phone (owner 2026-11-29: "#f" must list #fanproj, #f2f2f2, #fan,
    /// tags sent before this build): reads MY OWN messages already stored on this phone (the same
    /// local file the tag sheet's My Chats tab reads), newest first, and files their tags after the
    /// ones recorded since. Nothing leaves the phone. The flag goes with `clearAll` at sign-out.
    @MainActor private static func seedIfNeeded(_ k: String) {
        guard let uid = Auth.auth().currentUser?.uid, !uid.isEmpty else { return }
        let flag = k + ".seeded"
        guard !seeding.contains(uid), !UserDefaults.standard.bool(forKey: flag) else { return }
        seeding.insert(uid)
        Task { @MainActor in
            let read: [String]? = await withCheckedContinuation { c in
                LocalMessageDB.shared.searchIfReadable(uid: uid, needles: ["#", "$"], limit: RecentTags.seedRowLimit) { found in
                    guard let found else { c.resume(returning: nil); return }
                    // The tag pass over up to `seedRowLimit` rows is regex work: kept off the main
                    // thread so the first '#' typed in a composer does not hitch.
                    DispatchQueue.global(qos: .utility).async {
                        c.resume(returning: RecentTags.seedBodies(found, uid: uid))
                    }
                }
            }
            // The local file could not be read (app in the background, file failed to open): no
            // flag, so the next launch tries again. `uid` stays in `seeding` so this run does not
            // retry on every keystroke.
            guard let old = read else { return }
            // Held until the end: the `all` read below would otherwise start a second seed.
            defer { RecentTags.seeding.remove(uid) }
            guard RecentTags.key == k else { return }   // signed out or switched account meanwhile
            var list = RecentTags.all
            let have = Set(list.map { RecentTags.canon($0) })
            for body in old where !have.contains(RecentTags.canon(body)) { list.append(body) }
            if list.count > RecentTags.cap { list = Array(list.prefix(RecentTags.cap)) }
            RecentTags.cache = list
            RecentTags.cacheKey = k
            UserDefaults.standard.set(list, forKey: k)
            UserDefaults.standard.set(true, forKey: flag)
            RecentTagsRevision.shared.n &+= 1
        }
    }

    /// Off the main thread: the tags in MY OWN messages among `found` (newest first), each once,
    /// at most `cap`.
    private static func seedBodies(_ found: [LocalMessageDB.Found], uid: String) -> [String] {
        var old: [String] = []
        var seen = Set<String>()
        for f in found {
            if old.count >= cap { break }
            let m = f.message
            guard m.authorId == uid, !m.deleted, !m.isSystem, !m.viewOnce else { continue }
            for body in bodies(in: m.text) {
                if seen.insert(canon(body)).inserted { old.append(body) }
            }
        }
        return old
    }

    /// Files the tags in a sent text: each moves to the front, written as it was typed this time.
    @MainActor static func record(from text: String) {
        let found = bodies(in: text)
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

/// Bumped when the first-run seed fills the list, so a composer that already asked draws again.
@MainActor @Observable
final class RecentTagsRevision {
    static let shared = RecentTagsRevision()
    var n = 0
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
