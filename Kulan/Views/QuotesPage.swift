import SwiftUI
import FirebaseFunctions

/// One quote of a channel post, sent in a PUBLIC channel (`getPostQuotes`).
struct QuotedInItem: Identifiable, Equatable {
    var cid: String
    var mid: String
    var title: String
    var photoUrl: String
    var username: String
    var verified: Bool
    var followers: Int
    var text: String
    var at: Date
    var views: Int
    var id: String { cid + "/" + mid }

    init?(_ d: [String: Any]) {
        guard let cid = d["cid"] as? String, let mid = d["mid"] as? String else { return nil }
        self.cid = cid
        self.mid = mid
        title = d["title"] as? String ?? "Channel"
        photoUrl = d["photoUrl"] as? String ?? ""
        username = d["username"] as? String ?? ""
        verified = d["verified"] as? Bool ?? false
        followers = (d["followers"] as? NSNumber)?.intValue ?? 0
        text = d["text"] as? String ?? ""
        at = Date(timeIntervalSince1970: ((d["at"] as? NSNumber)?.doubleValue ?? 0) / 1000)
        views = (d["views"] as? NSNumber)?.intValue ?? 0
    }
}

/// ⛔ WHO QUOTED A POST (owner 2026-11-06). Laid out after his reference (about two thirds of it, his
/// words): a plain page, each quote as the quoting channel's photo and name, its words, and under them
/// an outlined card of MY post (my channel's name, the post's picture and text, when it was quoted,
/// the quote's views). A short count line on top; quotes in private chats, groups and private
/// channels are only a number at the bottom, the server never names them (`getPostQuotes`).
struct QuotesPage: View {
    /// The card's soft grey. In dark mode the sheet itself is that grey, so the card goes one step
    /// lighter there or it vanishes (owner 2026-11-06 screenshot).
    static let cardGrey = UIColor { $0.userInterfaceStyle == .dark ? .tertiarySystemBackground : .secondarySystemBackground }
    let cid: String
    let mid: String
    let post: Message?
    /// My channel as the card shows it.
    var sourceTitle: String
    var sourcePhoto: String?
    var sourceVerified: Bool
    /// The post's picture, made on this phone (channel media is sealed).
    var picture: () async -> UIImage?
    var onOpen: (QuotedInItem) -> Void
    /// Inside the Replies / Quotes sheet (`PostThreadSheet`): no navigation bar of its own.
    var embedded = false

    @Environment(\.dismiss) private var dismiss
    @State private var items: [QuotedInItem] = []
    @State private var total = 0
    @State private var hidden = 0
    @State private var publicTotal = 0
    @State private var next = ""
    @State private var loadingMore = false
    @State private var loaded = false
    @State private var failed = false
    @State private var thumb: UIImage?

    init(cid: String, mid: String, post: Message?, sourceTitle: String, sourcePhoto: String?, sourceVerified: Bool,
         picture: @escaping () async -> UIImage?, onOpen: @escaping (QuotedInItem) -> Void, embedded: Bool = false) {
        self.cid = cid
        self.mid = mid
        self.post = post
        self.sourceTitle = sourceTitle
        self.sourcePhoto = sourcePhoto
        self.sourceVerified = sourceVerified
        self.picture = picture
        self.onOpen = onOpen
        self.embedded = embedded
        // The last answer for this post draws in the first frame (2026-11-15: 2-3 s of skeleton on
        // every cold `getPostQuotes`); `load()` then refreshes it quietly.
        if let p = QuotesCache.shared.cached(cid: cid, mid: mid) {
            _items = State(initialValue: p.items)
            _total = State(initialValue: p.total)
            _hidden = State(initialValue: p.hidden)
            _publicTotal = State(initialValue: p.publicTotal)
            _next = State(initialValue: p.next)
            _loaded = State(initialValue: true)
        }
    }

    var body: some View {
        if embedded {
            page
        } else {
            NavigationStack {
                page
                    .navigationTitle("Quotes")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            }
        }
    }

    private var page: some View {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if loaded {
                        Text(summary)
                            .font(.footnote).foregroundStyle(.secondary)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                        ForEach(items) { it in
                            Button { onOpen(it) } label: { quote(it) }
                                .buttonStyle(.plain)
                                // A row on screen asks for its channel's visitor page ahead (as
                                // Explore's rows do), so a tap opens it with its posts ready.
                                .onAppear { warmIfVisitor(it.cid) }
                            Divider().padding(.leading, 16 + indent)
                        }
                        if !next.isEmpty {
                            // A button as well as the auto-load, so a failed or empty page can be asked again.
                            Button { Task { await loadMore() } } label: {
                                Text(loadingMore ? "Loading…" : "Show more")
                                    .font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity).padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                            .onAppear { Task { await loadMore() } }
                        }
                        if hidden > 0 {
                            Label("\(hidden.formatted()) in private chats and groups", systemImage: "lock.fill")
                                .font(.footnote).foregroundStyle(.secondary)
                                .padding(16)
                        }
                    }
                }
            }
            .overlay { overlay }
            .task { await load() }
            .task { thumb = await picture() }
    }

    @ViewBuilder private var overlay: some View {
        if failed {
            note("Couldn't load quotes", "Check your connection and try again.") {
                Task { failed = false; await load() }
            }
        } else if !loaded {
            QuotesSkeleton()
        } else if items.isEmpty && hidden == 0 {
            note("No quotes yet", nil, retry: nil)
        }
    }

    /// The Replies tab's look (owner 2026-11-09: the system's empty view was too big): his quote
    /// icon at 40 pt, a 15 pt title, 13 pt grey words, an optional Try Again.
    private func note(_ title: String, _ words: String?, retry: (() -> Void)?) -> some View {
        VStack(spacing: 6) {
            Image("ic_quote")
                .renderingMode(.template)
                .resizable().scaledToFit()
                .frame(width: 40, height: 40)
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)
            Text(title).font(.system(size: 15, weight: .semibold))
            if let words {
                Text(words)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let retry {
                Button("Try Again", action: retry)
                    .font(.system(size: 15, weight: .semibold))
                    .padding(.top, 8)
            }
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The post's own count, and how many of them are in public channels (the ones listed). Never a
    /// sum over the rows on screen, which is only a page (2026-11-06 audit).
    private var summary: String {
        let q = "\(total.formatted()) \(total == 1 ? "quote" : "quotes")"
        return publicTotal > 0 ? q + " · \(publicTotal.formatted()) in public channels" : q
    }

    /// ⛔ THE OWNER'S PICK, OPTION 1 "SOFT GREY CARD" (2026-11-06): his layout kept, made quiet. One
    /// quote: a 32pt photo with the name and the time on one line; under the name, what they wrote;
    /// then my post in a soft grey card; the quote's views last. Everything after the first line starts under the name (`indent`).
    private let indent: CGFloat = 41

    /// A channel I neither follow nor run: its preview and peek fetched now (`GroupDirectory.warm`).
    private func warmIfVisitor(_ cid: String) {
        let me = AuthService.shared.uid ?? ""
        let mine = ConversationsRepository.shared.conversations.contains {
            $0.id == cid && ($0.users.contains(me) || $0.isFollower(me))
        } || ChannelFollows.shared.conversations.contains { $0.id == cid }
        if !mine { GroupDirectory.warm(cid: cid) }
    }

    private func quote(_ it: QuotedInItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                AvatarView(name: it.title, photoUrl: it.photoUrl.isEmpty ? nil : it.photoUrl, size: 32)
                    .environment(\.avatarSquircle, true)
                Text(it.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                if it.verified {
                    Image(systemName: "checkmark.seal.fill").font(.caption).foregroundStyle(.blue)
                }
                Spacer(minLength: 6)
                Text(Calendar.current.isDateInToday(it.at) ? it.at.formatted(date: .omitted, time: .shortened)
                                                           : it.at.formatted(.dateTime.day().month(.abbreviated)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !it.text.isEmpty {
                Text(it.text).font(.subheadline).lineLimit(4)
                    .padding(.leading, indent).padding(.top, 4)
            }
            card
                .padding(.leading, indent).padding(.top, 8)
            Label(it.views.formatted(.number.notation(.compactName)) + (it.views == 1 ? " view" : " views"),
                  systemImage: "eye")
                .font(.caption2).foregroundStyle(.secondary)
                .padding(.leading, indent).padding(.top, 6)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .contentShape(Rectangle())
    }

    /// My post, the same in every row: a soft grey card with no border (the owner's option 1,
    /// 2026-11-06), its channel, its picture and words.
    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                AvatarView(name: sourceTitle, photoUrl: sourcePhoto, size: 16)
                    .environment(\.avatarSquircle, true)
                Text(sourceTitle).font(.footnote.weight(.semibold)).foregroundStyle(.secondary).lineLimit(1)
                if sourceVerified {
                    Image(systemName: "checkmark.seal.fill").font(.caption2).foregroundStyle(.blue)
                }
            }
            HStack(alignment: .center, spacing: 9) {
                cardPicture
                Text(postText).font(.footnote).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(Self.cardGrey), in: RoundedRectangle(cornerRadius: 18, style: .continuous))   // the bubble's corners
    }

    @ViewBuilder private var cardPicture: some View {
        if let thumb {
            Image(uiImage: thumb).resizable().scaledToFill()
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else if let post, hasPicture(post) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: 40, height: 40)
                .overlay(Image(systemName: kindIcon(post)).font(.caption).foregroundStyle(.secondary))
        }
    }

    private var postText: String {
        guard let post else { return "Channel post" }
        // A poll post's text is its marker (owner 2026-11-14: the Quotes sheet printed
        // "fariin-poll:eyJ..."). Same words the quote card in a chat uses.
        if let poll = PollCard.parse(post.text) { return "Poll: \(poll.question)" }
        if post.text.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil { return kindName(post) }
        // A song or playlist: its name, then what it is ("Playlist · 2 songs"), like its card in the chat.
        if isMusic(post) {
            let name = post.isPlaylist ? (post.listName ?? "") : (post.songTitle ?? "")
            let head = name.isEmpty ? post.text : name
            return head.isEmpty ? kindName(post) : head + "\n" + (post.isPlaylist ? kindName(post) : "Song")
        }
        return post.text.isEmpty ? kindName(post) : post.text
    }

    private func hasPicture(_ m: Message) -> Bool {
        !m.album.isEmpty || m.type == "image" || m.type == "video" || isMusic(m)
    }
    /// A song or a playlist (owner 2026-11-21: a quoted playlist showed as a bare text card here).
    private func isMusic(_ m: Message) -> Bool { m.isPlaylist || (m.type == "file" && MusicFiles.isAudio(fileName: m.fileName)) }

    private func kindIcon(_ m: Message) -> String {
        if m.isPlaylist { return "music.note.list" }
        if isMusic(m) { return "music.note" }
        if !m.album.isEmpty { return "photo.on.rectangle" }
        if PollCard.parse(m.text) != nil { return "chart.bar.xaxis" }
        switch m.type {
        case "image": return "photo"
        case "video": return "video"
        default: return "text.alignleft"
        }
    }

    private func kindName(_ m: Message) -> String {
        if !m.album.isEmpty { return "Album" }
        // A playlist or a song says so (2026-11-21), as its quote card does.
        if m.isPlaylist { return "Playlist · \(m.tracks?.count ?? 0) songs" }
        if m.type == "file", MusicFiles.isAudio(fileName: m.fileName) {
            let base = ((m.fileName ?? "") as NSString).deletingPathExtension
            return base.isEmpty ? "Song" : base
        }
        switch m.type {
        case "image": return "Photo"
        case "video": return "Video"
        default: return "Post"
        }
    }

    /// The first page. A kept answer is already on screen (see `init`); this refreshes it without a
    /// skeleton, and a failed refresh keeps what is shown. Joins a prefetch already running.
    private func load() async {
        do {
            let p = try await QuotesCache.shared.fetch(cid: cid, mid: mid)
            items = p.items
            total = p.total
            hidden = p.hidden
            publicTotal = p.publicTotal
            next = p.next
            loaded = true
        } catch {
            if !loaded { failed = true }
        }
    }

    private func apply(_ d: [String: Any]) {
        total = (d["total"] as? NSNumber)?.intValue ?? items.count
        hidden = (d["hidden"] as? NSNumber)?.intValue ?? 0
        publicTotal = (d["publicTotal"] as? NSNumber)?.intValue ?? 0
        next = d["next"] as? String ?? ""
    }

    /// The next page (20), when the end of the list comes into view.
    private func loadMore() async {
        guard !next.isEmpty, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        guard let r = try? await Functions.functions(region: "me-central1").httpsCallable("getPostQuotes")
            .call(["cid": cid, "mid": mid, "cursor": next]) else { return }
        let d = r.data as? [String: Any] ?? [:]
        let more = ((d["items"] as? [[String: Any]]) ?? []).compactMap(QuotedInItem.init)
        items += more.filter { m in !items.contains { $0.id == m.id } }
        apply(d)
    }
}

/// ⛔ SKELETON, NOT A SPINNER (owner 2026-11-06: "use skeleton loading"). Three quotes' shapes, the
/// layout the page is about to show (photo and name, a line of words, the outlined card with its
/// picture and lines), pulsing softly until the answer lands. Top-aligned like the real rows.
private struct QuotesSkeleton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    // ⛔ MINIMAL AND LIGHT (owner 2026-11-07: "too dark, make it minimalist, clear and simple"). No
    // solid background (the sheet's glass shows through), no boxed cards, no dividers: four quiet
    // rows of a channel photo, a name line and one line of words, softly pulsing.
    var body: some View {
        // ⛔ A TIMELINE DRIVES THE PULSE, NEVER repeatForever (audit 2026-11-26 A15; build 959's
        // iOS 26 freeze, audit H3): this shows over the post sheet that holds the reply field.
        // The same 1 to 0.5 to 1 in 1.8 s; still under Reduce Motion.
        TimelineView(.animation(minimumInterval: nil, paused: reduceMotion)) { ctx in
            let t = ctx.date.timeIntervalSinceReferenceDate
            rows.opacity(reduceMotion ? 0.75 : 0.75 + 0.25 * cos(2 * .pi * t / 1.8))
        }
        .accessibilityLabel("Loading quotes")
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 22) {
            ForEach(0..<4, id: \.self) { i in
                HStack(alignment: .top, spacing: 12) {
                    RoundedRectangle(cornerRadius: 11, style: .continuous).fill(fill).frame(width: 36, height: 36)
                    VStack(alignment: .leading, spacing: 8) {
                        bar(width: CGFloat([110, 90, 130, 100][i]), height: 10)
                        bar(width: CGFloat([230, 180, 210, 150][i]), height: 10)
                    }
                    .padding(.top, 4)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)   // against the left edge, like real rows (owner 2026-11-07)
    }

    private var fill: Color { Color.primary.opacity(0.08) }

    private func bar(width: CGFloat?, height: CGFloat) -> some View {
        Capsule().fill(fill).frame(width: width, height: height)
            .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
    }
}
