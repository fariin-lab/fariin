import SwiftUI
import UIKit
import Observation

// "Go to Chat" event: the open ThreadView for `cid` pops back to itself (out of the profile/gallery
// push) and scrolls to + flashes `messageId`. The standard behavior â€” return to the conversation at
// that message, not open a duplicate chat.
struct GoToMessage { let cid: String; let messageId: String }
extension Notification.Name { static let goToMessage = Notification.Name("goToMessage") }

// Process-lifetime cache of each conversation's gallery content, kept OUTSIDE the view so it survives
// every open/close of "See All Media" â€” a stability trick (the gallery model is retained and only
// loaded once; reopen renders the cached sections synchronously with no spinner). @MainActor so the
// SwiftUI views that read/write it stay data-race free.
@MainActor enum GalleryCache {
    static var store: [String: [Message]] = [:]
    /// 2026-10-17: these are decrypted messages and nothing cleared them on sign-out; SessionWipe does
    /// now, together with the disk copy (GalleryDiskCache).
    static func removeAll() {
        store = [:]
        GalleryDiskCache.shared.removeAll()
    }
    /// What the page can paint on its first frame: memory first, then the disk copy from the last
    /// run (seeded into memory so the disk is read once per chat per launch).
    static func seed(_ cid: String) -> [Message]? {
        if let m = store[cid] { return m }
        guard let disk = GalleryDiskCache.shared.load(cid) else { return nil }
        store[cid] = disk
        return disk
    }
}

// Full-screen shared-content gallery, PUSHED (not a sheet). An "All Media" header with a live
// photo/video count and a filter button, then five tabs â€” Media, Files, Voice, Links, GIFs â€” with
// time-grouped sections, long-press context menus, and a selection mode with a bottom Share / count /
// Delete toolbar.
struct MediaGalleryView: View {
    let cid: String
    let title: String
    let photoUrl: String?
    /// Set by a caller that knows the chat is a group while it is not in my chat list (a visitor's
    /// public group page). nil = ask the chat list. See `senderFaces`.
    let groupHint: Bool?
    /// Audit 2026-11-26 (A34): what Go to Chat does, given the message id, when the screen that
    /// opened this gallery has no chat for `cid` underneath (a profile from Calls, a story, a group
    /// member...). nil: the `.goToMessage` post, for the chat this gallery sits on.
    var onGoToChat: ((String) -> Void)? = nil
    /// A channel's articles (owner 2026-12-03): the Articles tab, last in the bar, shown only while
    /// `ChannelArticlesModel.showsTab` holds. nil everywhere but a channel's info page.
    let articles: ChannelArticlesModel?

    enum Tab: Hashable, CaseIterable {
        case media, files, voice, links, gifs, articles
        var label: String {
            switch self {
            case .media: return "Media"
            case .files: return "Files"
            case .voice: return "Voice"
            case .links: return "Links"
            case .gifs:  return "GIFs"
            case .articles: return "Articles"
            }
        }
    }

    /// The tabs in the bar and the pager: Articles only for a channel that has some (or that I can
    /// write in). A chat or a channel without articles gets the five tabs it always had.
    private var shownTabs: [Tab] {
        let withArticles = articles?.showsTab(me: AuthService.shared.uid ?? "") ?? false
        return Tab.allCases.filter { $0 != .articles || withArticles }
    }
    enum MediaFilter: Hashable { case all, photos, videos }

    @State private var all: [Message] = []
    @State private var loaded = false
    @State private var tab: Tab = .media
    /// How far the pager has travelled, in PAGE UNITS — 0 is Media at rest, 1.5 is halfway between
    /// Files and Voice. Written every frame of a drag and read by the tab bar, which is the whole of
    /// "the page and the indicator are one gesture". See `content`.
    ///
    /// ⛔ AN OBJECT, READ ONLY BY THE BAR — owner, 2026-09-26, "All Media swiping pages looks
    /// laggy". As plain `@State` on this view, a write every frame of the drag re-ran this WHOLE
    /// body every frame: all five pages, `mediaItems` re-expanding and re-filtering every message,
    /// the header counts filtering it again. Held in an `@Observable` box and read only inside
    /// `LiveTabBar`, a frame's write invalidates the bar and nothing else.
    @State private var tabProgress = PagerProgress()
    @State private var mediaFilter: MediaFilter = .all
    @State private var selecting = false
    @State private var preparingShare = false   // Share tapped, items not ready yet (see shareSelected)
    @State private var selection = Set<String>()
    @State private var viewerImage: Message?
    @State private var viewerVideo: Message?
    // The grid's visible region (global coords) â€” the drag-close lands CLIPPED through it, so a copy
    // flying home to a tile near the top slides behind the All Media header exactly like the chat's
    // close slides behind the chat header (user report: the gallery close felt different).
    @State private var gridFrame: CGRect = .zero
    @State private var sharingBlocked = false   // the chat turns saving off; Share says so
    @State private var confirmDelete = false
    @State private var deleteFailed = false   // 2026-09-24 fix-all #233
    @State private var shareFailed = false    // 2026-10-06: nothing in the selection could be prepared
    /// The file being downloaded to open (owner 2026-11-13: a tap opens the file, not the chat).
    @State private var openingFile: String?
    @State private var fileOpenFailed = false
    /// No Saving on: the file opens in our own pages with Share hidden, never Apple's preview (bug hunt J-9).
    @State private var restrictedFile: PreviewFile?
    @State private var restrictedPDF: PDFDocWrap?
    /// Photos of senders who are not in the group's own `photos` map (left the group, or I am a
    /// visitor), read once per open through `ProfileStore`. uid -> url; "" = read, no photo to show.
    @State private var outsiderPhotos: [String: String] = [:]
    /// The chat as the chat list held it when the page opened (refreshed by `loadOutsiderPhotos`),
    /// and whether it is a plain group. STATE, not a live read in `body`: a live read would redraw
    /// this page on every message in every chat, since each one moves the chat list.
    @State private var faceConv: Conversation?
    @State private var isPlainGroup = false

    @Environment(\.colorScheme) private var scheme
    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue

    /// ⛔ WHAT THE PHONE IS SET TO — asked of the phone, not of the environment.
    ///
    /// `scheme` above cannot answer this. It reports what this view INHERITED, and this view is
    /// pushed from the profile, which pins its whole subtree to dark by the owner's standing rule.
    /// So on a light-mode phone `scheme` says dark here, and everything drawn from it comes out
    /// white on a white page: the title gone entirely, the count a ghost, white glyphs in the bar
    /// (his screenshot).
    ///
    /// The previous attempt at this was `.toolbarColorScheme(nil)`, and nil means "follow the
    /// environment" — it asked the same question of the same liar and got the same answer, which
    /// is why the bar never changed.
    ///
    /// The app's own setting is the authority: Light and Dark answer outright, System defers to the
    /// window's trait, which no SwiftUI subtree override can reach.
    /// The two UIKit bar helpers behind the page (see where `body` mounts them).
    private var barHelpers: some View {
        let style: UIUserInterfaceStyle = pageScheme == .dark ? .dark : .light
        return ZStack {
            NavBarNoHairline()
            NavBarStyle(style: style)
        }
        // Re-ask the phone when the page appears and every time the app comes back to the front,
        // which is the moment after any appearance switch made in Control Centre or in Settings.
        .onAppear { phoneStyle = Self.phoneStyleNow() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            phoneStyle = Self.phoneStyleNow()
        }
    }

    /// What the phone is set to, held as state so the page redraws when it changes (owner,
    /// 2026-10-07: after a dark/light switch the title sat black on a black page and the bar kept
    /// its light track). A plain computed read could not follow the switch: nothing in this subtree
    /// changes when the phone's style does, because the profile pins the scheme, so the body was
    /// never asked again. Refreshed by `barHelpers`.
    @State private var phoneStyle: UIUserInterfaceStyle = MediaGalleryView.phoneStyleNow()

    /// The key window's trait, from whichever scene is up. The old read asked only a
    /// `.foregroundActive` scene, and during a Control Centre switch the app is `.foregroundInactive`,
    /// so it found nothing and answered "light" on a dark phone. Any connected scene answers now.
    private static func phoneStyleNow() -> UIUserInterfaceStyle {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
        if let style = scene?.keyWindow?.traitCollection.userInterfaceStyle, style != .unspecified { return style }
        if let style = scene?.windows.first?.traitCollection.userInterfaceStyle, style != .unspecified { return style }
        return scene?.traitCollection.userInterfaceStyle ?? .light
    }

    private var pageScheme: ColorScheme {
        if let fixed = AppAppearance(rawValue: appearanceRaw)?.colorScheme { return fixed }
        return phoneStyle == .dark ? .dark : .light
    }
    @Environment(\.dismiss) private var dismiss
    // Same zoom hero as the profile photo / chat bubbles: the viewer grows out of the tapped
    // tile and the drag-down close shrinks back into it.
    private var dark: Bool { pageScheme == .dark }
    private let cols = Array(repeating: GridItem(.flexible(), spacing: 2), count: 4)

    // MARK: - Derived lists (gifs get their own tab, so they're excluded from Media)

    // Albums expanded into their individual photos/videos (user report: a single photo showed in All
    // Media, a multi-photo album never did â€” `isAlbum` messages fell through the image/video filter).
    // The synthetic "<messageId>-<index>" ids match the chat's album tile registry, so the fly-open and
    // the drag-close landing resolve real geometry.
    /// ⚠️ A MESSAGE DELETED FOR ME IS GONE FROM HERE TOO, and it never used to be. `HiddenMessages`
    /// is the chat's local hide list, and this screen had never consulted it — so "Delete for me" in
    /// the conversation removed the bubble and left the photograph sitting in All Media, which is
    /// the same hole view-once had before 2026-08-11. It is also what makes the split delete below
    /// possible at all.
    // ⛔ EVERY LIST ON THIS SCREEN IS COMPUTED ONCE PER CHANGE, NOT ONCE PER RENDER — owner,
    // 2026-09-27: "All Media still lags when I swipe, only when there are many images, files and
    // voices". Each of these used to be a computed property, and the body re-ran on every render:
    // the page flips `tab` at the midpoint of a swipe, and that one render re-expanded every
    // album, re-checked the hidden list for every message, filtered the whole chat six ways
    // (several of them more than once, via the counts and `currentItems`), and regrouped the
    // grid by date, building four DateFormatters to do it. All of it scaled with the number of
    // messages, in the frame under the finger. Now `rebuildDerived()` does it when `all` or the
    // Show filter changes, and a render only reads arrays.
    private struct Derived {
        var expandedAll: [Message] = []
        var allMediaItems: [Message] = []
        var mediaItems: [Message] = []
        var mediaSections: [(title: String, items: [Message])] = []
        var gifItems: [Message] = []
        var gifSections: [(title: String, items: [Message])] = []
        var voiceItems: [Message] = []
        var fileItems: [Message] = []
        var linkItems: [Message] = []
        var photoCount = 0
        var videoCount = 0
        /// Everyone who sent a tile in the Media or GIFs grid, sorted, for `loadOutsiderPhotos`.
        var senderUids: [String] = []
    }
    @State private var derived = Derived()

    /// 2026-10-17: the cached gallery goes into the page's STATE here, before the first frame. Seeding
    /// it in `.task` came one frame late: the first frame was already the loading state, and that
    /// frame is the flash the owner saw on reopen. `derived` is built here too, for the same reason.
    init(cid: String, title: String, photoUrl: String?, isGroup: Bool? = nil,
         onGoToChat: ((String) -> Void)? = nil, articles: ChannelArticlesModel? = nil) {
        self.cid = cid
        self.articles = articles
        self.title = title
        self.photoUrl = photoUrl
        self.groupHint = isGroup
        self.onGoToChat = onGoToChat
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
        _faceConv = State(initialValue: conv)
        _isPlainGroup = State(initialValue: Self.plainGroup(cid, conv, hint: isGroup))
        if let cached = GalleryCache.seed(cid) {
            let shown = cached.filter { !Self.isGone($0) }
            _all = State(initialValue: shown)
            _loaded = State(initialValue: true)
            _derived = State(initialValue: Self.makeDerived(shown, filter: .all, cid: cid))
        } else if let local = ThreadMessageCache.shared.memoryMessages(for: cid) {
            // Loading audit 2026-11-17: no gallery kept yet, but the chat's messages are in memory
            // (it was just open). Drawn from them, newest first like `galleryContent`, the way the
            // profile's media strip is; the server's answer replaces them in `.task`.
            let shown = local.reversed().filter { !Self.isGone($0) && !$0.predatesThisDevice }
            let d = Self.makeDerived(Array(shown), filter: .all, cid: cid)
            if d.allMediaItems.count + d.gifItems.count + d.voiceItems.count
                + d.fileItems.count + d.linkItems.count > 0 {
                _all = State(initialValue: Array(shown))
                _loaded = State(initialValue: true)
                _derived = State(initialValue: d)
            }
        }
    }

    private func rebuildDerived() {
        derived = Self.makeDerived(all, filter: mediaFilter, cid: cid)
    }

    /// `all` and the lists built from it, changed in ONE step, so a caller's `withAnimation` covers
    /// the grid too: tiles that stay move to their new places, new ones fade in, removed ones fade
    /// out (the reference app animates its media grid the same way). This replaced an
    /// `onChange(of: all)` that rebuilt a frame later, outside any animation, which is why every
    /// change used to jump. Every write to `all` after `init` goes through here.
    private func replaceAll(_ new: [Message]) {
        all = new
        rebuildDerived()
    }

    /// The Show filter, with the grid rebuilt in the same animation (see `replaceAll`).
    private func setFilter(_ f: MediaFilter) {
        guard f != mediaFilter else { return }
        withAnimation(Self.gridMove) {
            mediaFilter = f
            rebuildDerived()
        }
    }

    /// How the grid moves when its contents change after the first frame: a short snappy spring,
    /// or no movement at all with Reduce Motion on.
    private static var gridMove: Animation? {
        UIAccessibility.isReduceMotionEnabled ? nil : .snappy(duration: 0.25)
    }

    private static func makeDerived(_ every: [Message], filter mediaFilter: MediaFilter, cid: String) -> Derived {
        // A channel article is not media (SPEC 4.4, V-7): its cover and its old-app link stay out of
        // the Media, Links and GIF lists; it lives in the channel's Articles list.
        let all = every.filter { !$0.isArticle }
        var d = Derived()
        d.expandedAll = all.flatMap { $0.expandedGalleryItems(cid: cid) }.filter { !Self.isGone($0) }
        // ⚠️ `!viewOnce` HERE IS A HOLE CLOSED, not a nicety (found 2026-08-11): a view-once photo
        // was never filtered from this grid, so the person it was burned for could reopen it here.
        // Newest first, by the message's own date, so the grid, its sections and the viewer it
        // opens all walk the same order (owner 2026-11-21: sections came out of order and twice).
        d.allMediaItems = newestFirst(d.expandedAll.filter { ($0.isImage || $0.isVideo) && !$0.isGif && !$0.viewOnce })
        d.mediaItems = d.allMediaItems.filter { m in
            switch mediaFilter {
            case .all:    return true
            case .photos: return m.isImage
            case .videos: return m.isVideo
            }
        }
        d.mediaSections = sections(d.mediaItems)
        d.gifItems = newestFirst(all.filter { $0.isGif })
        d.gifSections = sections(d.gifItems)
        // One-time notes are excluded the way view-once photos never reach the photo grid.
        d.voiceItems = all.filter { $0.isAudio && !$0.viewOnce }
        d.fileItems = all.filter { $0.isFile }
        d.linkItems = all.filter { !$0.isImage && !$0.isVideo && !$0.isGif && !$0.isAudio && !$0.isFile
                                   && Self.firstURL(in: $0.text) != nil }
        // Counted off `mediaItems`, NOT the whole list: the Show filter can narrow the grid.
        d.photoCount = d.mediaItems.filter { $0.isImage && !$0.isGif }.count
        d.videoCount = d.mediaItems.filter { $0.isVideo }.count
        d.senderUids = Set((d.allMediaItems + d.gifItems).map(\.authorId)).filter { !$0.isEmpty }.sorted()
        return d
    }

    /// Newest first. Ties keep the order they came in, which is what holds an album's photos in
    /// their own order: they all carry the album's one date (`expandedGalleryItems`).
    private static func newestFirst(_ items: [Message]) -> [Message] {
        items.enumerated().sorted { a, b in
            if a.element.createdAt != b.element.createdAt { return a.element.createdAt > b.element.createdAt }
            return a.offset < b.offset
        }.map(\.element)
    }

    /// Only what some tab can show goes to disk: a 400-message window is mostly plain chat text the
    /// gallery never draws, and that text has no reason to sit in a second file (2026-10-17).
    /// Everything the five tabs would hold for these messages, counted by the page's own lists so the
    /// group info page's "Media, Links and Files" row and this page can never disagree (2026-10-18).
    static func itemCount(_ all: [Message], cid: String) -> Int {
        let d = makeDerived(all.filter { !Self.isGone($0) }, filter: .all, cid: cid)
        return d.allMediaItems.count + d.gifItems.count + d.voiceItems.count + d.fileItems.count + d.linkItems.count
    }

    private static func galleryRelevant(_ all: [Message]) -> [Message] {
        all.filter { m in
            if m.viewOnce { return false }
            return m.isImage || m.isVideo || m.isAlbum || m.isGif || m.isAudio || m.isFile
                || firstURL(in: m.text) != nil
        }
    }

    private var expandedAll: [Message] { derived.expandedAll }
    /// Everything the Media tab holds, BEFORE the Show filter narrows it. The "..." menu has to know
    /// the difference: a tab with photos but the Videos filter on still needs its menu.
    private var allMediaItems: [Message] { derived.allMediaItems }
    private var mediaItems: [Message] { derived.mediaItems }
    private var gifItems: [Message] { derived.gifItems }
    private var voiceItems: [Message] { derived.voiceItems }
    private var fileItems: [Message] { derived.fileItems }
    private var linkItems: [Message] { derived.linkItems }
    private var photoCount: Int { derived.photoCount }
    private var videoCount: Int { derived.videoCount }

    // The count line under "All Media" reflects the visible tab.
    private var subtitle: String {
        // 2026-10-17: never "0 photos, 0 videos" while still loading (owner screenshot). A space, not
        // "", so the subtitle row keeps its height and the title does not jump when the count lands.
        guard loaded else { return " " }
        func n(_ c: Int, _ one: String) -> String { "\(c) \(one)\(c == 1 ? "" : "s")" }
        switch tab {
        case .media: return "\(n(photoCount, "photo")), \(n(videoCount, "video"))"
        case .files: return n(fileItems.count, "file")
        case .voice: return n(voiceItems.count, "voice message")
        case .links: return n(linkItems.count, "link")
        case .gifs:  return n(gifItems.count, "GIF")
        case .articles:
            let c = articles?.rows.count ?? 0
            return (articles?.reachedEnd ?? true) ? n(c, "article") : "\(c)+ articles"
        }
    }

    var body: some View {
        // No spinner overlay any more (2026-10-17): each page draws its own skeleton while `!loaded`,
        // so the tabs still swipe during a cold load. See `gridSkeleton` / `rowsSkeleton`.
        content
            .modifier(RestrictedCapture(cid: cid))
            .background(GeometryReader { g in
                Color.clear.onChange(of: g.frame(in: .global), initial: true) { _, f in gridFrame = f }
            })
            // THE TABS FLOAT OVER THE GRID. An OVERLAY, not `safeAreaBar` — that was the previous
            // attempt and the owner checked it on the phone: the photos still stopped at the bar
            // rather than passing under it. safeAreaBar floats over a plain ScrollView, but this
            // content is a paged TabView and the inset reaches the TabView rather than the scroll
            // views inside it, so all it did was reserve a strip, which is what the old VStack did.
            //
            // An overlay cannot reserve anything, so each scroll view carries a matching top content
            // margin instead (`.contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)`).
            // Content starts below the bar and scrolls under it — which is exactly what the
            // navigation bar does, and the reason ITS glass has always looked right on this screen.
            // Stays up in Select mode too (owner, 2026-10-06: the tabs vanished on Select and left
            // an empty band, since the top content margin is reserved either way).
            .overlay(alignment: .top) { tabBar }
        // NATIVE nav bar (user spec): centred "All Media" with the live count as the system
        // subtitle, the standard circular back button, and a "..." menu on the right â€” instead of
        // a custom left-aligned header.
        // ⛔ OUR OWN TITLE, NOT THE SYSTEM'S (owner 2026-10-26: "the text zooms out when I open the
        // page"). The system title animates the subtitle in when the count lands; this one is drawn
        // as it is, with no animation.
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("All Media").font(.headline)
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .transaction { $0.animation = nil }
            }
        }
        .navigationBarBackButtonHidden(selecting)   // selection mode → only the X, no back
        // ⛔ THIS SCREEN'S BAR FOLLOWS THE PHONE, AND IT HAS TO SAY SO OUT LOUD.
        //
        // A pushed screen inherits the navigation bar's appearance from whoever pushed it, and the
        // profile page forces its bar dark — that page is always dark by the owner's rule, photo or
        // not. Pushed from there in light mode, this bar kept the dark scheme and drew WHITE "All
        // Media" and a white count on a white bar: his screenshot, where the title is not faint but
        // simply gone.
        //
        // `nil` was the first attempt and it could not work: nil is "follow the environment", and
        // the environment here is the profile's dark override. It asked the same question of the
        // same liar. `pageScheme` asks the phone instead — see it above.
        //
        // All three, because the leak arrives by three roads. The environment scheme is what the
        // title, the count and every `.primary` in the page read; the toolbar scheme is what the
        // bar's own material and its glass buttons read; and the tint is what the back chevron
        // reads, which the profile pins to white so it survives its own bar's material flip.
        .toolbarColorScheme(pageScheme, for: .navigationBar)
        .tint(Color.fariinAction)
        .toolbar { toolbar }
        // ⛔ AFTER `.toolbar`, NOT BEFORE IT — owner, 2026-09-28, build 793: the title came back but
        // the back and ••• buttons were still dark discs with white glyphs. An environment value
        // reaches only what is inside the modifier it wraps; the toolbar items are declared by
        // `.toolbar`, so with the override above it they took the chat's forced dark (ThreadView
        // pins `\.colorScheme` to dark over a wallpaper, and the profile and this page are pushed
        // from inside it). Placed outside, it covers the page AND its bar items.
        .environment(\.colorScheme, pageScheme)
        // No hairline under the header (see below), and — ⛔ FOURTH REPORT, 2026-09-29: back and •••
        // still dark discs on a light phone after the environment, toolbar-scheme and profile-release
        // fixes — the UIKit bar's own style pinned to the phone's while this page is up (its glass
        // buttons draw from the bar's traits, which none of those SwiftUI values is sure to reach).
        // One background for both: a second modifier here tipped `body` past the type-checker.
        .background { barHelpers }
        // ⛔ AN OVERLAY, NOT A RESERVED STRIP — owner, 2026-08-23: "All media Page buttom plz remove
        // the border".
        //
        // ⚠️ THERE IS NO BORDER IN THIS FILE, AND THAT IS THE POINT. `safeAreaInset` RESERVES a band
        // at the bottom: the grid is not allowed into it, so the photos stop dead on a straight line
        // across the screen and the page's own colour fills what is left. That edge is the border he
        // is pointing at — nothing draws it, the layout produces it, and no amount of looking for a
        // `Divider` or a stroke would have found it.
        //
        // The tab bar at the top of this same screen was moved off an inset for exactly this reason
        // and its note is above. Same answer here: the toolbar floats, the content passes under it,
        // and each scroll view carries a matching bottom content margin so the last row can still be
        // reached. Three glass controls over the photographs, and no line anywhere.
        // The selection bar is the system's bottom toolbar now (see `toolbar`), not an overlay.
        // The derived lists follow their inputs, and nothing else (see `Derived`).
        // `all` and the Show filter rebuild the derived lists where they are set: `replaceAll`,
        // `setFilter`.
        .task {
            // STABLE via a persistent-backed store, so reopen is instant: render the cached list
            // synchronously first â€” no full-screen spinner on reopen â€” then refresh in the background
            // and update the cache. The spinner shows only on the very first load.
            // Hidden ones are dropped on the way IN, so the four lists that read `all` directly
            // (files, voice, links, GIFs) get the same treatment `expandedAll` gives the grid.
            func visible(_ m: [Message]) -> [Message] { m.filter { !Self.isGone($0) } }
            // The cached copy is already in state from `init` (2026-10-17); this only covers a cache
            // that filled after the page was built.
            if !loaded, let cached = GalleryCache.store[cid] {
                withAnimation(.easeOut(duration: 0.2)) { replaceAll(visible(cached)); loaded = true }
            }
            // nil = the load failed: keep the cached gallery on screen instead of wiping it (2026-09-24).
            // With nothing cached either, one more try after a moment: a first open offline showed
            // "no media" for a group full of it (audit 2026-10-20).
            var answer = await ChatService.galleryContent(cid)
            if answer == nil, all.isEmpty, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                answer = await ChatService.galleryContent(cid)
            }
            guard let fetched = answer else {
                withAnimation(.easeOut(duration: 0.2)) { loaded = true }
                return
            }
            let fresh = visible(fetched)
            // Silent refresh: an unchanged answer writes nothing, so nothing on screen moves.
            // A first load fades the grid in over the skeleton; a refresh that changes the list
            // moves the tiles to their new places instead of jumping.
            let anim: Animation? = loaded ? Self.gridMove : Animation.easeOut(duration: 0.2)
            withAnimation(anim) {
                if fresh != all { replaceAll(fresh) }
                loaded = true
            }
            GalleryCache.store[cid] = fresh
            GalleryDiskCache.shared.store(cid, Self.galleryRelevant(fresh))
        }
        .fullScreenCover(item: $viewerImage) { msg in
            // No system .zoom any more: MediaOpen flies the tapped tile's media (see flyOpen),
            // the same pipeline as the conversation. Leaving the zoom on ran both animations at once
            // and left the zoom's own dismiss pan fighting MediaDismissHost's.
            ImageViewerView(message: msg, in: mediaItems.filter { $0.isImage && !$0.isGif },
                            cid: cid,
                            clipProvider: { gridFrame == .zero ? nil : gridFrame },
                            rectScope: .gallery)
        }
        .sheet(item: $restrictedFile) {
            FilePreviewSheet(url: $0.url, canShare: false).modifier(RestrictedCapture(cid: cid))
        }
        .fullScreenCover(item: $restrictedPDF) {
            PDFViewerSheet(url: $0.url, title: $0.title, canShare: false).modifier(RestrictedCapture(cid: cid))
        }
        .fullScreenCover(item: $viewerVideo) { msg in
            VideoPlayerScreen(message: msg, cid: cid,
                              clipProvider: { gridFrame == .zero ? nil : gridFrame },
                              rectScope: .gallery,
                              onForcedClose: { viewerVideo = nil })
        }
        .alert("Delete \(selecting ? "\(selection.count) item\(selection.count == 1 ? "" : "s")" : "item")?",
               isPresented: $confirmDelete) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { deleteSelected() }
        } message: { Text("This removes the message from this chat.") }
        // 2026-09-24 fix-all #233: the chat's own delete-for-everyone failure alert, reused.
        .alert("Couldn't delete for everyone", isPresented: $deleteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The server refused the delete. The message is still there for both of you.")
        }
        .alert("Sharing is turned off in this chat", isPresented: $sharingBlocked) {
            Button("OK", role: .cancel) {}
        }
        .alert("Couldn't share", isPresented: $shareFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("These items couldn't be loaded. Check your connection and try again.")
        }
    }

    // (The old custom header is gone â€” the native nav bar now carries the title + count.)

    // MARK: - Tab bar (Media / Files / Voice / Links / GIFs)

    // ⛔ IT RODE THE NAVIGATION BAR FOR ONE BUILD, AND IT IS BACK HERE FOR GOOD.
    //
    // Moved into the bar's principal slot on 2026-08-20 to match the story picker's
    // Photos/Collections switch, which is one row: close button, control, nothing else. He has seen
    // it on the phone and wants the two rows — Back, "All Media", "…" above; the control on its own
    // strip below — with this control unchanged. "dont chnage bar design … just Plz Chnage position".
    //
    // So the title and the count come back with it, and the four `contentMargins` that reserve the
    // strip come back with them. Do not move it again.
    //
    // Apple's segmented control, the same one the Calls page uses for All / Missed (owner's order,
    // 2026-08-03). See MediaTabBar for why it cannot be both that and Liquid Glass on a page.
    private var tabBar: some View {
        let tabs = shownTabs
        return LiveTabBar(titles: tabs.map(\.label),
                   selection: Binding(get: { tabs.firstIndex(of: tab) ?? 0 },
                                      set: { if tabs.indices.contains($0) { tab = tabs[$0] } }),
                   // The pager's own live offset. See `content` for why the bar cannot get this
                   // from `selection`.
                   progress: tabProgress)
        // ⛔ NO HORIZONTAL PADDING HERE — IT WAS BEING APPLIED TWICE AND THAT IS THE WHOLE BUG.
        //
        // `MediaTabBar` already keeps its own 16pt page margin (`pageInset`, on the track itself).
        // This line added a second 16 outside it, so the track actually stood 32pt in while the
        // header's back button sits on the navigation bar's standard 16pt margin. That is his
        // "angel space make it the space back button is using": the two were never going to line up
        // while one of them was paying the margin twice.
        //
        // ⚠️ FIX IT IN ONE PLACE ONLY. If this ever needs changing again, change `pageInset` in
        // `MediaTabBar` — putting a number back here is how it became 32 the first time.
        .padding(.vertical, 8)   // together with barHeight this is MediaTabBar.slotHeight
        // NO BACKDROP ACROSS THE SLOT ANY MORE (his call, 2026-08-14: "can you make the capsule
        // float over the grid, now it looks like it has a background"). The full-width `.bar` band
        // came from the opposite report — the bar floating over nothing, with photos sliding raw
        // through the transparent gap beside it — and the answer to both is the same one the mood
        // bar and the attachment bar landed on: THE CONTROL IS THE SURFACE. Apple's segmented
        // control already carries an opaque track with the selected pill on it, so it is a capsule
        // floating over the photos, and the gap beside it is meant to show them.
        //
        // ⚠️ Do NOT put a glass capsule back around it "to help" — that was the fifth-swing bug, our
        // capsule around Apple's track drawing one pill inside another. It reads differently now
        // that the track is ours: the glass IS the track (see `MediaTabBar`), so there is no second
        // shape. The rule that survives is the one that mattered: never two nested capsules.
        .frame(maxWidth: .infinity)
    }

    // (Deleted: ClearSegmentedTrack. It reached into the segmented control and erased its background
    // images so a hand-made glass capsule behind it could show — which is what removed the active-tab
    // indicator, since iOS draws the selected pill as part of that same surface. Nothing replaces it:
    // the stock control already renders in the system material.)

    // Swipe left/right to move between tabs, using the NATIVE paging TabView rather than a hand-rolled
    // drag gesture: it carries the interactive rubber-banding, the velocity handling and the correct
    // relationship with the screen-edge back gesture for free (an edge pan still pops the screen, because
    // the system edge recogniser outranks a scroll view's pan).
    /// ⛔ A PAGING `ScrollView`, NOT A PAGED `TabView`, AND THE REASON IS THE TAB BAR — owner,
    /// 2026-08-23: "when the Files page is about 10% visible, the active tab indicator is still
    /// completely on Media … the indicator must be driven by the same real-time horizontal scroll
    /// value as the page".
    ///
    /// ⚠️ A PAGED `TabView` HAS NO SUCH VALUE TO GIVE. Its selection is a discrete tag that flips as
    /// the finger crosses the midpoint, and there is no public way to ask it how far the drag has
    /// travelled — so anything hung off it can only ever jump, and jump halfway through. Every
    /// smoothing attempt on the bar itself (a spring on the row, `matchedGeometryEffect`) was
    /// interpolating between two positions AFTER the fact, which is a nicer jump, not a follow.
    ///
    /// `onScrollGeometryChange` reports the offset every frame of the drag, in page units, so the
    /// pill and the page move on one number. Cancelling a swipe carries the pill back with it for
    /// free — it is the same number going the other way.
    ///
    /// ⚠️ THE OLD WARNING ABOUT THE COMMIT FRAME STILL STANDS AND IS STILL OBEYED. Nothing animated
    /// hangs off `tab` here: the bar reads `tabProgress` and draws a pill at a position, which is a
    /// frame's worth of arithmetic and no animation at all. `.scrollPosition` is what a TAP writes,
    /// and that one is allowed to animate because there is no drag under it.
    @ViewBuilder private var content: some View {
        ScrollView(.horizontal) {
            // ⛔ `HStack`, NOT `LazyHStack`, AND THAT IS THE WHOLE SWIPE-LAG FIX (owner, 2026-08-23:
            // "Media → File is already smooth, every other transition is laggy").
            //
            // Lazy is exactly wrong for a pager. It realises a page as that page scrolls into view,
            // which is to say IN THE MIDDLE OF THE DRAG, so the first swipe onto each tab paid for
            // building it while the finger was moving. Media → Files felt fine only because Files
            // was the one page already realised as the neighbour of the one you opened on; every
            // further tab was built under the finger, which is why the report names all of them
            // except that one.
            //
            // Building all five up front is cheap and that is what makes this safe: each page is a
            // ScrollView whose rows are a LazyVStack, so what gets built here is five empty shells,
            // not five lists of content. The rows still arrive lazily, per page, as they always did.
            HStack(spacing: 0) {
                ForEach(shownTabs, id: \.self) { t in
                    page(t)
                        .containerRelativeFrame(.horizontal)
                        .id(t)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollIndicators(.hidden)
        .scrollPosition(id: Binding(get: { Optional(tab) },
                                    set: { if let t = $0 { tab = t } }))
        // Page units: 0 is Media sitting still, 1.5 is halfway between Files and Voice. Divided by
        // the CONTAINER's width rather than by a constant, so a rotation or a split view cannot put
        // the pill somewhere the page is not.
        .onScrollGeometryChange(for: CGFloat.self) { g in
            g.containerSize.width > 1 ? g.contentOffset.x / g.containerSize.width : 0
        } action: { _, p in
            tabProgress.value = p
        }
        // Group tiles carry their sender's face (see `senderFaces`); this reads the few senders the
        // group's own photo map does not hold, once per open.
        .task(id: derived.senderUids) { await loadOutsiderPhotos(derived.senderUids) }
    }

    @ViewBuilder private func page(_ t: Tab) -> some View {
        switch t {
        case .media: grid(mediaItems, sections: derived.mediaSections, emptyIcon: "photo.on.rectangle", emptyText: "No media")
        case .files: filesList
        case .voice: voiceList
        case .links: linksList
        case .gifs:  grid(gifItems, sections: derived.gifSections, emptyIcon: "square.stack.3d.up", emptyText: "No GIFs")
        case .articles:
            if let articles { ArticleGalleryPage(model: articles, me: AuthService.shared.uid ?? "") }
        }
    }

    // MARK: - Skeletons (2026-10-17, replaced the centred spinner)
    //
    // Shown only on a genuinely cold open (no memory or disk copy), so the empty state never flashes
    // while loading. Each one is the real page's layout with grey in it: same columns, spacing,
    // paddings and dividers, so nothing jumps when the items land.

    /// The grid page: a title-sized bar, then grey squares in the real `cols`. ONE shimmer sweeps
    /// across the whole grid (a single SkeletonFill masked by the tiles) rather than 28 separate
    /// sweeps, which read as a ripple instead of one soft pass of light.
    private var gridSkeleton: some View {
        gridSkeletonLayout(.clear)
            .overlay { SkeletonFill().mask { gridSkeletonLayout(.black) } }
            .allowsHitTesting(false)
    }

    /// Mirrors `grid`: section title (title3 bold, 14 side, 6 top), then the 4-column grid, 2pt gaps.
    private func gridSkeletonLayout(_ fill: Color) -> some View {
        VStack(alignment: .leading, spacing: 22) {
            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(fill)
                .frame(width: 110, height: 20)
                .padding(.horizontal, 14).padding(.top, 6)
            LazyVGrid(columns: cols, spacing: 2) {
                ForEach(0..<28, id: \.self) { _ in
                    fill.aspectRatio(1, contentMode: .fit)
                }
            }
        }
        .padding(.top, 4).padding(.bottom, 12)
    }

    /// The list pages, one placeholder per row in the real row's shape and padding.
    private func rowsSkeleton(_ t: Tab) -> some View {
        LazyVStack(spacing: 0) {
            ForEach(0..<10, id: \.self) { i in
                HStack(spacing: 12) {
                    switch t {
                    case .links:
                        VStack(alignment: .leading, spacing: 6) {
                            SkeletonBlock(width: 120, height: 14)
                            SkeletonBlock(width: i % 2 == 0 ? 240 : 190, height: 11)
                            SkeletonBlock(width: 160, height: 9)
                        }
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    default:
                        // Files: icon disc + name + size + date. Voice: play disc + waveform + date.
                        SkeletonCircle(size: 44)
                        VStack(alignment: .leading, spacing: 7) {
                            SkeletonBlock(width: t == .voice ? 170 : (i % 2 == 0 ? 180 : 140), height: t == .voice ? 18 : 14)
                            SkeletonBlock(width: t == .voice ? 44 : 60, height: 10)
                        }
                        Spacer()
                        SkeletonBlock(width: 52, height: 10)
                    }
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                Divider().padding(.leading, t == .links ? 16 : 64)
            }
        }
        .allowsHitTesting(false)
    }

    // MARK: - Toolbar (selection only â€” the tabs live in the header now)

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if selecting {
            ToolbarItem(placement: .topBarLeading) {
                Button { exitSelection() } label: { Image(systemName: "xmark") }.tint(.primary)
            }
            // Select All lives on the bar rather than in the "…" menu, because the "…" is not shown
            // in selection mode at all — the X takes its place. See `selectAll` for the ceiling.
            ToolbarItem(placement: .topBarTrailing) {
                Button("Select All") { selectAll() }
                    .tint(.primary)
                    .disabled(currentItems.isEmpty
                              || selection.count >= min(Self.selectionCap, currentItems.count))
            }
            // ⛔ THE SYSTEM'S BOTTOM BAR — owner, 2026-10-06, with a screenshot: the bottom buttons
            // "not using safe area". They were an overlay drawn over the grid by hand, so the grid
            // never knew they were there and the buttons sat on the photos. Now they are system-
            // positioned UI: iOS places the bar above the home indicator, gives each item its own
            // glass, takes the bar out of the content's safe area and fades the photos under it with
            // its own scroll-edge effect. Same three things as before: Share, the count, Delete.
            ToolbarItem(placement: .bottomBar) {
                Button { shareSelected() } label: {
                    if preparingShare { ProgressView() }
                    else { Image("ic_link_share").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22) }
                }
                .disabled(selection.isEmpty || preparingShare)
                .accessibilityLabel("Share")
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Text("\(selection.count) Selected")
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText(value: Double(selection.count)))
            }
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button(role: .destructive) { confirmDelete = true } label: { Image(systemName: "trash") }
                    .tint(.red)
                    .disabled(selection.isEmpty)
                    .accessibilityLabel("Delete")
            }
        } else if showsMoreMenu {
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
        }
    }

    /// NO "..." ON AN EMPTY TAB (owner 2026-08-19, on the Files tab with nothing in it). The menu's
    /// only entry on Files, Voice, Links and GIFs is Select, and Select on an empty page is a button
    /// that greys itself out the moment you open it — a control that exists to tell you it cannot be
    /// used. The Media tab keeps its menu as long as the tab holds anything at all, filtered or not,
    /// because the Show section is in there and it is the only way to undo a filter.
    private var showsMoreMenu: Bool {
        tab == .media ? !allMediaItems.isEmpty : !currentItems.isEmpty
    }

    // "..." menu (user spec): filtering lives here now, plus Select â€” so the nav bar stays clean
    // and the same control works on every tab, not just Media.
    private var moreMenu: some View {
        Menu {
            if tab == .media {
                Section("Show") {
                    filterButton("All Media", mediaFilter == .all) { setFilter(.all) }
                    filterButton("Photos", mediaFilter == .photos) { setFilter(.photos) }
                    filterButton("Videos", mediaFilter == .videos) { setFilter(.videos) }
                }
            }
            // Always present INSIDE the menu, disabled when there is nothing to select. A SwiftUI Menu
            // with no children renders as a button that does nothing at all when tapped, so Select is
            // never made conditional here — the "Show" section above is Media-only, and a tab whose menu
            // held neither looked broken rather than empty. (An empty tab has no "..." at all now; see
            // `showsMoreMenu`. This still matters on Media, where a filter can empty the grid.)
            Button { withAnimation(Self.selectionFade) { selecting = true } } label: { Label("Select", systemImage: "checkmark.circle") }
                .disabled(currentItems.isEmpty)
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
        }
        // ⛔ IT PRESSES NOW (owner, 2026-08-21: "thers no affect back button has effect couse is
        // native lets add effect like that").
        //
        // The back button beside it is the system's own, so it dims and its glass reacts under a
        // finger for free. A `Menu` does not: it opens on touch-DOWN and, left in its automatic
        // style, never enters a pressed state at all, so the one control on this bar that is ours
        // was the one control that felt dead. `.button` hands it the same button styling the bar
        // gives everything else, which is where that reaction lives — rather than us drawing a
        // second circle behind a circle the toolbar has already drawn.
        .menuStyle(.button)
    }

    /// Items on the visible tab (drives whether "Select" is offered).
    private var currentItems: [Message] {
        switch tab {
        case .media: return mediaItems
        case .gifs:  return gifItems
        case .voice: return voiceItems
        case .links: return linkItems
        case .files: return fileItems
        case .articles: return []   // articles are not messages: no Select on this tab
        }
    }
    private func filterButton(_ title: String, _ on: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { if on { Label(title, systemImage: "checkmark") } else { Text(title) } }
    }

    // MARK: - Media / GIF grid (time-grouped)

    private func grid(_ items: [Message], sections groups: [(title: String, items: [Message])],
                      emptyIcon: String, emptyText: String) -> some View {
        ScrollView {
            if !loaded { gridSkeleton.transition(.opacity) }
            if loaded && items.isEmpty { emptyState(emptyIcon, emptyText) }
            LazyVStack(alignment: .leading, spacing: 22) {
                // KEYED BY POSITION, NOT BY TITLE. `id: \.title` assumed two groups can never carry
                // the same name, which only holds while every message is in strict date order. One
                // message with a pending or unreadable `createdAt` puts a second "Today" further
                // down the list, and SwiftUI's answer to a duplicate id is to drop one of them —
                // silently, so it looks like photos are simply missing rather than like a bug.
                let faces = senderFaces   // looked up once per grid, not once per tile
                ForEach(Array(groups.enumerated()), id: \.offset) { _, section in
                    Text(section.title)
                        .font(.title3.weight(.bold))
                        .padding(.horizontal, 14).padding(.top, 6)
                    LazyVGrid(columns: cols, spacing: 2) {
                        ForEach(section.items) { m in mediaCell(m, faces: faces) }
                    }
                }
            }
            .padding(.top, 4).padding(.bottom, 12)
        }
        // Clears the floating tab bar at rest and scrolls UNDER it, which is the whole point of the
        // bar being an overlay. A content margin does what padding cannot: it moves where the content
        // STARTS without moving where it is allowed to go.
        .contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)
        // (No bottom margin for the selection bar: the system bottom toolbar is in the safe area.)
    }

    // Group items into date sections: "Today", "Yesterday", "This Month", then "June", "June 2024".
    // Each bucket appears ONCE and the sections run newest first.
    private static let monthFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "LLLL"; return f }()
    private static let monthYearFmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "LLLL yyyy"; return f }()

    /// ⛔ BY BUCKET, NOT BY RUN (owner 2026-11-21: "This Month", "Today", "This Month", "October").
    /// This used to start a new section whenever the title changed from the item before, so any one
    /// item out of date order (an album photo dated now, see `expandedGalleryItems`) opened a second
    /// "This Month" below it. Now the items are put in date order first (`newestFirst`, done by the
    /// caller, again here for safety) and every item joins its bucket's one section. The buckets
    /// are back-to-back date ranges, so first-seen order is newest-first order.
    private static func sections(_ items: [Message]) -> [(title: String, items: [Message])] {
        let cal = Calendar.current
        let monthFmt = Self.monthFmt, monthYearFmt = Self.monthYearFmt   // built once, not per call
        let now = Date()
        let startOfToday = cal.startOfDay(for: now)
        let startOfYesterday = cal.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let n = cal.dateComponents([.year, .month], from: now)
        func bucket(_ d: Date) -> String {
            // `>=` start of today, not `isDateInToday`: a stamp a little ahead of this phone's
            // clock (another phone's, or the server's) is still today, not "This Month" above it.
            if d >= startOfToday { return "Today" }
            if d >= startOfYesterday { return "Yesterday" }
            let c = cal.dateComponents([.year, .month], from: d)
            if c.year == n.year && c.month == n.month { return "This Month" }
            if c.year == n.year { return monthFmt.string(from: d) }
            return monthYearFmt.string(from: d)
        }
        var order: [String] = []
        var byTitle: [String: [Message]] = [:]
        for m in newestFirst(items) {
            let title = bucket(m.createdAt)
            if byTitle[title] == nil { order.append(title) }
            byTitle[title, default: []].append(m)
        }
        return order.map { (title: $0, items: byTitle[$0] ?? []) }
    }

    // MARK: - Sender faces on group tiles (owner 2026-11-21)

    /// Where a sender's photo comes from, read out of the chat once per grid. nil = not a group
    /// (a 1:1 or a channel), and then no tile draws a face.
    @MainActor private struct SenderFaces {
        let me: String
        let myPhoto: String?
        let conv: Conversation?
        let outsiders: [String: String]

        /// No read of its own: my profile, the group's `photos` map (or a fresher copy this run
        /// already holds, `GroupMemberRow.freshPhoto`), or what `loadOutsiderPhotos` brought back.
        func photo(_ uid: String) -> String? {
            guard !uid.isEmpty else { return nil }
            if uid == me { return myPhoto ?? conv?.photos[uid] }
            if conv?.isDeletedAccount(uid) == true { return nil }
            if let conv, conv.users.contains(uid) || conv.photos[uid] != nil {
                return GroupMemberRow.freshPhoto(conv, uid)
            }
            if let p = outsiders[uid] { return p.isEmpty ? nil : p }
            return GroupMemberRow.freshPhoto(conv, uid)
        }
        func name(_ uid: String) -> String { conv?.names[uid] ?? "" }
    }

    /// Groups only: a 1:1 has one other person and a channel speaks as itself, so a face on every
    /// tile would say nothing there. A chat not in my list counts only when the caller says it is a
    /// group (`groupHint`, a visitor's public group page).
    private var senderFaces: SenderFaces? {
        guard isPlainGroup else { return nil }
        return SenderFaces(me: AuthService.shared.uid ?? "", myPhoto: ProfileStore.shared.me?.photoUrl,
                           conv: faceConv, outsiders: outsiderPhotos)
    }

    private static func plainGroup(_ cid: String, _ conv: Conversation?, hint: Bool?) -> Bool {
        let isGroup = conv.map { $0.isGroup && !$0.isChannel } ?? (hint ?? false)
        return isGroup && !KnownChannels.contains(cid)
    }

    /// Photos for senders who are not in the group's `photos` map: someone who left, or every
    /// sender when I am a visitor. One read per PERSON through `ProfileStore` (its disk copy first),
    /// at most 40, never one per tile. Under the person's own photo setting, as their profile is.
    private func loadOutsiderPhotos(_ uids: [String]) async {
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
        if conv != faceConv { faceConv = conv }   // the group's photo map as it is now
        let group = Self.plainGroup(cid, conv, hint: groupHint)
        if group != isPlainGroup { isPlainGroup = group }
        guard group else { return }
        let me = AuthService.shared.uid ?? ""
        let want = uids.filter { u in
            u != me && outsiderPhotos[u] == nil
                && conv?.users.contains(u) != true && conv?.photos[u] == nil
                && conv?.isDeletedAccount(u) != true
                && ProfileStore.shared.known(u) == nil
        }
        for u in want.prefix(40) {
            if Task.isCancelled { return }
            var profile = await ProfileStore.shared.cachedPeer(u)
            if profile == nil { profile = await ProfileStore.shared.fetch(u) }
            if Task.isCancelled { return }
            var url = ""
            if let p = profile, let photo = p.photoUrl,
               PrivacyPrefs.allows(p.privacy, "photo", contactOfMine: PrivacyPrefs.mayViewPhotoOf(u)) {
                url = photo
            }
            outsiderPhotos[u] = url
        }
    }

    /// The sender's face in the tile's bottom-right corner: a 28pt circle, a 2pt white ring and a
    /// soft shadow so it still reads on a bright photo, 8pt in from both edges. Bottom-left stays
    /// free for the GIF label. Not drawn in Select mode, where that corner holds the tick.
    @ViewBuilder private func senderFace(_ m: Message, _ faces: SenderFaces?) -> some View {
        if let faces, !selecting, !m.authorId.isEmpty {
            AvatarView(name: faces.name(m.authorId), photoUrl: faces.photo(m.authorId), size: 28)
                .avatarSquircle(false)   // a person, so a circle
                .overlay(Circle().strokeBorder(Color.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.35), radius: 2.5, x: 0, y: 1)
                .padding(.trailing, 8).padding(.bottom, 8)
                .allowsHitTesting(false)   // the tap and the long press stay the tile's
                .accessibilityHidden(true)
                .transition(.opacity)
        }
    }

    private func mediaCell(_ m: Message, faces: SenderFaces? = nil) -> some View {
        let selected = selection.contains(m.id)
        // A square container (Color.clear) drives the tile size; the thumbnail fills it as an overlay.
        // This makes the size come from the grid column, NOT the content â€” so images and GIFs (a
        // UIViewRepresentable whose intrinsic size otherwise leaks into the row) are identical squares.
        return Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay { thumbnail(m) }
            .clipped()
            .overlay {
                if m.isVideo {
                    Image(systemName: "play.circle.fill").font(.system(size: 26))
                        .foregroundStyle(.white.opacity(0.95)).shadow(radius: 3)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if m.isGif {
                    Text("GIF").font(.system(size: 10, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) { senderFace(m, faces) }
            .overlay {
                if selecting {
                    ZStack {
                        Color.black.opacity(selected ? 0.25 : 0.001)
                        // Selected was `Color.accentColor`, which is the app's `.primary` tint and so
                        // WHITE at night — the same white as the unselected ring right beside it. The
                        // only thing carrying the state over a photo was the glyph's shape and a 0.25
                        // dim. Blue makes the colour carry it, which is what a tick is for.
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 22))
                            .foregroundStyle(selected ? Theme.defaultBubble(dark) : .white)
                            .contentTransition(.symbolEffect(.replace))
                            .padding(6).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    }
                    .transition(.opacity)
                }
            }
            .contentShape(Rectangle())
            // fly-open source AND drag-close landing target, in THIS screen's namespace: the chat and
            // the profile strip register the same message ids, and an unscoped registry let whichever
            // laid out last win (the wrong-area open/close).
            // cornerRadius 0 because THESE TILES ARE SQUARE (`.clipped()`, no clip shape). The modifier's
            // default is 14 â€” the profile strip's radius â€” so the drag-close used to shrink the photo
            // into a rounded shape that matched nothing on this screen (user: "the rounded corners are
            // only when i stay profile, not inside All Media").
            .modifier(MediaRectReporter(id: m.id, scope: .gallery, cornerRadius: 0))
            .onTapGesture { tap(m) }
            .contextMenu {
                if !selecting { itemMenu(m) }
            } preview: {
                mediaPreview(m)
            }
    }

    /// The lifted preview behind the long-press menu (owner 2026-08-03: "show real preview, big
    /// preview, apple native, not custom").
    ///
    /// With no `preview:` closure iOS lifts THE VIEW YOU PRESSED, and here that is a grid tile a
    /// third of a screen wide — his screenshot. Handing it the picture at a real size is still the
    /// native preview: same lift, same platter, same menu. Only the content is ours.
    ///
    /// SIZED FROM THE MESSAGE'S OWN PIXEL DIMENSIONS, so a tall photo comes up tall and nothing is
    /// letterboxed inside the platter. A message with no dimensions recorded falls back to a square,
    /// and every number is clamped: UIKit throws an assertion on a preview with a NaN centre, which
    /// is the shape of the crash already on file from build 425.
    @ViewBuilder private func mediaPreview(_ m: Message) -> some View {
        let screen = AppWindow.bounds
        let w0 = m.width ?? 0, h0 = m.height ?? 0
        let ratio = (w0 > 0 && h0 > 0) ? CGFloat(h0 / w0) : 1
        let safeRatio = min(max(ratio, 0.3), 2.2)          // extreme panoramas stay a sane shape
        let w = max(80, min(screen.width * 0.86, screen.height * 0.6 / safeRatio))
        thumbnail(m)
            .scaledToFill()
            .frame(width: w, height: w * safeRatio)
            .clipped()
            .overlay {
                if m.isVideo {
                    Image(systemName: "play.circle.fill").font(.system(size: 44))
                        .foregroundStyle(.white.opacity(0.95)).shadow(radius: 4)
                }
            }
    }

    @ViewBuilder private func thumbnail(_ m: Message) -> some View {
        if let data = m.localImageData, let ui = UIImage(data: data) {
            Image(uiImage: ui).resizable().scaledToFill()
        } else if m.isGif, let url = m.imageUrl {
            AnimatedGifView(url: url)
        } else if m.isVideo, let url = m.thumbUrl {
            // The message's own preview (inline thumb, then blurhash) holds the tile while the
            // picture loads, as in the chat bubble, and the picture fades in over it.
            SecureImageView(imageUrl: url, enc: m.thumbEnc, cid: cid,
                            placeholderImage: m.previewImage, showsProgress: false)
        } else if let url = m.imageUrl {
            SecureImageView(imageUrl: url, enc: m.enc, cid: cid,
                            placeholderImage: m.previewImage, showsProgress: false)
        } else {
            Rectangle().fill(Color.gray.opacity(0.18))
        }
    }

    // MARK: - Voice list

    private var voiceList: some View {
        ScrollView {
            if !loaded { rowsSkeleton(.voice) }
            if loaded && voiceItems.isEmpty { emptyState("mic", "No voice messages") }
            LazyVStack(spacing: 0) {
                ForEach(voiceItems) { m in
                    voiceRow(m)
                    Divider().padding(.leading, 64)
                }
            }
        }
        .contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)
        // (No bottom margin for the selection bar: the system bottom toolbar is in the safe area.)
    }

    private func voiceRow(_ m: Message) -> some View {
        let selected = selection.contains(m.id)
        let me = AuthService.shared.uid ?? ""
        return HStack(spacing: 12) {
            if selecting { checkbox(selected) }
            // THE SAME PLAYER IN BOTH MODES (user 2026-07-29: "before it is using correct design voice,
            // but when I click select it is using another design"). Selection used to swap in a static
            // "Voice message" row with a waveform glyph - a second design for the same thing, and the
            // only reason for it was that the player owns its own taps. Turning its hit testing off
            // while selecting solves that without changing what you are looking at: the row keeps its
            // waveform, duration and speed, and the whole row toggles.
            VoiceMessageView(message: m, cid: cid, isMe: m.authorId == me, dark: dark, plainBackground: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .allowsHitTesting(!selecting)
            Text(m.createdAt.formatted(date: .abbreviated, time: .omitted)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .onTapGesture { if selecting { toggle(m) } }
        .contextMenu { if !selecting { itemMenu(m) } }
    }

    // MARK: - Links list

    private var linksList: some View {
        ScrollView {
            if !loaded { rowsSkeleton(.links) }
            if loaded && linkItems.isEmpty { emptyState("link", "No links") }
            LazyVStack(spacing: 0) {
                ForEach(linkItems) { m in
                    linkRow(m)
                    Divider().padding(.leading, 16)
                }
            }
        }
        .contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)
        // (No bottom margin for the selection bar: the system bottom toolbar is in the safe area.)
    }

    private func linkRow(_ m: Message) -> some View {
        let url = Self.firstURL(in: m.text)
        let selected = selection.contains(m.id)
        // Links and files had NO selection support at all — no checkbox, and a tap still navigated to
        // the chat. Select mode was reachable from the menu on every tab, so on these two it looked
        // broken: a toolbar saying "0 Selected" over rows that could not be selected.
        return HStack(spacing: 12) {
            if selecting { checkbox(selected) }
            VStack(alignment: .leading, spacing: 3) {
                Text(url?.host ?? "Link").font(.system(size: 16, weight: .medium)).foregroundStyle(.primary)
                Text(m.text).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
                if let url { Text(url.absoluteString).font(.caption2).foregroundStyle(Color.fariinAction).lineLimit(1) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        // ⛔ A TAP OPENS THE LINK (owner 2026-11-13): the browser, not the chat. Long-press keeps
        // Show in Chat. A row with no readable link still goes to its message.
        .onTapGesture {
            if selecting { toggle(m) } else if let url { WebLink.open(url) } else { goToChat(m) }
        }
        .contextMenu {
            if !selecting {
                Button { goToChat(m) } label: { goToChatLabel }
                if let url { Button { WebLink.open(url) } label: { Label("Open Link", systemImage: "safari") } }
            }
        }
    }

    /// The selection circle, identical on every tab so one row type cannot drift from another.
    private func checkbox(_ selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22))
            .foregroundStyle(selected ? Color.primary : .secondary)
            .contentTransition(.symbolEffect(.replace))
    }

    // MARK: - Files list (documents shared in this chat)

    private var filesList: some View {
        ScrollView {
            if !loaded { rowsSkeleton(.files) }
            if loaded && fileItems.isEmpty { emptyState("doc", "No files") }
            LazyVStack(spacing: 0) {
                ForEach(fileItems) { m in
                    fileRow(m)
                    Divider().padding(.leading, 64)
                }
            }
        }
        .contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)
        // (No bottom margin for the selection bar: the system bottom toolbar is in the safe area.)
        // On the files list, not the screen's body: one more modifier there was past what the type
        // checker can do in time (build 1173).
        .alert("Couldn't open the file", isPresented: $fileOpenFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("It may be damaged, or in a format this phone can't open.")
        }
    }

    private func fileRow(_ m: Message) -> some View {
        let selected = selection.contains(m.id)
        return HStack(spacing: 12) {
            if selecting { checkbox(selected) }
            Image(systemName: "doc.fill")
                .font(.system(size: 18)).foregroundStyle(Color.fariinAction)
                .frame(width: 44, height: 44).background(Color.fariinAction.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(m.fileName ?? "Document")
                    .font(.system(size: 16, weight: .medium)).foregroundStyle(.primary).lineLimit(1)
                Text(fileMeta(m)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if openingFile == m.id {
                ProgressView()
            } else {
                Text(m.createdAt.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        // ⛔ A TAP OPENS THE FILE (owner 2026-11-13): downloaded first if this phone does not have it
        // yet (spinner on the row), then Apple's file page, as in the chat. Long-press: Show in Chat.
        .onTapGesture { if selecting { toggle(m) } else { openFile(m) } }
        .contextMenu {
            if !selecting {
                Button { goToChat(m) } label: { goToChatLabel }
            }
        }
    }

    /// The kept copy if there is one (the Documents auto-download, or one opened before), else
    /// downloaded and decrypted, then shown in the same file page the chat uses. One at a time.
    private func openFile(_ m: Message) {
        guard openingFile == nil else { return }
        openingFile = m.id
        Task {
            let url = await Self.shareFile(m, cid: cid)
            // Kept where the chat's own open looks first, so the next tap opens at once. Off the
            // main thread (audit A55 follow-up, 2026-11-26): a whole file read and written again.
            if let url {
                let id = m.id, name = m.fileName
                await Task.detached(priority: .userInitiated) {
                    if DocumentPrefetch.cached(id: id, fileName: name) == nil,
                       let data = try? Data(contentsOf: url) {
                        DocumentPrefetch.write(data, to: DocumentPrefetch.localURL(id: id, fileName: name))
                    }
                }.value
            }
            await MainActor.run {
                openingFile = nil
                guard let url else { fileOpenFailed = true; return }
                if !ChatRestrictions.isOn(.noSaving, cid: cid) {
                    SingleFilePreviewController.present(url)
                } else if url.pathExtension.lowercased() == "pdf" {
                    restrictedPDF = PDFDocWrap(url: url, title: m.fileName ?? url.lastPathComponent)
                } else {
                    restrictedFile = PreviewFile(url: DocumentPrefetch.previewURL(for: url))
                }
            }
        }
    }

    private func fileMeta(_ m: Message) -> String {
        guard let size = m.fileSize, size > 0 else { return "File" }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    // MARK: - Item context menu (media + gifs + voice)

    // A synthetic album child carries "<messageId>-<index>"; its real message is the ALBUM. Firestore
    // ids never contain "-", so the first segment is always the parent.
    /// Hidden by me, or past its disappearing time (audit 2026-10-20: expired media stayed in every
    /// tab until the server's purge).
    static func isGone(_ m: Message) -> Bool {
        HiddenMessages.isHidden(m.id) || (m.expiresAt.map { $0 <= ServerClock.now } ?? false)   // server time (audit A60, 2026-11-26)
            || m.predatesThisDevice   // sealed before this phone's keys: never opens here (owner 2026-11-10)
    }
    /// The real message behind a tile. A text message's id is its client id, a UUID full of
    /// dashes, so "before the first dash" is only right for an album child, whose id is not a
    /// message of its own (audit 2026-10-20: my link messages were treated as album children).
    private func parentMessageId(_ id: String) -> String {
        if all.contains(where: { $0.id == id }) { return id }
        guard let dash = id.lastIndex(of: "-") else { return id }
        return String(id[..<dash])
    }

    /// ⛔ HIS OWN OUTLINE BUBBLE, NOT `bubble.left` — owner, 2026-08-23: "go to chat icon update use
    /// my custom chat icon the Outline". `ic_chat_outline` is already in the bundle; the Settings
    /// page has drawn it for weeks and the long-press menus were the last place still on Apple's.
    ///
    /// ⚠️ `MenuIcon` RATHER THAN A PLAIN `Image`, and that is the whole reason this is a property.
    /// SwiftUI hands a `.contextMenu` to UIKit, which builds a real `UIMenu` and tints its images
    /// with the PRESENTING view's `tintColor` — somewhere no SwiftUI `.tint` reaches. A template
    /// image put here would come out system blue, which is his 2026-08-16 report about these exact
    /// three menus. `MenuIcon(ink:)` bakes the colour into the bitmap so there is no tint to take.
    @ViewBuilder private var goToChatLabel: some View {
        Label { Text("Go to Chat") } icon: { MenuIcon("ic_chat_outline", ink: .label) }
    }

    @ViewBuilder private func itemMenu(_ m: Message) -> some View {
        Button { goToChat(m) } label: { goToChatLabel }
        if !ChatRestrictions.isOn(.noSaving, cid: cid) {   // Disable Sharing › No Saving
            Button { share(m) } label: { Label { Text("Share") } icon: { Image("ic_link_share").renderingMode(.template) } }
        }
        Button {
            withAnimation(Self.selectionFade) { selecting = true; selection = [m.id] }
        } label: { Label("Select", systemImage: "checkmark.circle") }
        // Delete-for-everyone is only for MY OWN media â€” received media can't be deleted from the server.
        // Not offered on album CHILDREN: the server only knows the album message, and a per-item delete
        // by synthetic id would silently do nothing (deleteSelected already filters them out).
        if m.authorId == AuthService.shared.uid, m.id == parentMessageId(m.id) {
            Button(role: .destructive) { selection = [m.id]; confirmDelete = true } label: { Label("Delete", systemImage: "trash") }
        }
    }

    // MARK: - Actions

    private func tap(_ m: Message) {
        if selecting { toggle(m) }
        else if m.isVideo { flyOpen(m, poster: m.thumbUrl) { viewerVideo = m } }
        else if m.isGif { goToChat(m) }
        else if m.isImage { flyOpen(m, poster: m.imageUrl) { viewerImage = m } }
    }

    // OPEN LIKE THE CHAT: fly only the media out of its tile (MediaOpen), then reveal the viewer.
    // This screen used the system .zoom while the conversation flew - the SAME viewer opened with two
    // different animations depending on where you tapped, and the zoom transition's own interactive
    // dismiss pan ran ALONGSIDE MediaDismissHost's, two gestures fighting over one close. The tile's
    // rect is already registered (MediaRectReporter, the drag-close's landing target), so the open now
    // reads the same registry the close lands on - one pipeline, both directions, every entry point.
    private func flyOpen(_ m: Message, poster: String?, present rawPresent: @escaping () -> Void) {
        // Through the gate: a tap arriving while the previous viewer is still dismissing used to be
        // swallowed by SwiftUI (user: "when I close an image and click again fast it doesn't work").
        let present = { MediaPresentGate.present(rawPresent) }
        let key = MediaOpenRects.key(.gallery, m.id)
        // Resolves through BOTH cache tiers â€” memory only was why the first tap after returning from
        // the background slid up from the bottom instead of flying. See MediaOpen.flyOrPresent.
        MediaOpen.flyOrPresent(imageUrl: poster, rectKey: key, present: present)
    }
    /// ⛔ A HUNDRED AT A TIME, AND THE HUNDRED-AND-FIRST TAP SIMPLY DOES NOT TAKE — owner,
    /// 2026-08-23: "user can selete only 100 images one time".
    ///
    /// The ceiling is real work, not a policy: Delete walks the selection one message at a time,
    /// each a document read, a write and a Storage sweep, and Share resolves every item's bytes
    /// before the sheet can open. Four hundred of either is a screen that looks frozen.
    ///
    /// ⚠️ IT REFUSES QUIETLY, AND DELIBERATELY. A tap that is already at the ceiling gives the
    /// rejection haptic and nothing else — no alert, because an alert on the 101st of 400 taps is a
    /// dialog he has to dismiss to carry on doing the thing it is telling him he cannot do. The
    /// count in the toolbar is what says where he is.
    static let selectionCap = 100

    private func toggle(_ m: Message) {
        if selection.contains(m.id) {
            withAnimation(Self.selectionFade) { _ = selection.remove(m.id) }
            return
        }
        guard selection.count < Self.selectionCap else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            return
        }
        withAnimation(Self.selectionFade) { _ = selection.insert(m.id) }
    }

    /// Everything on this tab, up to the ceiling — his "if user click selete all otomatic selete
    /// only 100".
    ///
    /// ⚠️ THIS CONTROL DID NOT EXIST BEFORE TODAY. He described what Select All should do, and the
    /// gallery's "…" menu only ever offered Select. It is added here rather than invented elsewhere
    /// because that menu is already where selection is turned on, and it takes the FIRST hundred in
    /// the order the grid shows them, which is newest first — the same order his finger would go in.
    private func selectAll() {
        selection = Set(currentItems.prefix(Self.selectionCap).map(\.id))
    }

    private func exitSelection() {
        withAnimation(Self.selectionFade) { selecting = false; selection = [] }
    }

    /// Select mode coming and going, and a tile's tick: a 0.2 s fade, the length the reference app
    /// gives its selection checks. Only opacity and a symbol swap, so it is the same with Reduce Motion.
    private static var selectionFade: Animation { .easeInOut(duration: 0.2) }

    // Go to Chat (popToViewController: land directly on the conversation, no profile shown).
    // We do NOT dismiss the gallery ourselves â€” dismiss() pops us to the PROFILE (a visible flash), and
    // racing it with the profile-pop over-unwound to the chat list. Instead, just tell the open ThreadView
    // to drop its ENTIRE profileâ†’gallery branch at once (showContactInfo = false pops both in one
    // animation), then it scrolls to + briefly flashes the message.
    private func goToChat(_ m: Message) {
        // An album child jumps to its ALBUM message â€” the chat has one row per album, keyed by the
        // parent id; the synthetic per-item id matches no row.
        let mid = parentMessageId(m.id)
        // No chat underneath (audit 2026-11-26 A34): the post found no ThreadView for this cid and
        // did nothing, or moved one kept in another tab. The opener takes it instead.
        if let onGoToChat { onGoToChat(mid); return }
        NotificationCenter.default.post(name: .goToMessage, object: GoToMessage(cid: cid, messageId: mid))
    }

    /// ⛔ ONE DELETE, TWO MECHANISMS, AND HE IS NEVER ASKED WHICH — owner, 2026-08-23: "do not show
    /// different delete options … the app should silently split the selected items internally and
    /// apply the correct logic to each item".
    ///
    /// Mine go for everyone, theirs go for me. That is not a policy we chose: it is the only pair
    /// that CAN happen. The server refuses a delete of somebody else's message, so the old version —
    /// which filtered the selection down to my own and deleted those — did exactly half the job
    /// silently. Select four things, two of them theirs, tap Delete, and two of them stayed on
    /// screen with no error anywhere. That is the bug underneath his request.
    ///
    /// "For me" is the same local hide the chat's own Delete for Me uses, so a photo removed here is
    /// removed in the conversation too, and one removed there no longer comes back in this grid —
    /// see `expandedAll`, which had never consulted that list.
    ///
    /// ⚠️ AN ALBUM CHILD HIDES BY ITS SYNTHETIC ID (`<parent>-<index>`), which is the id this grid
    /// shows it under. The chat has one row for the whole album and will still draw it. Hiding
    /// somebody else's single photo out of their album of four is not a thing the chat can express,
    /// and pretending otherwise would mean hiding all four.
    private func deleteSelected() {
        let me = AuthService.shared.uid
        // Resolved against the EXPANDED list, because that is what the grid selects from — an album
        // child is not in `all` under the id the tile carries.
        let picked = expandedAll.filter { selection.contains($0.id) }
        // My own album photos picked one by one are hidden here like anyone else's: the server
        // knows only the album message, and a delete by the tile's id was refused (audit 2026-10-20).
        // Past the delete-for-everyone window (remote limit deleteForEveryoneHours) my own goes the
        // same way as theirs: hidden on this phone only.
        let mine = Set(picked.filter { $0.authorId == me && $0.id == parentMessageId($0.id)
                                       && ChatService.ownDeleteForEveryoneOpen($0, cid: cid) }.map(\.id))
        // ⛔ A group has no Delete for Me (owner 2026-10-26): there, only what can go for everyone goes.
        let theirs = ChatService.deletesOnlyForEveryone(cid: cid) ? Set<String>() : Set(picked.map(\.id)).subtracting(mine)
        // Hidden BEFORE the awaits, so the grid can drop everything in one pass below rather than
        // theirs vanishing a beat ahead of mine.
        HiddenMessages.hide(theirs)   // one store + one post for the whole pick (audit A21, 2026-11-26)
        let ids = mine.union(theirs)
        let kept = Set(picked.map(\.id)).subtracting(ids).count
        Task {
            // 2026-09-24 fix-all #233: the result was thrown away, so a refused delete vanished
            // from the grid as if it had worked and came back on the next open. A refused item
            // stays in the grid and the chat's failure alert says so.
            var refused = Set<String>()
            for id in mine {
                let ok = await ChatService.deleteMessage(cid: cid, messageId: id)
                if !ok { refused.insert(id) }
            }
            let gone = ids.subtracting(refused)
            await MainActor.run {
                var next = all
                next.removeAll { gone.contains($0.id) }
                // The deleted tiles fade out and the rest slide up into the gap; the selection
                // circles and the bottom bar leave in the same animation.
                let anim: Animation? = UIAccessibility.isReduceMotionEnabled ? nil : Animation.easeInOut(duration: 0.25)
                withAnimation(anim) {
                    replaceAll(next)
                    exitSelection()
                }
                GalleryCache.store[cid] = next   // keep the reopen cache in sync (no deleted-media flash)
                GalleryDiskCache.shared.store(cid, Self.galleryRelevant(next))   // and the relaunch copy
                if !refused.isEmpty { deleteFailed = true }
                // In a group what cannot go for everyone stays; say so rather than nothing.
                else if kept > 0 { ToastNotice.show(kept == 1 ? "1 item can't be deleted for everyone" : "\(kept) items can't be deleted for everyone") }
            }
        }
    }

    private func share(_ m: Message) {
        guard !ChatRestrictions.isOn(.noSaving, cid: cid) else { sharingBlocked = true; return }
        prepareShare([m])
    }
    private func shareSelected() {
        guard !preparingShare else { return }
        // Owner, 2026-10-06 (Share "still not working"): a chat with saving turned off made this
        // tap do nothing at all. It now says why.
        guard !ChatRestrictions.isOn(.noSaving, cid: cid) else { sharingBlocked = true; return }
        // The expanded list, as Delete uses: album photos are selected under their own tile ids,
        // which `all` does not have, so they were dropped without a word (audit 2026-10-20).
        prepareShare(expandedAll.filter { selection.contains($0.id) })
    }

    /// ⛔ THE SHARE SHEET IS PRESENTED BY UIKIT, ON THE TOP-MOST SCREEN — owner, 2026-10-06, second
    /// report: Share "still" did nothing. It went through a SwiftUI `.sheet` hung on this page, and
    /// this page is itself a full-screen cover; a sheet asked for there while anything else is
    /// presented or leaving is dropped without a word. Presenting on the top-most controller is the
    /// path the rest of the app uses (WebLink.topViewController) and cannot be dropped that way.
    private func presentShareSheet(_ items: [Any]) {
        guard let top = WebLink.topViewController() else { shareFailed = true; return }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let pop = vc.popoverPresentationController {   // iPad: anchor it somewhere sensible
            pop.sourceView = top.view
            pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
        }
        top.present(vc, animated: true)
    }

    /// ⛔ ONE PATH FOR EVERY KIND OF ITEM — owner, 2026-10-06: "the share button sometimes works,
    /// sometimes not". It depended on WHAT was picked: photos turned into share items, but a file,
    /// a GIF or a link gave nothing (a link only went out when nothing else was picked), so a
    /// selection that happened to hold them shared less than it showed, or nothing at all. And one
    /// download that hung left the spinner up and the button dead.
    ///
    /// Now each item becomes something shareable by its kind (`shareItem`), all of them are fetched
    /// at once and put back in the order they were picked, nothing is dropped for being the "wrong"
    /// type, each item gives up after 15s instead of holding the rest, and when nothing at all could
    /// be prepared the person is told rather than left looking at a button that did nothing.
    private func prepareShare(_ picked: [Message]) {
        guard !picked.isEmpty else { return }
        let cid = self.cid
        preparingShare = true
        Task {
            var out: [(Int, Any)] = []
            await withTaskGroup(of: (Int, Any?).self) { group in
                for (i, m) in picked.enumerated() {
                    group.addTask { (i, await Self.withTimeout(15) { await Self.shareItem(m, cid: cid, index: i) }) }
                }
                for await (i, item) in group { if let item { out.append((i, item)) } }
            }
            let items: [Any] = out.sorted { $0.0 < $1.0 }.map { $0.1 }
            await MainActor.run {
                preparingShare = false
                if items.isEmpty { shareFailed = true } else { presentShareSheet(items) }
            }
        }
    }

    /// The shareable form of one message, by kind: a link as its URL, a voice note / video / file /
    /// GIF as a file, a photo as the picture, plain text as text. nil only when it truly cannot be
    /// had (gone from the server, no network).
    static func shareItem(_ m: Message, cid: String, index: Int) async -> Any? {
        if m.isAudio { return await shareAudio(m, cid: cid, index: index) }
        if m.type == "video" { return await shareVideo(m, cid: cid) }
        if m.isFile { return await shareFile(m, cid: cid) }
        if m.isGif { return await shareGif(m, index: index) }
        if m.isImage { return await shareImage(m, cid: cid) }
        if let url = firstURL(in: m.text) { return url }
        return m.text.isEmpty ? nil : m.text
    }

    /// First of `op` and a timer; nil when the timer wins (the slow item is cancelled, the others go).
    private static func withTimeout(_ seconds: Double, _ op: @escaping () async -> Any?) async -> Any? {
        await withTaskGroup(of: Any?.self) { g in
            g.addTask { await op() }
            g.addTask { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)); return nil }
            let first = await g.next() ?? nil
            g.cancelAll()
            return first
        }
    }

    /// A document as a file with its own (sanitised) name: the copy the Documents auto-download
    /// already holds, else downloaded and decrypted the way opening it does.
    /// Not private: the chat's multi-action swipe saves a document to Files through it (2026-11-08).
    static func shareFile(_ m: Message, cid: String) async -> URL? {
        let safe = DocumentPrefetch.safeName(m.fileName)
        // The copy and the write below run off the main thread (audit A55 follow-up, 2026-11-26).
        let id = m.id
        if let local = DocumentPrefetch.cached(id: m.id, fileName: m.fileName) {
            return await Task.detached(priority: .userInitiated) {
                Self.copyForShare(local, name: safe, id: id)
            }.value
        }
        // L-6: an "r2:" group or channel file goes through a signed link first.
        guard let s = m.fileUrl, !s.isEmpty, let meta = m.enc,
              let cipher = try? await MediaSession.fieldData(s, via: (cid: cid, mid: m.id)),
              let data = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) else { return nil }
        let box = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(m.id)", isDirectory: true)
        let dest = box.appendingPathComponent(safe)
        let wrote = await Task.detached(priority: .userInitiated) { () -> Bool in
            try? FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
            return (try? data.write(to: dest)) != nil
        }.value
        return wrote ? dest : nil
    }

    /// A GIF as a .gif file, so it stays animated where it lands. GIFs are public URLs (not E2EE):
    /// the bubble's byte cache first, else a plain download.
    private static func shareGif(_ m: Message, index: Int) async -> Any? {
        guard let s = m.imageUrl, let url = URL(string: s) else { return nil }
        var data = GifBytesCache.data(s)
        if data == nil, let (d, _) = try? await URLSession.shared.data(from: url) {
            GifBytesCache.store(d, s); data = d
        }
        guard let data else { return url }   // at worst the link to it
        let box = FileManager.default.temporaryDirectory.appendingPathComponent("share-gif", isDirectory: true)
        try? FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let dest = box.appendingPathComponent(index == 0 ? "GIF.gif" : "GIF \(index + 1).gif")
        try? FileManager.default.removeItem(at: dest)
        return (try? data.write(to: dest)) != nil ? dest : url
    }

    /// A copy in tmp under the readable name, so the receiving app never sees our cache path.
    /// `nonisolated`: `shareFile` runs it off the main thread.
    nonisolated private static func copyForShare(_ src: URL, name: String, id: String) -> URL? {
        let box = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(id)", isDirectory: true)
        try? FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
        let dest = box.appendingPathComponent(name)
        try? FileManager.default.removeItem(at: dest)
        return (try? FileManager.default.copyItem(at: src, to: dest)) != nil ? dest : src
    }

    /// The full-quality image behind a message, for sharing (nil for non-images / failures).
    ///
    /// ⚠️ THE PHONE'S OWN COPY FIRST, and that is the second half of the "it opens late" report.
    /// This went straight to the network and decrypted the photo again every single time, even
    /// though the tile you are looking at was drawn from a picture `DiskImageCache` already holds:
    /// SecureImageView writes the ORIGINAL decrypted bytes to disk the first time a photo is seen.
    /// So Share paid for a download of something the app had in hand.
    ///
    /// The raw file, not `image(for:)`: that one returns the display-bounded bitmap, which would
    /// share a downscaled copy of your own photo. The memory tier is the fallback under it, and the
    /// download stays as the last resort for a photo this phone no longer keeps.
    ///
    /// `static`, so the parallel fetch below hands the task group a message and a cid rather than
    /// the whole view.
    private static func shareImage(_ m: Message, cid: String) async -> UIImage? {
        if let data = m.localImageData { return UIImage(data: data) }
        guard m.isImage, let s = m.imageUrl else { return nil }
        if let raw = await DiskImageCache.shared.rawData(for: s), let ui = UIImage(data: raw) { return ui }
        if let mem = DiskImageCache.shared.memoryImage(s) { return mem }
        guard let meta = m.enc,
              let cipher = try? await MediaSession.fieldData(s, via: (cid: cid, mid: m.id)),   // L-28: r2 too
              let dec = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) else { return nil }
        return UIImage(data: dec)
    }

    /// A voice note as a file to share. The decrypted copy in `AudioCache` first (my own note is
    /// cached under its clientId too, as the player knows); a note this phone never fetched is
    /// downloaded, decrypted and kept there, the same as playing it would. The share goes out as a
    /// COPY in tmp with a readable name, so the receiving app never sees a Firestore id, and the
    /// cache file itself is never handed to another app.
    private static func shareAudio(_ m: Message, cid: String, index: Int) async -> URL? {
        var src = AudioCache.url(for: m.id) ?? m.clientId.flatMap { AudioCache.url(for: $0) }
        if src == nil, let data = m.localAudioData { src = AudioCache.store(data, for: m.id) }
        if src == nil, let s = m.audioUrl, !s.isEmpty, let meta = m.enc,
           let cipher = try? await MediaSession.fieldData(s, via: (cid: cid, mid: m.id)),   // L-28: r2 too
           let data = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) {
            src = AudioCache.store(data, for: m.id)
        }
        guard let src else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("share-voice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // A note's file is Opus in CAF since 2026-11-01, whatever the cache calls it; the shared
        // file has to say what it is or other apps refuse it.
        let head = (try? FileHandle(forReadingFrom: src))?.readData(ofLength: 4)
        let ext = head == Data("caff".utf8) ? "caf" : "m4a"
        let dest = dir.appendingPathComponent(index == 0 ? "Voice message.\(ext)" : "Voice message \(index + 1).\(ext)")
        try? FileManager.default.removeItem(at: dest)
        guard (try? FileManager.default.copyItem(at: src, to: dest)) != nil else { return nil }
        return dest
    }

    /// A video as a file to share. Same order as the player's `load()`: the decrypted copy in
    /// `VideoCache`, then my own clip still at `localMediaURL`, then the ONE shared download job
    /// (`MediaDownloads`), never a second fetch beside it. nil when the clip is gone from the server.
    private static func shareVideo(_ m: Message, cid: String) async -> URL? {
        if let local = VideoCache.url(for: m.id) { return local }
        if let path = m.localMediaURL, FileManager.default.fileExists(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        guard !DeadMedia.contains(m.id), let s = m.videoUrl, !s.isEmpty, m.enc != nil else { return nil }
        _ = await MainActor.run { () -> Task<Bool, Never> in
            Task { @MainActor in
                await MediaDownloads.shared.download(
                    s, priority: .user,
                    finish: MediaFetch.videoFinisher(url: s, enc: m.enc, cid: cid,
                                                     messageId: m.id, authorId: m.authorId))
            }
        }.value
        return VideoCache.url(for: m.id)
    }

    private func durationLabel(_ d: Double?) -> String {
        let s = Int(d ?? 0); return String(format: "%d:%02d", s / 60, s % 60)
    }

    private func emptyState(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.secondary)
            Text(text).font(.headline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.top, 80)
    }

    // First URL in a string, via the system data detector (handles bare domains + http links).
    static func firstURL(in text: String) -> URL? {
        guard !text.isEmpty,
              let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        return det.firstMatch(in: text, range: range)?.url
    }
}

/// ⛔ TAKES THE HAIRLINE OFF THIS SCREEN'S NAVIGATION BAR (owner, 2026-08-21: "toheader has broder
/// ios 26 never had top border").
///
/// The line under the header is the bar's SHADOW, which UIKit draws whenever content scrolls beneath
/// it. There is no SwiftUI modifier for it: `.toolbarBackground(.hidden)` takes the material away
/// with it and leaves photographs sliding raw behind the title, which is the opposite of what this
/// screen wants. The one property is `UINavigationBarAppearance.shadowColor`.
///
/// ⚠️ IT IS SET ON THE NAVIGATION ITEM, NOT THE BAR. The bar is shared by every screen in the stack,
/// so clearing it there would silently take the hairline off the pages this one was pushed from and
/// leave it off after popping back. An appearance on `navigationItem` belongs to this screen alone
/// and is put back by the system on the way out.
///
/// ⚠️ AND IT IS A COPY OF WHAT IS ALREADY THERE, not a fresh appearance. A new
/// `UINavigationBarAppearance()` starts transparent and would take this bar's glass with it — the
/// same trade the segmented control lost twice. Only `shadowColor` changes.
///
/// ⚠️ DO NOT REACH FOR THIS ON THE CHAT LIST. It was tried there on 2026-09-11 for his "top header
/// is using border" and it is the wrong tool — but NOT for the reason first written here, which was
/// wrong and is corrected rather than deleted so the mistake is not made again.
///
/// ⚠️ THE CLAIM WAS THAT `ChatNavigationItem`'s APPEARANCE WORK REACHES THE CHAT LIST. It does not:
/// `ChatNavigationItem` is `ThreadView`'s and `OfficialChatView`'s, and has never touched the chat
/// list. Reasoning from it cost two rounds of telling him his report was the system's chrome when it
/// was not. (It nilled the per-item appearances when this was written; since 2026-09-16 it applies
/// the same material the chat list does, which changes nothing about whose item it touches.)
///
/// What his report actually was: the chat list's bar sits in its transparent SCROLL-EDGE appearance
/// and never leaves it, because the list is a `UITableView` inside a representable and the bar has
/// no scroll view of its own to watch. With no material behind them, the toolbar buttons' glass
/// edges are the only thing drawn, which reads as an outline. Fixed in `MainShell` with
/// `.toolbarBackground(.visible, for: .navigationBar)` — one line, and not an appearance override,
/// which is the thing that drew the band in build 282.
///
/// This type stays what it always was: the MEDIA GALLERY's hairline remover. It is still the wrong
/// tool for the chat list, because the chat list's problem was a missing background rather than an
/// unwanted shadow.
/// The pager's live offset, in page units. A reference, so writing it does not re-run the gallery.
@Observable final class PagerProgress { var value: CGFloat = 0 }

/// The tab bar, reading the live offset in ITS OWN body so only it redraws while the pages move.
private struct LiveTabBar: View {
    let titles: [String]
    @Binding var selection: Int
    let progress: PagerProgress
    var body: some View {
        MediaTabBar(titles: titles, selection: $selection, progress: progress.value)
    }
}

/// Pins the navigation bar's own `overrideUserInterfaceStyle` while this view is mounted and puts
/// back what it found when it goes.
private struct NavBarStyle: UIViewRepresentable {
    let style: UIUserInterfaceStyle

    final class Coordinator {
        weak var bar: UINavigationBar?
        var previous: UIUserInterfaceStyle = .unspecified
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        let c = context.coordinator, style = style
        DispatchQueue.main.async {   // attached to its controller only after this pass
            var r: UIResponder? = uiView
            while let next = r?.next {
                if let vc = next as? UIViewController, let bar = vc.navigationController?.navigationBar {
                    if c.bar !== bar { c.bar = bar; c.previous = bar.overrideUserInterfaceStyle }
                    if bar.overrideUserInterfaceStyle != style { bar.overrideUserInterfaceStyle = style }
                    return
                }
                r = next
            }
        }
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.bar?.overrideUserInterfaceStyle = coordinator.previous
    }
}

private struct NavBarNoHairline: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.isUserInteractionEnabled = false
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        // Next runloop turn: SwiftUI has not attached this view to its hosting controller yet on the
        // pass that builds it, so the responder chain has nowhere to walk.
        DispatchQueue.main.async {
            var responder: UIResponder? = uiView
            while let next = responder?.next {
                if let vc = next as? UIViewController, vc.navigationController != nil {
                    Self.strip(vc); return
                }
                responder = next
            }
        }
    }

    private static func strip(_ vc: UIViewController) {
        guard let bar = vc.navigationController?.navigationBar else { return }
        func cleared(_ source: UINavigationBarAppearance?) -> UINavigationBarAppearance {
            let a = (source?.copy() as? UINavigationBarAppearance) ?? {
                let fresh = UINavigationBarAppearance()
                fresh.configureWithDefaultBackground()
                return fresh
            }()
            a.shadowColor = .clear
            a.shadowImage = UIImage()
            return a
        }
        let item = vc.navigationItem
        item.standardAppearance   = cleared(bar.standardAppearance)
        item.scrollEdgeAppearance = cleared(bar.scrollEdgeAppearance ?? bar.standardAppearance)
        item.compactAppearance    = cleared(bar.compactAppearance ?? bar.standardAppearance)
    }
}
