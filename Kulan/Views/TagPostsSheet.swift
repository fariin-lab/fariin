import SwiftUI
import UIKit
import FirebaseFirestore
import FirebaseFunctions

// TAG SEARCH (Fariin Plus feature `tagSearch`, owner 2026-11-20, design boards Sheet and Locked).
//
// A tap on a #hashtag or $cashtag in a channel post opens a full-height sheet with every PUBLIC
// channel post that uses it, newest first. owner 2026-11-28: three tabs now, My Chats | Public
// Posts | Stories (a sideways swipe switches them too). My Chats = messages with the tag in chats I
// am in, searched on this phone (TagSheetTabs.swift); Public Posts = the old All Channels list,
// unchanged; Stories = public stories whose caption has the tag (callable `tagStories`). Each result is a feed card (owner 2026-11-21, design "K1",
// `TagPostCard`): the media on top, then the channel's line (photo, name, tick, @name · time), then
// the words, cut after 6 lines. No Reply row, share button, reactions or views. A quoted post inside
// a result is left out of the card (a tap opens the post itself, quote and all).
// A tap on a card opens the channel at that post (`ThreadView.openForwardSource`, the route the
// "Forwarded from" line uses); a tag inside a card opens a new search on top.
//
// The feature's state decides the tap (`PlusStore.state("tagSearch")`): on = this sheet, locked = the
// same sheet in its locked look whose button opens the Plus gate, off = the tap does nothing.
//
// Server: callable `tagPosts({tag, scope: 'all'|'following', cursor?})` (me-central1) answers
// `{state, rows: [{channel, post}], next, count}`. The tag goes WITH its sigil, lowercased.

enum TagPosts {
    static let feature = "tagSearch"

    // MARK: The tag's link inside a bubble

    /// The run a tag carries in a bubble (`BubbleText.body`): kulan://tag/?t=%23fariin. Nil for
    /// anything that is not a tag.
    static func url(for tag: String) -> URL? {
        let t = tag.lowercased()
        guard t.count >= 2, let first = t.first, first == "#" || first == "$" else { return nil }
        var c = URLComponents()
        c.scheme = "kulan"
        c.host = "tag"
        c.path = "/"
        c.queryItems = [URLQueryItem(name: "t", value: t)]
        return c.url
    }

    static func isTagURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "kulan" && url.host?.lowercased() == "tag"
    }

    /// The tag a run points at ("#fariin", "$btc"), or nil.
    static func tag(from url: URL) -> String? {
        guard isTagURL(url),
              let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let t = c.queryItems?.first(where: { $0.name == "t" })?.value?.lowercased(),
              t.count >= 2, t.hasPrefix("#") || t.hasPrefix("$") else { return nil }
        return t
    }

    /// Does a tap on a tag do anything? Off = no, as before tags were tappable.
    // Tag search is free for everyone (owner 2026-11-20), so a tag always opens the sheet; the server's
    // answer still decides (locked → the locked look, off → the sheet closes) if the panel changes it.
    @MainActor static var tapsOpen: Bool { true }

    // MARK: Presenting

    /// The tabs, in order (owner 2026-11-28: "rename the tabs to My Chats and Public Posts", plus Stories).
    static let tabTitles = ["My Chats", "Public Posts", "Stories"]
    static let tabMyChats = 0
    static let tabPublic = 1
    static let tabStories = 2

    /// Opens the sheet over whatever is on top. `hostChannel`: the tag was tapped in a channel post,
    /// so the sheet starts on Public Posts; tapped in a 1:1 chat or a group it starts on My Chats
    /// (owner 2026-11-28: a tag in a private chat is about my own chats first).
    /// `open` is called once the sheet (and any searches stacked on it) has gone down.
    @MainActor static func present(tag: String, hostCid: String, hostChannel: Bool,
                                   open: @escaping (ForwardSource) -> Void) {
        guard tapsOpen, let top = WebLink.topViewController() else { return }
        show(tag: tag, hostCid: hostCid, startTab: hostChannel ? tabPublic : tabMyChats,
             on: top, base: top, open: open)
    }

    @MainActor private static func show(tag: String, hostCid: String, startTab: Int,
                                        on top: UIViewController, base: UIViewController,
                                        open: @escaping (ForwardSource) -> Void) {
        weak var hostRef: UIViewController?
        let sheet = TagPostsSheet(
            tag: tag, hostCid: hostCid, startTab: startTab,
            onClose: { hostRef?.dismiss(animated: true) },
            onOpen: { f in
                // `base` presented the first sheet: dismissing from it takes every stacked search down.
                base.dismiss(animated: true) { open(f) }
            },
            onTag: { t in
                guard let h = hostRef else { return }
                TagPosts.show(tag: t, hostCid: hostCid, startTab: startTab, on: h, base: base, open: open)
            })
        let host = UIHostingController(rootView: sheet)
        hostRef = host
        host.modalPresentationStyle = .pageSheet
        if let s = host.sheetPresentationController {
            s.detents = [.large()]
            s.prefersGrabberVisible = true
        }
        top.present(host, animated: true)
    }

    // MARK: The server

    static func fetch(tag: String, scope: String, cursor: String?) async throws -> [String: Any] {
        var args: [String: Any] = ["tag": tag, "scope": scope]
        if let cursor { args["cursor"] = cursor }
        let r = try await Functions.functions(region: "me-central1").httpsCallable("tagPosts").call(args)
        return (r.data as? [String: Any]) ?? [:]
    }

    static func results(_ d: [String: Any]) -> [TagPostResult] {
        ((d["rows"] as? [[String: Any]]) ?? []).compactMap { row in
            guard let ch = row["channel"] as? [String: Any],
                  let cid = ch["cid"] as? String, !cid.isEmpty,
                  let post = row["post"] as? [String: Any],
                  let m = message(from: post, cid: cid) else { return nil }
            let name = (ch["name"] as? String) ?? ""
            let photo = ch["photoUrl"] as? String
            let publicName = ch["publicName"] as? String
            return TagPostResult(id: m.id, cid: cid, name: name.isEmpty ? "Channel" : name,
                                 photoUrl: (photo?.isEmpty ?? true) ? nil : photo,
                                 verified: ch["verified"] as? Bool ?? false,
                                 publicName: (publicName?.isEmpty ?? true) ? nil : publicName,
                                 message: m)
        }
    }

    /// The server's post as the app's own `Message`, through the SAME decoder a channel post from
    /// Firestore goes through. The server uses the stored field names; only the time (ms here, a
    /// Timestamp in Firestore) and the media envelope differ. Channel media is stored in the clear
    /// (`EncMeta.plain`), so a missing envelope is the plain one.
    static func message(from post: [String: Any], cid: String) -> Message? {
        guard let mid = post["mid"] as? String, !mid.isEmpty else { return nil }
        var d = post.filter { !($0.value is NSNull) }
        d["mid"] = nil
        d["clientId"] = nil            // the row's id is the post's id
        if d["authorId"] as? String == nil { d["authorId"] = "" }
        let ms = (post["createdAt"] as? NSNumber)?.doubleValue ?? 0
        d["createdAt"] = Timestamp(date: ms > 0 ? Date(timeIntervalSince1970: ms / 1000) : Date())
        let plain = EncMeta.plain.asDict
        func has(_ key: String, in m: [String: Any]) -> Bool { !((m[key] as? String) ?? "").isEmpty }
        if d["enc"] == nil, has("imageUrl", in: d) || has("videoUrl", in: d) { d["enc"] = plain }
        if d["thumbEnc"] == nil, has("thumbUrl", in: d) { d["thumbEnc"] = plain }
        if let album = d["album"] as? [[String: Any]] {
            d["album"] = album.map { item -> [String: Any] in
                var i = item.filter { !($0.value is NSNull) }
                if i["enc"] == nil { i["enc"] = plain }
                if i["videoEnc"] == nil, has("videoUrl", in: i) { i["videoEnc"] = plain }
                return i
            }
        }
        return Message(id: mid, data: d, cid: cid, crypto: Crypto.shared)
    }

    /// The post's own link for Share (`ChannelPostLink`'s shapes): by @name for a public channel.
    @MainActor static func link(_ r: TagPostResult) -> String? {
        let ref: String = r.message.postSeq.map { String($0) } ?? r.message.id
        guard KulanApp.safeSegment(ref),
              let m = ref.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        if let n = r.publicName { return "\(KulanApp.linkHost)/\(n)/\(m)" }
        guard KulanApp.safeSegment(r.cid),
              let c = r.cid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return "\(KulanApp.linkHost)/c/\(c)/\(m)"
    }

    /// The verified seal at the card's 15pt slot (`VerifiedMark`'s own drawing).
    @MainActor static let tick: UIImage = VerifiedMark.badge(size: 15 * VerifiedMark.scale, blue: VerifiedMark.blue,
                                                             weight: VerifiedMark.weight)

    /// "No posts with #tag yet. Try another tag." / "No posts mention $TAG yet."
    static func emptyText(_ tag: String) -> String {
        tag.hasPrefix("$") ? "No posts mention \(tag.uppercased()) yet."
                           : "No posts with \(tag) yet. Try another tag."
    }
}

struct TagPostResult: Identifiable {
    let id: String          // the post's id
    let cid: String
    let name: String
    let photoUrl: String?
    let verified: Bool
    let publicName: String?
    let message: Message

    /// Where a tap goes: the channel, at this post.
    var source: ForwardSource? {
        ForwardSource(cid: cid, mid: id, title: name, photo: photoUrl, isPublic: true, isChannel: true)
    }
}

// MARK: - One tab's results

@MainActor @Observable
final class TagPostsLoader {
    enum Phase: Equatable { case loading, ready, failed, locked, off }

    let tag: String
    let scope: String
    private(set) var phase: Phase = .loading
    private(set) var results: [TagPostResult] = []
    /// The server's exact total; nil until it says.
    private(set) var count: Int?
    private(set) var loadingMore = false
    /// A next page failed: the list shows a Retry row at its end until it is tapped.
    private(set) var moreFailed = false
    /// Several empty pages in a row with more still on the server (the server skips posts the
    /// person cannot see): paging stops for this scroll and a "Show More" row offers the rest.
    private(set) var stalled = false
    private var next: String?
    private var done = false
    private var started = false
    /// Empty pages fetched straight after each other before stopping to wait for the person.
    private static let emptyPageCap = 5

    init(tag: String, scope: String) {
        self.tag = tag
        self.scope = scope
    }

    func start() {
        guard !started else { return }
        started = true
        Task { await load(first: true) }
    }

    /// The Retry button. Never called by itself: a failure waits for the person.
    func retry() {
        phase = .loading
        results = []
        count = nil
        next = nil
        done = false
        moreFailed = false
        stalled = false
        Task { await load(first: true) }
    }

    /// The next page, near the end of the list. Only while idle and not done. A failed page waits
    /// for the Retry row (`retryMore`), so a dead network is not asked on every scroll.
    func loadMore() {
        guard phase == .ready, !loadingMore, !done, !moreFailed, next != nil else { return }
        loadingMore = true
        stalled = false
        Task { await load(first: false) }
    }

    /// The Retry row at the end of the list, after a next page failed.
    func retryMore() {
        moreFailed = false
        loadMore()
    }

    private func load(first: Bool) async {
        defer { loadingMore = false }
        var replace = first
        var cursor: String? = first ? nil : next
        var emptyRun = 0
        do {
            while true {
                let d = try await TagPosts.fetch(tag: tag, scope: scope, cursor: cursor)
                switch d["state"] as? String ?? "on" {
                case "locked": phase = .locked; return
                case "off": phase = .off; return
                default: break
                }
                let page = TagPosts.results(d)
                if let n = (d["count"] as? NSNumber)?.intValue { count = max(0, n) }
                // Merged, each post once, newest first.
                var seen = Set((replace ? [] : results).map(\.id))
                let fresh = page.filter { seen.insert($0.id).inserted }
                var merged = (replace ? [] : results) + fresh
                merged.sort { $0.message.createdAt > $1.message.createdAt }
                results = merged
                replace = false
                next = d["next"] as? String
                // Only the server's own end (no `next`) or the exact count ends the list. A page
                // can come back empty with `next` set: the server looked at a batch of entries and
                // none were for this person (not followed, a private or hidden channel).
                if next == nil || (count.map { results.count >= $0 } ?? false) { done = true }
                if fresh.isEmpty, !done {
                    emptyRun += 1
                    if emptyRun < Self.emptyPageCap {
                        cursor = next
                        continue
                    }
                    stalled = true
                }
                break
            }
            phase = .ready
        } catch {
            // A first page that never drew a row is the whole tab's failure; anything after
            // is the end row's Retry.
            if first && results.isEmpty { phase = .failed } else { moreFailed = true; phase = .ready }
        }
    }
}

// MARK: - The sheet

struct TagPostsSheet: View {
    let tag: String
    let hostCid: String
    let onClose: () -> Void
    let onOpen: (ForwardSource) -> Void
    let onTag: (String) -> Void

    @State private var tab: Int
    /// Public Posts (the old All Channels, scope 'all').
    @State private var all: TagPostsLoader
    /// My Chats (owner 2026-11-28): this phone's chats, plus followed channels from the server.
    @State private var chats: TagChatsLoader
    /// Stories (owner 2026-11-28): public stories with the tag in the caption.
    @State private var stories: TagStoriesLoader
    @Environment(\.colorScheme) private var scheme
    /// The header's height (the X, the title, the tabs): each list starts below it and scrolls under it.
    @State private var headerH: CGFloat = 0
    /// Each page is scrolled past its top: the visible page's answer shows the header band.
    @State private var allScrolled = false
    @State private var chatsScrolled = false
    @State private var storiesScrolled = false
    /// The box the sheet's wallpaper fills, so the band's copy of it lines up.
    @State private var sheetSize: CGSize = .zero
    private var plus: PlusStore { PlusStore.shared }
    /// How far below the header the band reaches, and the height its soft fade runs over.
    private static let bandTail: CGFloat = 36
    private static let bandEdge: CGFloat = 64

    /// How strong the band's copy of the sheet's background is: the chat header's numbers
    /// (`ChatHeaderBlurView`), a little lighter over a moving wallpaper.
    private var bandTintAlpha: Double {
        switch WallpaperStore.shared.wallpaper(for: hostCid) {
        case .none, .color: return Double(ChatHeaderBlurView.colorAlpha)
        case .photo: return Double(ChatHeaderBlurView.photoAlpha)
        case .animated: return 0.6
        default: return Double(ChatHeaderBlurView.gradientAlpha)
        }
    }

    init(tag: String, hostCid: String, startTab: Int, onClose: @escaping () -> Void,
         onOpen: @escaping (ForwardSource) -> Void, onTag: @escaping (String) -> Void) {
        self.tag = tag
        self.hostCid = hostCid
        self.onClose = onClose
        self.onOpen = onOpen
        self.onTag = onTag
        _tab = State(initialValue: (0...2).contains(startTab) ? startTab : TagPosts.tabPublic)
        _all = State(initialValue: TagPostsLoader(tag: tag, scope: "all"))
        _chats = State(initialValue: TagChatsLoader(tag: tag))
        _stories = State(initialValue: TagStoriesLoader(tag: tag))
    }

    private var locked: Bool {
        plus.state(TagPosts.feature) == .locked || all.phase == .locked || chats.phase == .locked
            || stories.phase == .locked
    }

    /// The header's count line for the tab on screen: posts (the server's exact count) or the
    /// messages found (owner 2026-11-28); none for Stories (the server does not count them).
    private var headerCount: Int? {
        guard !locked else { return nil }
        switch tab {
        case TagPosts.tabMyChats: return chats.phase == .ready ? chats.hits.count : nil
        case TagPosts.tabStories: return nil
        default: return all.phase == .ready ? all.count : nil
        }
    }

    /// My Chats and Stories: a plain page, not the chat's wallpaper (owner 2026-11-28).
    private var plainTab: Bool { !locked && tab != TagPosts.tabPublic }

    var body: some View {
        Group {
            if locked {
                VStack(spacing: 0) {
                    header
                    TagPostsLocked(tag: tag)
                }
            } else {
                pages
            }
        }
        .background {
            ZStack {
                ChatWallpaperBackground(cid: hostCid)
                // ⛔ A LIST TAB IS A PLAIN PAGE (owner 2026-11-28: "My Chats, when it is a list like this,
                // don't use the chat wallpaper"). My Chats and Stories sit on the sheet's own
                // background; only Public Posts, whose cards are bubbles, keeps the chat's wallpaper.
                Color(.systemBackground).opacity(plainTab ? 1 : 0)
            }
            .animation(.easeInOut(duration: 0.2), value: plainTab)
            .ignoresSafeArea()
            .onGeometryChange(for: CGSize.self) { $0.size } action: { s in
                if s != sheetSize { sheetSize = s }
            }
        }
        .onChange(of: all.phase) { _, p in if p == .off { onClose() } }
        .onChange(of: chats.phase) { _, p in if p == .off { onClose() } }
        .onChange(of: stories.phase) { _, p in if p == .off { onClose() } }
    }

    /// ⛔ THE RESULTS RUN UNDER THE HEADER (owner 2026-11-21: the header was a dark block and the
    /// cards were cut off sharp under it). The pages fill the sheet and the header (X, title, tabs)
    /// floats over their top; each list starts below it (`topInset`) and scrolls under it, and our
    /// own band (`HeaderBlurBand`) covers the header once the page is scrolled.
    ///
    /// The header itself is an OVERLAY, so it stays put while the pages swipe: a `safeAreaBar` around
    /// the paged TabView reaches the TabView, not the lists inside it, and only reserved a strip (All
    /// Media found this on the phone, see `MediaGalleryView`).
    ///
    /// ⛔ THE SOFT EDGE IS EACH PAGE'S OWN `safeAreaBar` (owner 2026-11-21, device screenshot: the
    /// cards were fully sharp under the title and the tabs). The first try kept a UIKit list and
    /// registered UIKit edge elements with it (a clear box over the header, the tab bar's glass);
    /// the phone drew no edge at all. Each page is now a SwiftUI ScrollView whose own top bar is the
    /// header's height (`TagResultsList`), the way the system expects a custom bar, so the system
    /// draws its soft edge over that whole band itself.
    private var pages: some View {
        TabView(selection: Binding(get: { tab }, set: { v in
            withAnimation(.spring(duration: 0.4)) { tab = v }
        })) {
            TagChatsPage(loader: chats, active: tab == TagPosts.tabMyChats,
                         topInset: headerH, onOpen: onOpen,
                         onScrolledChange: { v in if v != chatsScrolled { chatsScrolled = v } })
                .modifier(TagPageFrame(plain: true))
                .tag(TagPosts.tabMyChats)
            TagPostsPage(loader: all, hostCid: hostCid, active: tab == TagPosts.tabPublic,
                         topInset: headerH, onOpen: onOpen, onTag: tagTapped,
                         onScrolledChange: { v in if v != allScrolled { allScrolled = v } })
                .modifier(TagPageFrame(plain: false))
                .tag(TagPosts.tabPublic)
            TagStoriesPage(loader: stories, active: tab == TagPosts.tabStories,
                           topInset: headerH,
                           onScrolledChange: { v in if v != storiesScrolled { storiesScrolled = v } })
                .modifier(TagPageFrame(plain: true))
                .tag(TagPosts.tabStories)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                header
                // The All Media bar itself (owner 2026-11-21: exactly that bar). The paged TabView
                // reports no live offset, so the pill glides to the picked tab on its own, the way
                // the chat folder tabs drive it (`animatesProgress`). A tap's animation is the
                // bar's own (`MediaTabBar` wraps the write), and the pages follow it.
                MediaTabBar(titles: TagPosts.tabTitles,
                            selection: Binding(get: { tab }, set: { tab = $0 }),
                            progress: CGFloat(tab),
                            animatesProgress: true)
                    .padding(.bottom, 8)
            }
            // ⛔ OUR OWN BAND BEHIND THE HEADER (owner 2026-11-21, build 1251: the cards still ran
            // fully sharp under the title and the tabs with each page's soft edge). The chat's
            // header blur (`HeaderBlurBand`), over the cards and behind the X, the title and the
            // tabs, from the top of the sheet to `bandTail` below the tabs, once the page on screen
            // is scrolled past its top. The pages' system edge is off (`TagResultsList`).
            //
            // ⛔ ITS TINT IS THE SHEET'S OWN BACKGROUND (owner 2026-11-22, screenshot: a light
            // grey-blue page under a dark band, the title dark on dark). The band no longer paints a
            // tint of its own here: the blur goes under a live copy of the very view the sheet's
            // background is (`ChatWallpaperBackground`, same chat, same light or dark), laid at the
            // sheet's size from the sheet's top so it lines up, eased out over the bottom
            // `bandEdge` points on the soft curve. The title reads on it as it does on the page.
            .background(alignment: .top) {
                let shown = tab == TagPosts.tabMyChats ? chatsScrolled
                    : (tab == TagPosts.tabStories ? storiesScrolled : allScrolled)
                let height = headerH + Self.bandTail
                ZStack(alignment: .top) {
                    HeaderBlurBand(shown: shown, edgeSize: Self.bandEdge, tinted: false)
                    ZStack {
                        ChatWallpaperBackground(cid: hostCid)
                        Color(.systemBackground).opacity(plainTab ? 1 : 0)
                    }
                        .frame(width: max(1, sheetSize.width), height: max(1, sheetSize.height))
                        .frame(height: height, alignment: .top)
                        .clipped()
                        .mask { HeaderBlurBand.fadeMask(height: height, edge: Self.bandEdge) }
                        .opacity(shown ? bandTintAlpha : 0)
                        .animation(.easeOut(duration: 0.15), value: shown)
                }
                .frame(height: height)
                .ignoresSafeArea(.container, edges: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                if abs(h - headerH) > 0.5 { headerH = h }
            }
        }
    }

    private func tagTapped(_ t: String) {
        guard t != tag else { return }
        onTag(t)
    }

    /// The round glass X on the left, "#tag" in the middle and the exact count under it.
    private var header: some View {
        TagPostsHeader(tag: tag, count: headerCount,
                       unit: tab == TagPosts.tabMyChats ? (one: "message", many: "messages") : (one: "post", many: "posts"),
                       onClose: onClose)
    }
}

/// The sheet's header: the round glass X on the left, "#tag" in the middle and the exact count under
/// it once known. Shared with the Fariin Plus preview of this sheet.
struct TagPostsHeader: View {
    let tag: String
    let count: Int?
    /// The count's word, one and many (owner 2026-11-28: My Chats counts messages).
    var unit: (one: String, many: String) = ("post", "posts")
    let onClose: () -> Void

    var body: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(tag)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let n = count {
                    Text(n == 1 ? "1 \(unit.one)" : "\(n) \(unit.many)")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(n)))
                        .transition(.opacity)
                }
            }
            // On the VStack, not the line: the line's arrival fades in and the title eases up to
            // make room, and later changes still roll the digits as before.
            .animation(.spring(duration: 0.4), value: count)
            .padding(.horizontal, 64)
            HStack {
                CloseXButton(diameter: 44, action: onClose)
                    .accessibilityLabel("Close")
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 20)
        .padding(.bottom, 10)
    }
}

/// One tab: the list, or the skeleton while the first page comes, or the empty / failed words.
private struct TagPostsPage: View {
    let loader: TagPostsLoader
    let hostCid: String
    let active: Bool
    /// The header floating over the page's top: the list's first card starts below it.
    let topInset: CGFloat
    let onOpen: (ForwardSource) -> Void
    let onTag: (String) -> Void
    /// The list went past its top, or came back to it (the header band, `TagPostsSheet.pages`).
    let onScrolledChange: (Bool) -> Void

    var body: some View {
        ZStack {
            TagResultsList(results: loader.results,
                           onWallpaper: WallpaperStore.shared.hasWallpaper(for: hostCid),
                           topInset: topInset,
                           onOpen: { r in if let f = r.source { onOpen(f) } },
                           onTag: onTag,
                           onNearEnd: { loader.loadMore() },
                           onScrolledChange: onScrolledChange)
            // Shown at once (no fade in), gone in 0.2 s when the first page lands.
            if loader.phase == .loading && loader.results.isEmpty {
                TagPostsSkeleton(onWallpaper: WallpaperStore.shared.hasWallpaper(for: hostCid))
                    .padding(.top, topInset)
                    .transition(.opacity)
            }
            if loader.phase == .ready && loader.results.isEmpty {
                if loader.moreFailed {
                    message(title: "Couldn't load posts", body: nil, button: "Retry") { loader.retryMore() }
                } else if loader.stalled {
                    message(title: "No Results Yet", body: nil, button: "Show More") { loader.loadMore() }
                } else if !loader.loadingMore {
                    message(title: "No Results", body: TagPosts.emptyText(loader.tag))
                }
            }
            if loader.phase == .failed {
                message(title: "Couldn't load posts", body: nil, button: "Retry") { loader.retry() }
            }
            // The end of the list when paging stopped: a failed page, or empty pages in a row.
            if loader.phase == .ready && !loader.results.isEmpty && !loader.loadingMore
                && (loader.moreFailed || loader.stalled) {
                endRow(failed: loader.moreFailed)
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: loader.phase)
        .onAppear { if active { loader.start() } }
        .onChange(of: active) { _, on in if on { loader.start() } }
    }

    private func message(title: String, body: String?, button: String? = nil,
                         action: @escaping () -> Void = {}) -> some View {
        VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
            if let body {
                Text(body)
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let button {
                Button(button, action: action)
                    .font(.system(size: 17, weight: .semibold))
                    .padding(.top, 6)
            }
        }
        .padding(.horizontal, 32)
        .padding(.vertical, 22)
        .liquidGlass(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.top, topInset)
    }

    /// A glass row at the bottom: "Couldn't load more" with Retry, or Show More after empty pages.
    private func endRow(failed: Bool) -> some View {
        HStack(spacing: 12) {
            if failed {
                Text("Couldn't load more")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
            }
            Button(failed ? "Retry" : "Show More") {
                if failed { loader.retryMore() } else { loader.loadMore() }
            }
            .font(.system(size: 15, weight: .semibold))
        }
        .padding(.horizontal, 18)
        .frame(height: 44)
        .liquidGlass(Capsule())
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
    }
}

/// The card's measures and colours (design "K1"), shared by the cards and their skeleton.
enum TagCard {
    static let radius: CGFloat = 22
    /// Left of each card: the chat row margin, as a channel post.
    static let leftInset: CGFloat = BubbleMetrics.rowMargin
    /// Right of each card: the column a channel post leaves free for its share arrow.
    static let rightInset: CGFloat = BubbleMetrics.rowMargin + 44
    static let gap: CGFloat = 14
    static let maxMediaH: CGFloat = 240
    static let minMediaH: CGFloat = 160
    static let albumH: CGFloat = 200

    static func rim(_ dark: Bool) -> Color {
        dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }
    /// The card's width inside a list `listWidth` wide.
    static func width(in listWidth: CGFloat) -> CGFloat {
        max(1, listWidth - leftInset - rightInset)
    }
    /// One picture's box: its own shape, held between 160 and 240 pt tall; 200 when unknown.
    static func mediaHeight(width w: Double?, height h: Double?, cardWidth: CGFloat) -> CGFloat {
        guard let w, let h, w > 0, h > 0 else { return albumH }
        return min(maxMediaH, max(minMediaH, (cardWidth * CGFloat(h / w)).rounded()))
    }
}

/// Cards in the shape of results while the first page comes: the same card (fill, hairline, 22 pt
/// corners, width), a media block on some, the channel line (a 30 pt circle and two bars) and two or
/// three lines of words. The inner shapes are a light tint with the app's skeleton sweep
/// (`SkeletonFill`'s band and timing) running over them.
private struct TagPostsSkeleton: View {
    var onWallpaper = false
    @Environment(\.colorScheme) private var scheme

    // Minimal on purpose (owner 2026-11-21, "use minimalist skeleton"): no card frame, no channel
    // line, no buttons. Each placeholder is one soft rounded block (the picture) and two short bars
    // (the words), faint and with the same slow sweep.
    /// Picture height per placeholder; 0 = a words-only post.
    private static let media: [CGFloat] = [190, 0, 170, 0]
    /// The two bars' widths, as shares of the column.
    private static let bars: [(CGFloat, CGFloat)] = [(0.78, 0.46), (0.86, 0.58), (0.7, 0.4), (0.82, 0.5)]

    var body: some View {
        let dark = scheme == .dark
        GeometryReader { g in
            let w = TagCard.width(in: g.size.width)
            VStack(alignment: .leading, spacing: 26) {
                ForEach(Self.media.indices, id: \.self) { i in
                    item(i, width: w, dark: dark)
                }
            }
            .padding(.leading, TagCard.leftInset)
            .padding(.top, 10)
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func item(_ i: Int, width: CGFloat, dark: Bool) -> some View {
        let tint = dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)
        return shapes(i, width: width, ink: tint)
            .overlay {
                SkeletonSweep(dark: dark)
                    .mask(alignment: .topLeading) { shapes(i, width: width, ink: .white) }
            }
    }

    /// One placeholder in one ink: the picture block and the two bars.
    private func shapes(_ i: Int, width: CGFloat, ink: Color) -> some View {
        let mediaH = Self.media[i]
        let (a, b) = Self.bars[i]
        return VStack(alignment: .leading, spacing: 10) {
            if mediaH > 0 {
                RoundedRectangle(cornerRadius: TagCard.radius, style: .continuous)
                    .fill(ink).frame(width: width, height: mediaH)
            }
            Capsule().fill(ink).frame(width: width * a, height: 12)
            Capsule().fill(ink).frame(width: width * b, height: 12)
        }
        .frame(width: width, alignment: .topLeading)
    }
}

/// `SkeletonFill`'s moving band alone (same 55% width, 1.7 widths of travel, 1.25 s linear), for
/// shapes that bring their own translucent tint instead of the opaque grey.
private struct SkeletonSweep: View {
    let dark: Bool
    var body: some View {
        let highlight = dark ? Color.white.opacity(0.10) : Color.white.opacity(0.45)
        // A timeline drives the sweep, never repeatForever (iOS 26 deadlock, build 959).
        TimelineView(.animation) { ctx in
            let phase = -1 + 2 * ctx.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: 1.25) / 1.25
            GeometryReader { geo in
                LinearGradient(colors: [.clear, highlight, .clear],
                               startPoint: .leading, endPoint: .trailing)
                    .frame(width: geo.size.width * 0.55)
                    .offset(x: phase * geo.size.width * 1.7)
            }
        }
    }
}

/// The locked look (design board Locked): the results blurred behind, the Plus star, what the
/// feature does, and the button to the Plus gate.
private struct TagPostsLocked: View {
    let tag: String

    var body: some View {
        ZStack {
            TagPostsSkeleton()
                .blur(radius: 8)
                .opacity(0.8)
            VStack(spacing: 12) {
                PlusBadgeImage(size: 56)
                Text("See every post with \(tag)")
                    .font(.system(size: 22, weight: .bold))
                    .multilineTextAlignment(.center)
                Text("With Fariin Plus, a tap on a tag shows the posts from all channels that use it.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    PlusStore.presentLocked(feature: TagPosts.feature)
                } label: {
                    Text("Unlock with Fariin Plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(PlusBadgeStyle.color, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            }
            .padding(24)
            .liquidGlass(RoundedRectangle(cornerRadius: 30, style: .continuous))
            .padding(.horizontal, 20)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}


// MARK: - One result as a card (design "K1")

/// What sits on top of a card. Everything else (a voice note, a file, a poll, a sticker) is told in
/// words under the channel line instead.
private enum TagCardMedia {
    case photo(url: String, enc: EncMeta?, w: Double?, h: Double?)
    case video(poster: String?, enc: EncMeta?, w: Double?, h: Double?, duration: String?)
    case gif(url: String, w: Double?, h: Double?)
    case album([Message.AlbumItem])

    static func of(_ m: Message) -> TagCardMedia? {
        if m.isAlbum, !m.album.isEmpty {
            guard m.album.count == 1, let one = m.album.first else { return .album(m.album) }
            return one.isVideo
                ? .video(poster: one.imageUrl, enc: one.enc, w: one.width, h: one.height,
                         duration: clock(one.duration))
                : .photo(url: one.imageUrl, enc: one.enc, w: one.width, h: one.height)
        }
        if m.isGif, let u = m.imageUrl { return .gif(url: u, w: m.width, h: m.height) }
        if m.isVideo {
            let poster = (m.thumbUrl?.isEmpty ?? true) ? nil : m.thumbUrl
            return .video(poster: poster, enc: m.thumbEnc, w: m.width, h: m.height, duration: clock(m.duration))
        }
        if m.isImage, let u = m.imageUrl, !u.isEmpty { return .photo(url: u, enc: m.enc, w: m.width, h: m.height) }
        return nil
    }

    /// "2:35", or nil when the length is unknown.
    static func clock(_ raw: Double?) -> String? {
        guard let d = MediaDuration.clean(raw), d > 0 else { return nil }
        let s = Int(d)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

/// One result card (not private: the Fariin Plus preview of this sheet draws the same card).
struct TagPostCard: View {
    let result: TagPostResult
    /// The card's own width, so a picture's box is known before it loads (the cell sizes itself
    /// once, and a loading photo never changes its height).
    let width: CGFloat
    /// The chat behind the sheet has a wallpaper: the card wears the incoming bubble's material over
    /// it, as the channel's posts do there.
    var onWallpaper: Bool = false
    /// A link or tag in the words: the url, and whether it is words linked to an address they do
    /// not show (Format > Link), which asks first.
    let onLink: (URL, Bool) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.displayScale) private var displayScale

    private var m: Message { result.message }

    var body: some View {
        let dark = scheme == .dark
        let shape = RoundedRectangle(cornerRadius: TagCard.radius, style: .continuous)
        let media = TagCardMedia.of(m)
        let words = TagPostCard.words(m)
        VStack(alignment: .leading, spacing: 0) {
            if let media {
                mediaView(media)
                    .frame(width: width)
                    .clipped()
                    .allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 6) {
                channelLine
                if let words {
                    Text(words.text)
                        .font(.system(size: 16.5))
                        .foregroundStyle(.primary)
                        .tint(Color(uiColor: .systemBlue))
                        .lineSpacing(2)
                        .lineLimit(6)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.openURL, OpenURLAction { url in
                            onLink(url, words.hidden.contains(url))
                            return .handled
                        })
                } else if media == nil, let say = TagPostCard.summary(m) {
                    Text(say)
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, media == nil ? 14 : 12)
            .padding(.bottom, 14)
        }
        .frame(width: width, alignment: .topLeading)
        // The channel post's own bubble surface (owner 2026-11-21: the cards look like the channel's
        // posts): the incoming grey, or the bubble's material on a wallpaper. The material, not the
        // wallpaper slice: the slices are cut for the chat's full-screen wallpaper, not this sheet's.
        .background { ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: nil) }
        .clipShape(shape)
        .overlay(shape.strokeBorder(TagCard.rim(dark), lineWidth: 1 / max(1, displayScale)))
        .contentShape(shape)
    }

    // MARK: The channel line

    private var channelLine: some View {
        HStack(spacing: 7) {
            AvatarView(name: result.name, photoUrl: result.photoUrl, size: 30)
                .frame(width: 30, height: 30)
                .avatarSquircle(true)   // channels use the squircle, not a circle
                .allowsHitTesting(false)
            Text(result.name)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .layoutPriority(1)
            if result.verified {
                Image(uiImage: TagPosts.tick)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
            }
            Text(subline)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
    }

    /// "@publicName · 3h", or the time alone for a channel with no public name.
    private var subline: String {
        let t = TagPostCard.ago(m.createdAt)
        guard let n = result.publicName else { return t }
        return "@\(n) · \(t)"
    }

    /// Short age: now, 5m, 3h, 2d, then the date.
    static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return "now" }
        if s < 3600 { return "\(Int(s / 60))m" }
        if s < 86_400 { return "\(Int(s / 3600))h" }
        if s < 7 * 86_400 { return "\(Int(s / 86_400))d" }
        let cal = Calendar.current
        if cal.component(.year, from: d) != cal.component(.year, from: now) {
            return d.formatted(.dateTime.month(.abbreviated).day().year())
        }
        return d.formatted(.dateTime.month(.abbreviated).day())
    }

    // MARK: Media

    @ViewBuilder
    private func mediaView(_ media: TagCardMedia) -> some View {
        let cid = result.cid
        switch media {
        case .photo(let url, let enc, let w, let h):
            SecureImageView(imageUrl: url, enc: enc, cid: cid, placeholderImage: m.previewImage)
                .frame(width: width, height: TagCard.mediaHeight(width: w, height: h, cardWidth: width))
        case .video(let poster, let enc, let w, let h, let duration):
            let boxH = TagCard.mediaHeight(width: w, height: h, cardWidth: width)
            ZStack(alignment: .topLeading) {
                if let poster {
                    SecureImageView(imageUrl: poster, enc: enc, cid: cid, placeholderImage: m.previewImage)
                        .frame(width: width, height: boxH)
                } else {
                    Color.black.frame(width: width, height: boxH)
                }
                playCircle(52)
                    .frame(width: width, height: boxH)
                if let duration {
                    Text(duration)
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.55), in: Capsule())
                        .padding(10)
                }
            }
            .frame(width: width, height: boxH)
        case .gif(let url, let w, let h):
            AnimatedGifView(url: url)
                .frame(width: width, height: TagCard.mediaHeight(width: w, height: h, cardWidth: width))
        case .album(let items):
            let tileW = max(1, (width - 2) / 2)
            HStack(spacing: 2) {
                ForEach(Array(items.prefix(2).enumerated()), id: \.offset) { i, item in
                    ZStack {
                        SecureImageView(imageUrl: item.imageUrl, enc: item.enc, cid: cid)
                            .frame(width: tileW, height: TagCard.albumH)
                        if item.isVideo { playCircle(36) }
                        if i == 1, items.count > 2 {
                            Color.black.opacity(0.45)
                            Text("+\(items.count - 2)")
                                .font(.system(size: 26, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                    }
                    .frame(width: tileW, height: TagCard.albumH)
                    .clipped()
                }
            }
            .frame(width: width, height: TagCard.albumH, alignment: .leading)
        }
    }

    private func playCircle(_ d: CGFloat) -> some View {
        Circle()
            .fill(Color.black.opacity(0.5))
            .frame(width: d, height: d)
            .overlay {
                Image(systemName: "play.fill")
                    .font(.system(size: d * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
                    .offset(x: d * 0.04)
            }
    }

    // MARK: Words

    /// The post's words with the same runs a channel bubble gets (`BubbleText.body`: #tags, $tags,
    /// links, @names, bold, Format > Link), redrawn at the card's size. Nil when there are none.
    static func words(_ m: Message) -> (text: AttributedString, hidden: Set<URL>)? {
        guard !m.text.isEmpty else { return nil }
        let base = UIColor.label
        let body = BubbleBody.TextBody(text: m.text, searchTerm: "", mentionTokens: [],
                                       bold: m.boldRanges, links: m.textLinks, tags: true)
        let (ns, runs) = BubbleText.body(body, isMe: false, textColor: base, accent: .systemBlue)
        var out = AttributedString(ns.string)
        ns.enumerateAttributes(in: NSRange(location: 0, length: ns.length)) { attrs, r, _ in
            guard let range = Range<AttributedString.Index>(r, in: out) else { return }
            if let f = attrs[.font] as? UIFont, isHeavy(f) {
                out[range].font = Font.system(size: 16.5, weight: .semibold)
            }
            if let c = attrs[.foregroundColor] as? UIColor, c !== base {
                out[range].foregroundColor = Color(uiColor: c)
            }
            if attrs[.underlineStyle] != nil {
                out[range].underlineStyle = Text.LineStyle.single
            }
        }
        var hidden = Set<URL>()
        for run in runs {
            guard let range = Range<AttributedString.Index>(run.range, in: out) else { continue }
            out[range].link = run.url
            if run.hidden { hidden.insert(run.url) }
        }
        return (out, hidden)
    }

    private static func isHeavy(_ f: UIFont) -> Bool {
        let traits = f.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        let w = (traits?[.weight] as? CGFloat) ?? 0
        return w >= UIFont.Weight.semibold.rawValue - 0.01
    }

    /// A post with neither words nor a picture (a voice note, a file, a poll, a sticker), in the
    /// chat list's words.
    static func summary(_ m: Message) -> String? {
        let s = LocalMessageDB.previewText(m, type: m.type ?? "", deleted: false)
        return s.isEmpty ? nil : s
    }
}

// MARK: - The list

/// One page's list: a SwiftUI ScrollView the full height of the page, whose own top bar is a clear
/// band the header's height (`safeAreaBar`). The cards start below the band and scroll under the
/// header floating over it. The band takes no touches; the header over it has them.
///
/// ⛔ 2026-11-21, build 1251: the system soft edge over the band never showed on the phone either,
/// so it is off here and the sheet draws its own (`HeaderBlurBand` in `TagPostsSheet.pages`), fed
/// by `onScrolledChange`.
///
/// ⛔ A SWIFTUI SCROLL VIEW ON PURPOSE (owner 2026-11-21, device screenshot: sharp cards under the
/// header). This was a UIKit collection view with UIKit edge elements registered over its top, and
/// the phone drew no edge under them. A `safeAreaBar` on the page's own scroll view is the system's
/// own custom-bar path, and it sits inside the page, below the pager, so the bar's inset reaches it.
private struct TagResultsList: View {
    let results: [TagPostResult]
    /// The chat behind the sheet has a wallpaper: the cards wear the bubble's material, as its posts do.
    let onWallpaper: Bool
    /// The header floating over the page's top: the height of the clear bar.
    let topInset: CGFloat
    let onOpen: (TagPostResult) -> Void
    let onTag: (String) -> Void
    let onNearEnd: () -> Void
    /// The list went past its top, or came back to it.
    let onScrolledChange: (Bool) -> Void

    /// When a link in a card's words last took a tap, so the same tap does not also open the post.
    @State private var lastLinkTap: Date?

    var body: some View {
        GeometryReader { g in
            let cardW = TagCard.width(in: g.size.width)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: TagCard.gap) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { i, r in
                        TagPostCard(result: r, width: cardW, onWallpaper: onWallpaper,
                                    onLink: { url, hidden in linkTapped(url, hidden: hidden, cid: r.cid) })
                            // Alongside the words' own link taps, as the old list's tap was.
                            .simultaneousGesture(TapGesture().onEnded { tapped(r) })
                            .onAppear { if i >= results.count - 4 { onNearEnd() } }
                    }
                }
                .padding(.top, 6)
                .padding(.bottom, 24)
                .padding(.leading, TagCard.leftInset)
                .padding(.trailing, TagCard.rightInset)
            }
            // Past the top = past the clear bar's inset (the band shows from here).
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > 0.5 }) { _, past in
                onScrolledChange(past)
            }
            // The system edge stays off: the sheet draws its own band (`HeaderBlurBand`), and the
            // two must never stack. The clear bar stays so the cards start below the header.
            .scrollEdgeEffectHidden(true, for: .top)
            .safeAreaBar(edge: .top, spacing: 0) {
                Color.clear
                    .frame(height: max(0, topInset))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }

    /// Anywhere on a card opens the post, except a link or tag in its words (the card's own tap).
    /// Both see the same touch, so the open waits a beat and stands down if a link took it.
    private func tapped(_ r: TagPostResult) {
        let at = Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if let l = lastLinkTap, abs(l.timeIntervalSince(at)) < 0.6 { return }
            onOpen(r)
        }
    }

    /// A link or tag in a card's words: as a channel row does it (`MessageRowCell`).
    private func linkTapped(_ url: URL, hidden: Bool, cid: String) {
        lastLinkTap = Date()
        if let t = TagPosts.tag(from: url) {
            if TagPosts.tapsOpen { onTag(t) }
            return
        }
        // Words linked to an address they do not show (Format > Link): the address first, so a
        // link cannot pass for another site. A channel the admin panel trusts opens straight away.
        if hidden, !LiveFeatures.shared.trustedLinkChannels.contains(cid), let top = WebLink.topViewController() {
            let shown = url.absoluteString.count > 300
                ? String(url.absoluteString.prefix(299)) + "…" : url.absoluteString
            let ask = UIAlertController(title: "Open This Link?", message: shown, preferredStyle: .alert)
            ask.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            let open = UIAlertAction(title: "Open", style: .default) { _ in Self.open(url) }
            ask.addAction(open)
            ask.preferredAction = open
            top.present(ask, animated: true)
            return
        }
        Self.open(url)
    }

    private static func open(_ url: URL) {
        if let s = url.scheme?.lowercased(), s == "http" || s == "https" {
            WebLink.open(url)
        } else {
            UIApplication.shared.open(url)
        }
    }
}

/// ⛔ EACH PAGE OWNS ITS OWN FRAME (owner 2026-11-28, screenshot: the My Chats page's footer text drew
/// across the Stories page). The paged TabView lays its pages side by side and does not clip them,
/// so anything a page drew past its own edge landed on the page beside it, and a page with no
/// background let the one under it show. A plain page (My Chats, Stories) now paints the sheet's own
/// plain colour behind itself, and every page is cut off at its left and right edges. Only the
/// sides: the clip runs far past the top and the bottom, so the lists still scroll under the header
/// and under the home indicator exactly as before. Public Posts stays see-through, because the
/// chat's wallpaper behind it is the point of that page.
private struct TagPageFrame: ViewModifier {
    let plain: Bool

    func body(content: Content) -> some View {
        content
            .background {
                if plain { Color(.systemBackground).ignoresSafeArea() }
            }
            // A clip, not a mask: a mask renders the page offscreen, and the glass on the Public
            // Posts cards would lose the wallpaper it samples behind them.
            .clipShape(SidesOnlyClip())
    }
}

/// The page's own width, and far past its top and bottom.
private struct SidesOnlyClip: Shape {
    func path(in rect: CGRect) -> Path {
        Path(rect.insetBy(dx: 0, dy: -4000))
    }
}
