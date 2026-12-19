import SwiftUI

// ⛔ THE PROFILE'S SHARED CONTENT AS TABS ON THE PAGE (owner 2026-12-08, his screenshot: "build all
// profiles this UI, groups, channels and chats, like this UI tabs ... only show @nan").
// The icon capsule (Media, GIFs, Voice, Files, Links) right under the about card, with the chosen
// tab's content on the page itself: a three-column grid for Media and GIFs, a list for the rest.
// No "All Media" title. A tab's items past the first screenful open the full gallery.
//
// ⛔ ONLY @nan SEES IT (`ProfileTabsGate`); everyone else keeps the All Media strip
// (`ProfileMediaCard`). The lists follow the gallery's own rules (`MediaGalleryView.makeDerived`):
// no view-once photos or notes, no articles, nothing hidden or deleted for me.

/// Who gets the tabbed profile: the two owners' accounts (2026-12-09: both owners always see the same).
enum ProfileTabsGate {
    static let users: Set<String> = [
        "SVf0zxDVZzO8oLbGvM150QWgIWd2",   // @nan (was @v)
        "a74hUgOoNYOmxMDoNCWI4nO81xH3",   // @kream
    ]
    /// The panel's "New profile design" row decides once it has a rule; until then only the owners.
    static var isOn: Bool {
        FeatureRollout.ruleForMe(.profileTabs) ?? users.contains(AuthService.shared.uid ?? "")
    }
}

struct ProfileTabsSection: View {
    let cid: String
    /// The page's media while the full list loads (the strip's own list), so the grid has tiles
    /// on the first frame.
    let seedMedia: [Message]
    var cardColor: Color = Color(uiColor: .secondarySystemGroupedBackground)
    let onOpen: (Message) -> Void
    let onSeeAll: () -> Void
    /// A person's page (owner 2026-12-19: "Groups in Common ... make it the first tab like the
    /// reference app"): the groups list, shown as the first tab. Nil = no Groups tab.
    var groups: AnyView? = nil
    /// The page's bar title while this bar is pinned under it (owner 2026-12-19: "after scroll the
    /// top header uses blur and All Media text", the reference app's). Nil = not pinned.
    var pinnedTitle: Binding<String?> = .constant(nil)
    /// A tab was tapped: the page scrolls this section to the top (owner 2026-12-19: "when I tap
    /// the tabs scroll up the page"). The page owns the scroll, so it does the scrolling.
    var onPick: (() -> Void)? = nil

    /// The id the page scrolls to.
    static let scrollID = "profileTabs"

    enum Tab: Int, CaseIterable {
        case groups, media, gifs, voice, files, links
        var icon: String {
            switch self {
            case .groups: return "ic_gs_group_type"
            case .media: return "ic_photo"
            case .gifs: return "ic_sticker"
            case .voice: return "ic_tab_voice"
            case .files: return "ic_tab_file"
            case .links: return "ic_link"
            }
        }
        var label: String {
            switch self {
            case .groups: return "Groups"
            case .media: return "Media"
            case .gifs: return "GIFs"
            case .voice: return "Voice"
            case .files: return "Files"
            case .links: return "Links"
            }
        }
        var empty: String {
            switch self {
            case .groups: return ""
            case .media: return "No photos or videos yet."
            case .gifs: return "No GIFs yet."
            case .voice: return "No voice messages yet."
            case .files: return "No files yet."
            case .links: return "No links yet."
            }
        }
    }

    struct Lists: Equatable {
        var media: [Message] = []
        var gifs: [Message] = []
        var voice: [Message] = []
        var files: [Message] = []
        var links: [Message] = []
        func items(_ t: Tab) -> [Message] {
            switch t {
            case .groups: return []
            case .media: return media
            case .gifs: return gifs
            case .voice: return voice
            case .files: return files
            case .links: return links
            }
        }
        static func == (a: Lists, b: Lists) -> Bool {
            a.media.map(\.id) == b.media.map(\.id) && a.gifs.map(\.id) == b.gifs.map(\.id)
                && a.voice.map(\.id) == b.voice.map(\.id) && a.files.map(\.id) == b.files.map(\.id)
                && a.links.map(\.id) == b.links.map(\.id)
        }
    }

    @State private var picked: Tab?
    @State private var lists: Lists?

    /// The tabs this page has, in order: Groups first on a person's page.
    private var tabs: [Tab] { groups == nil ? Tab.allCases.filter { $0 != .groups } : Tab.allCases }
    private var tab: Tab { picked ?? tabs[0] }

    /// The bar's height (owner 2026-12-19: 44 pt).
    static let barHeight: CGFloat = 44

    /// Tiles on the page before "See All" (ten rows of three).
    static let gridMax = 30
    /// Rows on the page before "See All".
    static let listMax = 20

    /// ⛔ THE BAR STAYS UNDER THE HEADER WHILE THE TAB SCROLLS (owner 2026-12-19: it went up under
    /// the status bar; the reference app pins it). A pinned section header does that.
    ///
    /// ⛔ PINNED = THE BAR LEFT ITS OWN PLACE. A zero-height mark sits where the bar starts; once
    /// the page scrolls past it the pinned bar stays below the nav bar while the mark goes on up,
    /// and the gap between them is how the page knows to blur its bar and show the title.
    var body: some View {
        LazyVStack(spacing: 12, pinnedViews: [.sectionHeaders]) {
            Section {
                // Room under the bar so a short tab can still bring it to the top (the reference
                // app pads the same way); the page scrolls there on a tap.
                content.frame(minHeight: 560, alignment: .top)
            } header: {
                tabBar.padding(.vertical, 6)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { barY = $0; updatePinned() }
            }
        }
        .background(alignment: .top) {
            Color.clear.frame(height: 0)
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { markY = $0; updatePinned() }
        }
        .onChange(of: tab) { _, _ in updatePinned() }
        .onDisappear { pinnedTitle.wrappedValue = nil }
        .task(id: cid) { await load() }
    }

    @State private var barY: CGFloat = 0
    @State private var markY: CGFloat = 0

    /// The title the page's bar shows while this bar is pinned.
    private var barTitle: String { tab == .groups ? "Groups in Common" : "All Media" }

    private func updatePinned() {
        let t: String? = barY - markY > 8 ? barTitle : nil
        if pinnedTitle.wrappedValue != t { pinnedTitle.wrappedValue = t }
    }

    // MARK: The capsule

    /// The folder tabs' liquid bar with icons (owner 2026-12-19: "like exactly folder tabs").
    private var tabBar: some View {
        let list = tabs
        let index = list.firstIndex(of: tab) ?? 0
        return MediaTabBar(titles: list.map(\.label),
                           selection: Binding(get: { index }, set: { i in
                               if list.indices.contains(i) { picked = list[i]; onPick?() }
                           }),
                           progress: CGFloat(index),
                           animatesProgress: true,
                           icons: list.map(\.icon),
                           height: Self.barHeight,
                           sideInset: 0)
    }

    // MARK: The chosen tab

    @ViewBuilder private var content: some View {
        if tab == .groups, let groups {
            groups
        } else {
            mediaContent
        }
    }

    @ViewBuilder private var mediaContent: some View {
        let items = (lists?.items(tab)) ?? (tab == .media ? seedMedia : [])
        if items.isEmpty {
            if lists == nil {
                ProgressView().frame(maxWidth: .infinity).padding(.vertical, 28)
            } else {
                Text(tab.empty)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.vertical, 28)
            }
        } else {
            switch tab {
            case .media, .gifs: grid(items)
            case .voice, .files, .links: list(items)
            case .groups: EmptyView()   // drawn from `groups`, never here
            }
            if items.count > (tab == .media || tab == .gifs ? Self.gridMax : Self.listMax) {
                Button { onSeeAll() } label: {
                    HStack(spacing: 4) {
                        Text("See All").font(.subheadline.weight(.semibold))
                        Image(systemName: "chevron.right").font(.footnote.weight(.bold))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity).frame(height: 44)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func grid(_ items: [Message]) -> some View {
        let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)
        return LazyVGrid(columns: cols, spacing: 2) {
            ForEach(items.prefix(Self.gridMax)) { m in
                tile(m)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    @ViewBuilder private func tile(_ m: Message) -> some View {
        let url = m.imageUrl ?? m.thumbUrl
        Color.primary.opacity(0.07)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let url {
                    SecureImageView(imageUrl: url, enc: m.isGif ? nil : (m.imageUrl != nil ? m.enc : m.thumbEnc), cid: cid)
                }
            }
            .overlay(alignment: .topTrailing) {
                if m.isVideo {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .bold)).foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.4), radius: 2)
                        .padding(7)
                }
            }
            .clipped()
            .contentShape(Rectangle())
            .modifier(MediaRectReporter(id: m.id, scope: .profile))
            .onTapGesture {
                guard let url else { return }
                if m.isGif { onSeeAll(); return }
                MediaOpen.flyOrPresent(imageUrl: url, rectKey: MediaOpenRects.key(.profile, m.id),
                                       present: { MediaPresentGate.present { onOpen(m) } })
            }
            .accessibilityLabel(m.isVideo ? "Video" : m.isGif ? "GIF" : "Photo")
    }

    private func list(_ items: [Message]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.prefix(Self.listMax).enumerated()), id: \.element.id) { i, m in
                Button { onSeeAll() } label: { row(m) }
                    .buttonStyle(.plain)
                if i < min(items.count, Self.listMax) - 1 {
                    Divider().padding(.leading, 64)
                }
            }
        }
        .profileSurface(plain: cardColor)
    }

    private func row(_ m: Message) -> some View {
        HStack(spacing: 12) {
            Image(tab.icon).renderingMode(.template).resizable().scaledToFit()
                .frame(width: 20, height: 20)
                .foregroundStyle(.primary)
                .frame(width: 38, height: 38)
                .background(Circle().fill(Color.primary.opacity(0.1)))
            VStack(alignment: .leading, spacing: 2) {
                Text(title(m)).font(.body).lineLimit(1).foregroundStyle(.primary)
                Text(subtitle(m)).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
    }

    private func title(_ m: Message) -> String {
        switch tab {
        case .voice:
            let s = Int((m.duration ?? 0).rounded())
            return "Voice message · \(s / 60):" + String(format: "%02d", s % 60)
        case .files:
            return m.fileName?.isEmpty == false ? m.fileName! : "File"
        case .links:
            if let u = MediaGalleryView.firstURL(in: m.text) { return u.host ?? u.absoluteString }
            return m.text
        default:
            return ""
        }
    }

    private func subtitle(_ m: Message) -> String {
        let date = m.createdAt.formatted(date: .abbreviated, time: .omitted)
        if tab == .files, let size = m.fileSize, size > 0 {
            return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) + " · " + date
        }
        if tab == .links, let u = MediaGalleryView.firstURL(in: m.text) {
            return u.absoluteString
        }
        return date
    }

    // MARK: Loading

    private func load() async {
        guard let all = await ChatService.galleryContent(cid) else {
            if lists == nil { lists = Lists(media: seedMedia) }
            return
        }
        let made = Self.makeLists(all, cid: cid)
        if made != lists { lists = made }
    }

    /// The gallery's own filters (`MediaGalleryView.makeDerived`), newest first.
    static func makeLists(_ every: [Message], cid: String) -> Lists {
        let all = every.filter { !$0.isArticle }
        func newest(_ xs: [Message]) -> [Message] {
            xs.enumerated().sorted { a, b in
                if a.element.createdAt != b.element.createdAt { return a.element.createdAt > b.element.createdAt }
                return a.offset < b.offset
            }.map(\.element)
        }
        var l = Lists()
        let expanded = all.flatMap { $0.expandedGalleryItems(cid: cid) }.filter { !MediaGalleryView.isGone($0) }
        l.media = newest(expanded.filter { ($0.isImage || $0.isVideo) && !$0.isGif && !$0.viewOnce })
        let kept = all.filter { !MediaGalleryView.isGone($0) }
        l.gifs = newest(kept.filter { $0.isGif })
        l.voice = newest(kept.filter { $0.isAudio && !$0.viewOnce })
        l.files = newest(kept.filter { $0.isFile })
        l.links = newest(kept.filter { !$0.isImage && !$0.isVideo && !$0.isGif && !$0.isAudio && !$0.isFile
                                       && MediaGalleryView.firstURL(in: $0.text) != nil })
        return l
    }
}
