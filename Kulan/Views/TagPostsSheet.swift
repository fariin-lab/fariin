import SwiftUI
import UIKit
import FirebaseFirestore
import FirebaseFunctions

// TAG SEARCH (Fariin Plus feature `tagSearch`, owner 2026-11-20, design boards Sheet and Locked).
//
// A tap on a #hashtag or $cashtag in a channel post opens a full-height sheet with every PUBLIC
// channel post that uses it, newest first, under two tabs: All Channels and Following (a sideways
// swipe switches them too). Each result is the post drawn by the REAL channel row
// (`MessageRowModelBuilder` + `MessageRowLayout` + `MessageRowCell`, `isChannel`) with the channel's
// row (picture, name, tick, time, "Open") inside the bubble's top (`BubbleRow.tagHeader`, owner
// 2026-11-21), so it looks like the post in its channel: media, views,
// time, edited, the Reply row and the round share button. Reactions are left off.
// A tap on a result opens the channel at that post (`ThreadView.openForwardSource`, the route the
// "Forwarded from" line uses); a tag inside a result opens a new search on top.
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

    /// The verified seal at the from line's 13pt slot (`VerifiedMark`'s own drawing).
    @MainActor static let tick: UIImage = VerifiedMark.badge(size: 13 * VerifiedMark.scale, blue: VerifiedMark.blue,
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
    @State private var sharing: TagPostResult?
    @Environment(\.colorScheme) private var scheme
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
        VStack(spacing: 0) {
            header
            if locked {
                TagPostsLocked(tag: tag)
            } else {
                // The All Media bar itself (owner 2026-11-21: exactly that bar). The paged TabView
                // below reports no live offset, so the pill glides to the picked tab on its own, the
                // way the chat folder tabs drive it (`animatesProgress`). A tap's animation is the
                // bar's own (`MediaTabBar` wraps the write), and the pages follow it.
                MediaTabBar(titles: ["All Channels", "Following"],
                            selection: Binding(get: { tab }, set: { tab = $0 }),
                            progress: CGFloat(tab),
                            animatesProgress: true)
                    .padding(.bottom, 8)
                TabView(selection: Binding(get: { tab }, set: { v in
                    withAnimation(.spring(duration: 0.4)) { tab = v }
                })) {
                    TagPostsPage(loader: all, hostCid: hostCid, active: tab == 0,
                                 onOpen: onOpen, onTag: tagTapped, onShare: { sharing = $0 })
                        .tag(0)
                    TagPostsPage(loader: following, hostCid: hostCid, active: tab == 1,
                                 onOpen: onOpen, onTag: tagTapped, onShare: { sharing = $0 })
                        .tag(1)
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
            }
        }
        .background {
            ChatWallpaperBackground(cid: hostCid)
                .ignoresSafeArea()
        }
        .onChange(of: all.phase) { _, p in if p == .off { onClose() } }
        .onChange(of: following.phase) { _, p in if p == .off { onClose() } }
        .sheet(item: $sharing) { r in
            if let link = TagPosts.link(r) {
                let cid = r.cid, mid = r.id
                SendContactSheet(contactText: link, sourceCid: cid,
                                 postQuote: { QuoteStore.shared.start(cid: cid, mid: mid) { nil } })
            } else {
                SendContactSheet(contactText: "", forwardMessages: [r.message], sourceCid: r.cid)
            }
        }
    }

    private func tagTapped(_ t: String) {
        guard t != tag else { return }
        onTag(t)
    }

    /// The round glass X on the left, "#tag" in the middle and the exact count under it.
    private var header: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(tag)
                    .font(.system(size: 20, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if !locked, shown.phase == .ready, let n = shown.count {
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
    let onOpen: (ForwardSource) -> Void
    let onTag: (String) -> Void
    let onShare: (TagPostResult) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            TagResultsList(results: loader.results, hostCid: hostCid, dark: scheme == .dark,
                           onOpen: { r in if let f = r.source { onOpen(f) } },
                           onTag: onTag, onShare: onShare,
                           onNearEnd: { loader.loadMore() })
            // Shown at once (no fade in), gone in 0.2 s when the first page lands.
            if loader.phase == .loading && loader.results.isEmpty {
                TagPostsSkeleton(onWallpaper: WallpaperStore.shared.hasWallpaper(for: hostCid))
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

/// Post cards in the shape of results while the first page comes (owner 2026-11-21: the old solid
/// blocks were too dark and did not read as posts). Each card is a result bubble: the same left
/// inset, width (the share arrow's column kept free on the right) and 18 pt corners, wearing a
/// light see-through surface, with the in-bubble channel header (`TagHeaderMetrics`), a picture on
/// some, two lines of words, and the Reply row under a hairline. The inner shapes are a lighter tint
/// with the app's skeleton sweep (`SkeletonFill`'s band and timing) running over them.
private struct TagPostsSkeleton: View {
    var onWallpaper = false
    @Environment(\.colorScheme) private var scheme

    /// Media height per card; 0 = a text-only post.
    private static let media: [CGFloat] = [180, 0, 132, 220, 0, 160]
    /// The second, shorter line's share of the text width, per card.
    private static let shortLine: [CGFloat] = [0.55, 0.42, 0.62, 0.48, 0.7, 0.5]
    private static let radius: CGFloat = 18
    /// The channel post's cap: the row margin both sides and the 44 pt gap the share arrow sits in
    /// (`MessageRowLayout.bubble`, `b.wide`).
    private static let rightGap: CGFloat = 44

    var body: some View {
        let dark = scheme == .dark
        GeometryReader { g in
            let cardW = max(1, g.size.width - BubbleMetrics.rowMargin * 2 - Self.rightGap)
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Self.media.indices, id: \.self) { i in
                    card(i, width: cardW, dark: dark)
                }
            }
            .padding(.leading, BubbleMetrics.rowMargin)
            .padding(.top, 6)
            .frame(width: g.size.width, height: g.size.height, alignment: .topLeading)
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func card(_ i: Int, width: CGFloat, dark: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        let tint = dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
        return inner(i, width: width, ink: tint)
            // The sweep, sized by the card and cut to the same shapes.
            .overlay {
                SkeletonSweep(dark: dark)
                    .mask(alignment: .topLeading) { inner(i, width: width, ink: .white) }
            }
            .background {
                if onWallpaper {
                    shape.fill(Theme.receivedMaterial)
                        .overlay(shape.fill(dark ? Color.black.opacity(0.18) : Color.white.opacity(0.35)))
                } else {
                    shape.fill(Theme.received(dark))
                }
            }
            .overlay(shape.strokeBorder(Theme.bubbleRim(dark), lineWidth: BubbleMetrics.rimWidth))
            .clipShape(shape)
    }

    /// The card's insides drawn in one ink: header, picture, two lines, hairline, Reply row.
    private func inner(_ i: Int, width: CGFloat, ink: Color) -> some View {
        let m = TagHeaderMetrics.self
        let mediaH = Self.media[i]
        let textW = max(1, width - m.side * 2)
        return VStack(alignment: .leading, spacing: 0) {
            // Header: the 32 pt photo, name and time, the small Open capsule on the right.
            HStack(spacing: m.avatarGap) {
                Circle().fill(ink).frame(width: m.avatar, height: m.avatar)
                VStack(alignment: .leading, spacing: 6) {
                    Capsule().fill(ink).frame(width: min(120, textW * 0.4), height: 11)
                    Capsule().fill(ink).frame(width: min(64, textW * 0.22), height: 8)
                }
                Spacer(minLength: m.openGap)
                Capsule().fill(ink).frame(width: 54, height: m.openH)
            }
            .padding(.horizontal, m.side)
            .padding(.vertical, m.vPad)
            if mediaH > 0 {
                Rectangle().fill(ink).frame(width: width, height: mediaH)
            }
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(ink).frame(width: textW * 0.92, height: 11)
                Capsule().fill(ink).frame(width: textW * Self.shortLine[i], height: 11)
            }
            .padding(.horizontal, m.side)
            .padding(.top, 12)
            .padding(.bottom, 14)
            Rectangle().fill(ink).frame(width: width, height: 1 / 3)
            // The Reply row (44 pt, as `quoteBar`): icon, word, chevron.
            HStack(spacing: 10) {
                Circle().fill(ink).frame(width: 22, height: 22)
                Capsule().fill(ink).frame(width: 52, height: 11)
                Spacer(minLength: 0)
                Capsule().fill(ink).frame(width: 8, height: 12)
            }
            .padding(.horizontal, m.side)
            .frame(width: width, height: 44)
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

/// "From" above a result whose bubble cannot hold the channel row (a sticker, a big emoji): the
/// channel's small rounded-square picture, its name, its tick and the time.
private struct TagFromLine: View {
    let result: TagPostResult

    var body: some View {
        HStack(spacing: 6) {
            AvatarView(name: result.name, photoUrl: result.photoUrl, size: 22)
                .avatarSquircle(true)
            Text(result.name)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
            if result.verified {
                Image(uiImage: TagPosts.tick)
                    .frame(width: 13, height: 13)
            }
            Text("· " + ActivityTime.listTime(result.message.createdAt.timeIntervalSince1970 * 1000))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .liquidGlass(Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
    }
}

// MARK: - The list (the real channel rows)

private struct TagResultsList: UIViewRepresentable {
    let results: [TagPostResult]
    let hostCid: String
    let dark: Bool
    let onOpen: (TagPostResult) -> Void
    let onTag: (String) -> Void
    let onShare: (TagPostResult) -> Void
    let onNearEnd: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UICollectionView {
        let layout = UICollectionViewFlowLayout()
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = UIEdgeInsets(top: 0, left: 0, bottom: 14, right: 0)
        let cv = UICollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.allowsSelection = false
        cv.alwaysBounceVertical = true
        cv.contentInset = UIEdgeInsets(top: 6, left: 0, bottom: 24, right: 0)
        cv.register(MessageRowCell.self, forCellWithReuseIdentifier: MessageRowCell.reuseId)
        cv.register(UICollectionViewCell.self, forCellWithReuseIdentifier: Coordinator.fromId)
        cv.dataSource = context.coordinator
        cv.delegate = context.coordinator
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.tapped(_:)))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        cv.addGestureRecognizer(tap)
        context.coordinator.cv = cv
        return cv
    }

    func updateUIView(_ cv: UICollectionView, context: Context) {
        let c = context.coordinator
        c.onOpen = onOpen
        c.onTag = onTag
        c.onShare = onShare
        c.onNearEnd = onNearEnd
        c.update(results: results, hostCid: hostCid, dark: dark)
    }

    @MainActor
    final class Coordinator: NSObject, UICollectionViewDataSource, UICollectionViewDelegateFlowLayout,
                             UIGestureRecognizerDelegate, MessageRowCellDelegate {
        static let fromId = "TagFromCell"
        static let fromHeight: CGFloat = 34

        weak var cv: UICollectionView?
        var onOpen: (TagPostResult) -> Void = { _ in }
        var onTag: (String) -> Void = { _ in }
        var onShare: (TagPostResult) -> Void = { _ in }
        var onNearEnd: () -> Void = {}

        private var results: [TagPostResult] = []
        private var hostCid = ""
        private var dark = false
        /// Built once per post for the width and appearance they were drawn at.
        private var drawn: [String: (model: MessageRowModel, plan: RowPlan)] = [:]
        private var drawnWidth: CGFloat = 0
        private var drawnDark = false

        private var observing = false

        /// Rebuilds the drawn rows and reloads the ones that now look different (a card's
        /// skeleton bars becoming the card). Rows not drawn yet build fresh when they show.
        @objc private func cardsChanged() {
            guard let cv, !drawn.isEmpty else { return }
            let width = drawnWidth
            var changed: [IndexPath] = []
            for (i, r) in results.enumerated() {
                guard let old = drawn[r.id] else { continue }
                drawn[r.id] = nil
                guard let fresh = row(r, width: width) else { continue }
                if fresh.model != old.model {
                    changed.append(IndexPath(item: 1, section: i))
                } else {
                    drawn[r.id] = old
                }
            }
            guard !changed.isEmpty else { return }
            UIView.performWithoutAnimation {
                cv.reloadItems(at: changed)
                cv.collectionViewLayout.invalidateLayout()
            }
        }

        func update(results new: [TagPostResult], hostCid: String, dark: Bool) {
            let oldIds = results.map(\.id)
            let newIds = new.map(\.id)
            if !observing {
                // A quoted post's card (and a group card) lands after the row was drawn as loading
                // bars: redraw the rows whose look changed, as the chat does. A selector observer
                // goes away with the coordinator by itself.
                observing = true
                NotificationCenter.default.addObserver(self, selector: #selector(cardsChanged),
                                                       name: .groupCardsChanged, object: nil)
            }
            let restyled = dark != self.dark || hostCid != self.hostCid
            self.hostCid = hostCid
            self.dark = dark
            guard restyled || oldIds != newIds else { return }
            results = new
            if restyled { drawn = [:] }
            guard let cv else { return }
            // Pages land at the end: add them without disturbing the rows already on screen.
            if !restyled, !oldIds.isEmpty, newIds.count > oldIds.count, Array(newIds.prefix(oldIds.count)) == oldIds {
                let added = IndexSet(oldIds.count..<newIds.count)
                UIView.performWithoutAnimation { cv.insertSections(added) }
            } else {
                cv.reloadData()
            }
        }

        // MARK: Drawing a post

        private func row(_ r: TagPostResult, width: CGFloat) -> (model: MessageRowModel, plan: RowPlan)? {
            if drawnWidth != width || drawnDark != dark {
                drawn = [:]
                drawnWidth = width
                drawnDark = dark
            }
            if let d = drawn[r.id] { return d }
            let blur = WallpaperBlur.state(for: hostCid, dark: dark, frame: WallpaperBlur.windowFrame)
            let name = r.name
            let ctx = MessageRowContext(
                me: AuthService.shared.uid ?? "", cid: r.cid, isGroup: true, isChannel: true,
                channelTitle: name, channelVerified: r.verified,
                channelReactionsOn: false, channelCanReact: false,
                dark: dark, selecting: false, wasSelecting: false, selectedIds: [],
                highlightId: nil, firstUnreadId: nil, chatColor: nil,
                onWallpaper: WallpaperStore.shared.hasWallpaper(for: hostCid), wallpaperBlur: blur,
                otherLastReadMillis: 0, iBlocked: false,
                searchTerm: "",
                nameFor: { _ in name }, avatarFor: { _ in nil },
                resolveOriginal: { _ in nil })
            guard var model = MessageRowModelBuilder.model(
                for: r.message, at: 0, ctx: ctx, isFirstInCluster: true, isLastInCluster: true,
                dateHeader: nil, topSpacing: 0) else { return nil }
            // The channel's row goes INSIDE the post, at the top of its bubble (owner 2026-11-21,
            // design "N2"), in place of the line that floated above it. It replaces the channel's
            // in-bubble name too. A post with no bubble to hold it (a sticker, a big emoji) keeps
            // the old line above (`hasPill`).
            if case .bubble(var b) = model.content {
                b.tagHeader = TagHeaderChrome(
                    name: name, photoUrl: r.photoUrl, verified: r.verified,
                    time: ActivityTime.listTime(r.message.createdAt.timeIntervalSince1970 * 1000))
                if MessageRowLayout.holdsTagHeader(b) {
                    b.sender = nil
                    model.content = .bubble(b)
                }
            }
            let plan = MessageRowLayout.plan(model, width: width)
            drawn[r.id] = (model, plan)
            return (model, plan)
        }

        /// Whether this post still needs the old line above it: only when its bubble cannot hold
        /// the channel row (a sticker, a big emoji).
        private func hasPill(_ r: TagPostResult, width: CGFloat) -> Bool {
            guard let d = row(r, width: max(1, width)), case .bubble(let b) = d.model.content else { return true }
            return b.tagHeader == nil || !MessageRowLayout.tagInBubble(b)
        }

        // MARK: Data source

        func numberOfSections(in collectionView: UICollectionView) -> Int { results.count }

        func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 2 }

        func collectionView(_ collectionView: UICollectionView,
                            cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
            let r = results[indexPath.section]
            if indexPath.item == 0 {
                let cell = collectionView.dequeueReusableCell(withReuseIdentifier: Self.fromId, for: indexPath)
                cell.backgroundConfiguration = .clear()
                // Empty when the channel row is inside the post (the usual case).
                if hasPill(r, width: collectionView.bounds.width) {
                    cell.contentConfiguration = UIHostingConfiguration { TagFromLine(result: r) }
                        .margins(.all, 0)
                } else {
                    cell.contentConfiguration = nil
                }
                return cell
            }
            let cell = collectionView.dequeueReusableCell(withReuseIdentifier: MessageRowCell.reuseId,
                                                          for: indexPath)
            if let rowCell = cell as? MessageRowCell, let d = row(r, width: collectionView.bounds.width) {
                rowCell.delegate = self
                rowCell.configure(d.model, plan: d.plan, cid: r.cid)
            }
            return cell
        }

        func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout,
                            sizeForItemAt indexPath: IndexPath) -> CGSize {
            let w = max(1, collectionView.bounds.width)
            guard results.indices.contains(indexPath.section) else { return CGSize(width: w, height: 1) }
            if indexPath.item == 0 {
                // 1pt, not 0, when the row is inside the post: the flow layout is kept away from
                // zero-height items. The section's 14pt gap below each post stays as it was.
                return CGSize(width: w, height: hasPill(results[indexPath.section], width: w) ? Self.fromHeight : 1)
            }
            let h = row(results[indexPath.section], width: w)?.plan.height ?? 1
            return CGSize(width: w, height: max(1, h))
        }

        func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell,
                            forItemAt indexPath: IndexPath) {
            (cell as? MessageRowCell)?.setOnScreen(true)
            if indexPath.section >= results.count - 4 { onNearEnd() }
        }

        func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell,
                            forItemAt indexPath: IndexPath) {
            (cell as? MessageRowCell)?.setOnScreen(false)
        }

        // MARK: A tap on a result

        func gestureRecognizer(_ g: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

        /// Anywhere on a result that is not one of the row's own buttons (a link, a tag, the share
        /// button, the Reply row...) opens the post. The row's own taps are the cell's.
        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let cv, g.state == .ended else { return }
            let p = g.location(in: cv)
            guard let ip = cv.indexPathForItem(at: p), results.indices.contains(ip.section) else { return }
            if ip.item == 1, let cell = cv.cellForItem(at: ip) as? MessageRowCell,
               cell.hasTapAction(at: p, in: cv) { return }
            onOpen(results[ip.section])
        }

        private func result(_ cell: MessageRowCell) -> TagPostResult? {
            guard let cv, let ip = cv.indexPath(for: cell), results.indices.contains(ip.section) else { return nil }
            return results[ip.section]
        }

        private func open(_ cell: MessageRowCell) {
            if let r = result(cell) { onOpen(r) }
        }

        // MARK: MessageRowCellDelegate

        func rowCell(_ cell: MessageRowCell, didTapLink url: URL) {
            if let t = TagPosts.tag(from: url) { onTag(t); return }
            if let s = url.scheme?.lowercased(), s == "http" || s == "https" {
                WebLink.open(url)
            } else {
                UIApplication.shared.open(url)
            }
        }
        func rowCell(_ cell: MessageRowCell, didTapQuoteJumpTo id: String) { open(cell) }
        func rowCell(_ cell: MessageRowCell, didTapStoryQuote id: String) { open(cell) }
        func rowCellDidTapMedia(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapPill(_ cell: MessageRowCell) { open(cell) }
        func rowCell(_ cell: MessageRowCell, didTapAlbumTile index: Int) { open(cell) }
        func rowCellDidTapFile(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapStoryReply(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidToggleVoice(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapLinkCard(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapLinkProfile(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapCallJoin(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapLocation(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapPollResults(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapQuotes(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapForwardSource(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapContactCard(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapContactMessage(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapReactions(_ cell: MessageRowCell) { open(cell) }
        func rowCellDidTapShare(_ cell: MessageRowCell) {
            if let r = result(cell) { onShare(r) }
        }
        func rowCellDidTapRetry(_ cell: MessageRowCell) {}
        func rowCellFailMenuItems(_ cell: MessageRowCell) -> [UIMenuElement] { [] }
        func rowCellDidTapCancelUpload(_ cell: MessageRowCell) {}
        func rowCellDidToggleSelection(_ cell: MessageRowCell) {}
        func rowCell(_ cell: MessageRowCell, didTapSender uid: String) { open(cell) }
        func rowCellDidTapCallRow(_ cell: MessageRowCell) {}
        func rowCellDidTapPinNotice(_ cell: MessageRowCell, jumpTo id: String) {}
        func rowCell(_ cell: MessageRowCell, didTapNoticeAction id: String) {}
    }
}
