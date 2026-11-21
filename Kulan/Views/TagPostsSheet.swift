import SwiftUI
import UIKit
import FirebaseFirestore
import FirebaseFunctions

// TAG SEARCH (Fariin Plus feature `tagSearch`, owner 2026-11-20, design boards Sheet and Locked).
//
// A tap on a #hashtag or $cashtag in a channel post opens a full-height sheet with every PUBLIC
// channel post that uses it, newest first, under two tabs: All Channels and Following (a sideways
// swipe switches them too). Each result is a feed card (owner 2026-11-21, design "K1",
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

    /// Opens the sheet over whatever is on top. `hostPublic`: the tag was tapped in a public channel,
    /// so the sheet starts on All Channels; in a private one it starts on Following.
    /// `open` is called once the sheet (and any searches stacked on it) has gone down.
    @MainActor static func present(tag: String, hostCid: String, hostPublic: Bool,
                                   open: @escaping (ForwardSource) -> Void) {
        guard tapsOpen, let top = WebLink.topViewController() else { return }
        show(tag: tag, hostCid: hostCid, startTab: hostPublic ? 0 : 1, on: top, base: top, open: open)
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
    @State private var all: TagPostsLoader
    @State private var following: TagPostsLoader
    @Environment(\.colorScheme) private var scheme
    /// Ties the tab bar's glass to the page showing, for the soft top edge (`ScrollEdgeLink`).
    @State private var edge = ScrollEdgeLink()
    /// The header's height (the X, the title, the tabs): each list starts below it and scrolls under it.
    @State private var headerH: CGFloat = 0
    private var plus: PlusStore { PlusStore.shared }

    init(tag: String, hostCid: String, startTab: Int, onClose: @escaping () -> Void,
         onOpen: @escaping (ForwardSource) -> Void, onTag: @escaping (String) -> Void) {
        self.tag = tag
        self.hostCid = hostCid
        self.onClose = onClose
        self.onOpen = onOpen
        self.onTag = onTag
        _tab = State(initialValue: startTab == 1 ? 1 : 0)
        _all = State(initialValue: TagPostsLoader(tag: tag, scope: "all"))
        _following = State(initialValue: TagPostsLoader(tag: tag, scope: "following"))
    }

    private var locked: Bool {
        plus.state(TagPosts.feature) == .locked || all.phase == .locked || following.phase == .locked
    }

    private var shown: TagPostsLoader { tab == 1 ? following : all }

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
            ChatWallpaperBackground(cid: hostCid)
                .ignoresSafeArea()
        }
        .onChange(of: all.phase) { _, p in if p == .off { onClose() } }
        .onChange(of: following.phase) { _, p in if p == .off { onClose() } }
    }

    /// ⛔ THE RESULTS RUN UNDER THE HEADER (owner 2026-11-21: the header was a dark block and the
    /// cards were cut off sharp under it). The pages fill the sheet and the header (X, title, tabs)
    /// floats over their top; each list starts below it (`topInset`) and scrolls under it, and the
    /// system's soft top edge covers the header: no fill, no line of our own.
    ///
    /// An OVERLAY, not `safeAreaBar`: over a paged TabView the bar's inset reaches the TabView, not
    /// the lists inside it, so it only reserved a strip (All Media found this on the phone, see
    /// `MediaGalleryView`). The system's edge on a UIKit list needs UIKit elements registered with
    /// it: the tab bar's glass (`edgeLink`, moved to the page showing) and each list's own clear
    /// box over the header (`TagResultsHost`).
    private var pages: some View {
        TabView(selection: Binding(get: { tab }, set: { v in
            withAnimation(.spring(duration: 0.4)) { tab = v }
        })) {
            TagPostsPage(loader: all, hostCid: hostCid, active: tab == 0, page: 0, edge: edge,
                         topInset: headerH, onOpen: onOpen, onTag: tagTapped)
                .tag(0)
            TagPostsPage(loader: following, hostCid: hostCid, active: tab == 1, page: 1, edge: edge,
                         topInset: headerH, onOpen: onOpen, onTag: tagTapped)
                .tag(1)
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .overlay(alignment: .top) {
            VStack(spacing: 0) {
                header
                // The All Media bar itself (owner 2026-11-21: exactly that bar). The paged TabView
                // reports no live offset, so the pill glides to the picked tab on its own, the way
                // the chat folder tabs drive it (`animatesProgress`). A tap's animation is the
                // bar's own (`MediaTabBar` wraps the write), and the pages follow it.
                MediaTabBar(titles: ["All Channels", "Following"],
                            selection: Binding(get: { tab }, set: { tab = $0 }),
                            progress: CGFloat(tab),
                            animatesProgress: true,
                            edgeLink: edge)
                    .padding(.bottom, 8)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                if abs(h - headerH) > 0.5 { headerH = h }
            }
        }
        .onChange(of: tab, initial: true) { _, t in edge.show(page: t) }
    }

    private func tagTapped(_ t: String) {
        guard t != tag else { return }
        onTag(t)
    }

    /// The round glass X on the left, "#tag" in the middle and the exact count under it.
    private var header: some View {
        TagPostsHeader(tag: tag, count: !locked && shown.phase == .ready ? shown.count : nil,
                       onClose: onClose)
    }
}

/// The sheet's header: the round glass X on the left, "#tag" in the middle and the exact count under
/// it once known. Shared with the Fariin Plus preview of this sheet.
struct TagPostsHeader: View {
    let tag: String
    let count: Int?
    let onClose: () -> Void

    var body: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(tag)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let n = count {
                    Text(n == 1 ? "1 post" : "\(n) posts")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .contentTransition(.numericText(value: Double(n)))
                        .animation(.spring(duration: 0.4), value: n)
                }
            }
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
    /// This page's place in the pager, and the link that ties the tab bar's glass to its list.
    let page: Int
    let edge: ScrollEdgeLink
    /// The header floating over the page's top: the list's first card starts below it.
    let topInset: CGFloat
    let onOpen: (ForwardSource) -> Void
    let onTag: (String) -> Void

    var body: some View {
        ZStack {
            TagResultsList(results: loader.results,
                           page: page,
                           edge: edge,
                           topInset: topInset,
                           onOpen: { r in if let f = r.source { onOpen(f) } },
                           onTag: onTag,
                           onNearEnd: { loader.loadMore() })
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

    static func fill(_ dark: Bool) -> Color {
        dark ? Color(red: 20 / 255, green: 20 / 255, blue: 22 / 255) : Color(uiColor: .secondarySystemBackground)
    }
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

    /// Media height per card; 0 = a text-only post.
    private static let media: [CGFloat] = [200, 0, 180, 220, 0, 160]
    /// Lines of words per card.
    private static let lines: [Int] = [2, 3, 2, 2, 3, 2]
    /// The last, shorter line's share of the text width, per card.
    private static let shortLine: [CGFloat] = [0.55, 0.42, 0.62, 0.48, 0.7, 0.5]

    var body: some View {
        let dark = scheme == .dark
        GeometryReader { g in
            let cardW = TagCard.width(in: g.size.width)
            VStack(alignment: .leading, spacing: TagCard.gap) {
                ForEach(Self.media.indices, id: \.self) { i in
                    card(i, width: cardW, dark: dark)
                }
            }
            .padding(.leading, TagCard.leftInset)
            .padding(.top, 6)
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func card(_ i: Int, width: CGFloat, dark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: TagCard.radius, style: .continuous)
        let tint = dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
        return inner(i, width: width, ink: tint)
            // The sweep, sized by the card and cut to the same shapes.
            .overlay {
                SkeletonSweep(dark: dark)
                    .mask(alignment: .topLeading) { inner(i, width: width, ink: .white) }
            }
            .background(shape.fill(TagCard.fill(dark)))
            .overlay(shape.strokeBorder(TagCard.rim(dark), lineWidth: 1 / 3))
            .clipShape(shape)
    }

    /// The card's insides drawn in one ink: media, channel line, words.
    private func inner(_ i: Int, width: CGFloat, ink: Color) -> some View {
        let mediaH = Self.media[i]
        let textW = max(1, width - 28)
        let n = Self.lines[i]
        return VStack(alignment: .leading, spacing: 0) {
            if mediaH > 0 {
                Rectangle().fill(ink).frame(width: width, height: mediaH)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    SquircleShape().fill(ink).frame(width: 30, height: 30)
                    Capsule().fill(ink).frame(width: min(96, textW * 0.34), height: 11)
                    Capsule().fill(ink).frame(width: min(70, textW * 0.24), height: 9)
                }
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(0..<n, id: \.self) { l in
                        Capsule().fill(ink)
                            .frame(width: textW * (l == n - 1 ? Self.shortLine[i] : 0.92), height: 11)
                    }
                }
                .padding(.top, 2)
            }
            .padding(.horizontal, 14)
            .padding(.top, mediaH > 0 ? 12 : 14)
            .padding(.bottom, 16)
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
        .background(TagCard.fill(dark))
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

private struct TagResultsList: UIViewRepresentable {
    let results: [TagPostResult]
    let page: Int
    let edge: ScrollEdgeLink
    let topInset: CGFloat
    let onOpen: (TagPostResult) -> Void
    let onTag: (String) -> Void
    let onNearEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> TagResultsHost {
        let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .estimated(300))
        let item = NSCollectionLayoutItem(layoutSize: size)
        let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [item])
        let section = NSCollectionLayoutSection(group: group)
        section.interGroupSpacing = TagCard.gap
        section.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: TagCard.leftInset,
                                                        bottom: 24, trailing: TagCard.rightInset)
        let cv = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout(section: section))
        cv.backgroundColor = .clear
        cv.allowsSelection = false
        cv.alwaysBounceVertical = true
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Coordinator.cardId)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        cv.addGestureRecognizer(tap)
        // The system's soft top edge under the header floating over this list (owner 2026-11-21).
        cv.topEdgeEffect.isHidden = false
        cv.topEdgeEffect.style = .soft
        context.coordinator.cv = cv
        edge.register(cv, page: page)
        return TagResultsHost(list: cv)
    }

    func updateUIView(_ host: TagResultsHost, context: Context) {
        let c = context.coordinator
        c.onOpen = onOpen
        c.onTag = onTag
        c.onNearEnd = onNearEnd
        host.setTopInset(topInset)
        edge.register(host.list, page: page)
        c.update(results: results)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegate,
                             UIGestureRecognizerDelegate {
        static let cardId = "TagPostCard"

        weak var cv: UICollectionView?
        var onOpen: (TagPostResult) -> Void = { _ in }
        var onTag: (String) -> Void = { _ in }
        var onNearEnd: () -> Void = {}

        private var results: [TagPostResult] = []
        /// The list width the cards were sized for; a new width redraws them.
        private var drawnWidth: CGFloat = 0
        /// When a link in a card's words last took a tap, so the same tap does not also open the post.
        private var lastLinkTap: Date?

        func update(results new: [TagPostResult]) {
            let oldIds = results.map(\.id)
            let newIds = new.map(\.id)
            let widthChanged = (cv.map { $0.bounds.width } ?? 0) != drawnWidth && drawnWidth > 0
            guard widthChanged || oldIds != newIds else { return }
            results = new
            guard let cv else { return }
            // Pages land at the end: add them without disturbing the cards already on screen.
            if !widthChanged, !oldIds.isEmpty, newIds.count > oldIds.count,
               Array(newIds.prefix(oldIds.count)) == oldIds {
                let added = (oldIds.count..<newIds.count).map { IndexPath(item: $0, section: 0) }
                UIView.performWithoutAnimation { cv.insertItems(at: added) }
            } else {
                cv.reloadData()
            }
        }

        // MARK: Data source

        func numberOfSections(in collectionView: UICollectionView) -> Int { 1 }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
            results.count
        }

        func collectionView(_ collectionView: UICollectionView,
                            cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.cardId, for: indexPath)
            cell.backgroundConfiguration = .clear()
            guard results.indices.contains(indexPath.item) else { cell.contentConfiguration = nil; return cell }
            let r = results[indexPath.item]
            drawnWidth = collectionView.bounds.width
            let w = TagCard.width(in: collectionView.bounds.width)
            let link: (URL, Bool) -> Void = { [weak self] url, hidden in
                self?.linkTapped(url, hidden: hidden, cid: r.cid)
            }
            cell.contentConfiguration = UIHostingConfiguration {
                TagPostCard(result: r, width: w, onLink: link)
            }
            .margins(.all, 0)
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                            forItemAt indexPath: IndexPath) {
            if indexPath.item >= results.count - 4 { onNearEnd() }
        }

        // MARK: Taps

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        /// Anywhere on a card opens the post, except a link or tag in its words (the card's own
        /// tap). Both see the same touch, so the open waits a beat and stands down if a link took it.
        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let cv, g.state == .ended else { return }
            let p = g.location(in: cv)
            guard let ip = cv.indexPathForItem(at: p), results.indices.contains(ip.item) else { return }
            let r = results[ip.item]
            let at = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                guard let self else { return }
                if let l = self.lastLinkTap, abs(l.timeIntervalSince(at)) < 0.6 { return }
                self.onOpen(r)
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
}

/// One page's list, the full height of the page, with the header's room kept as a top content
/// inset so the cards start below the header and scroll under it. Over its top sits a clear box the
/// header's size, an edge element of the list, so the system's soft top edge reaches down to the
/// header's bottom (the tab bar's glass is one too, `ScrollEdgeLink`). The box takes no touches.
///
/// ⚠️ THE BOX HOLDS A REAL ELEMENT. The edge's shape comes from the container's descendants (labels,
/// images, glass, controls), and a container with none draws nothing (the 2026-09-27 lesson in
/// `NativeMessageList`), so it holds a clear image view its own size.
final class TagResultsHost: UIView {
    let list: UICollectionView
    private let edgeBox = UIView()
    private let edgeElement = UIImageView(image: TagResultsHost.clearImage)
    private let edgeInteraction = UIScrollEdgeElementContainerInteraction()
    private var topInset: CGFloat = 0

    private static let clearImage: UIImage = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1)).image { _ in }

    init(list: UICollectionView) {
        self.list = list
        super.init(frame: .zero)
        backgroundColor = .clear
        list.frame = bounds
        list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(list)
        edgeBox.backgroundColor = .clear
        edgeBox.isUserInteractionEnabled = false
        edgeElement.contentMode = .scaleToFill
        edgeElement.isUserInteractionEnabled = false
        edgeElement.isAccessibilityElement = false
        edgeBox.addSubview(edgeElement)
        addSubview(edgeBox)
        edgeInteraction.edge = .top
        edgeInteraction.scrollView = list
        edgeBox.addInteraction(edgeInteraction)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let box = CGRect(x: 0, y: 0, width: bounds.width, height: topInset)
        if edgeBox.frame != box {
            edgeBox.frame = box
            edgeElement.frame = edgeBox.bounds
        }
    }

    /// The header's height. A list resting at its top stays at its top as the header grows (the
    /// count line comes in under the title once the first page lands); a scrolled one is left alone.
    func setTopInset(_ h: CGFloat) {
        let h = max(0, h.rounded())
        guard abs(h - topInset) > 0.5 else { return }
        let atTop = list.contentOffset.y <= -list.adjustedContentInset.top + 1
        topInset = h
        list.contentInset.top = h
        list.verticalScrollIndicatorInsets.top = h
        if atTop {
            list.contentOffset.y = -list.adjustedContentInset.top
        }
        setNeedsLayout()
    }
}

/// The tag sheet's pages and the UIKit edge elements over them that are not part of any one page
/// (the tab bar's glass, `LensTabStripHost.edgeLink`). An edge element serves one list at a time, so
/// the link points every element it holds at the list of the page showing, and again when the page
/// changes or a list arrives.
@MainActor
final class ScrollEdgeLink {
    private struct WeakList { weak var view: UIScrollView? }

    private var lists: [Int: WeakList] = [:]
    private var active = 0
    private let interactions = NSHashTable<UIScrollEdgeElementContainerInteraction>.weakObjects()

    private var current: UIScrollView? { lists[active]?.view }

    func register(_ list: UIScrollView, page: Int) {
        guard lists[page]?.view !== list else { return }
        lists[page] = WeakList(view: list)
        retarget()
    }

    func show(page: Int) {
        guard page != active else { return }
        active = page
        retarget()
    }

    func add(_ interaction: UIScrollEdgeElementContainerInteraction) {
        interactions.add(interaction)
        interaction.scrollView = current
    }

    func remove(_ interaction: UIScrollEdgeElementContainerInteraction) {
        interactions.remove(interaction)
    }

    private func retarget() {
        let list = current
        for interaction in interactions.allObjects where interaction.scrollView !== list {
            interaction.scrollView = list
        }
    }
}
