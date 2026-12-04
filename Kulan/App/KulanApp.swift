import SwiftUI
import StoryUI   // StoryPosterSource: lets the story player read the app's image cache

@main
struct KulanApp: App {
    // Firebase config + APNs/FCM handshake live in the app delegate.
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                // ⛔ EVERY SWITCH IS GREEN WHEN ON — owner, 2026-09-25: "Sign-in alerts" was white on
                // white in dark mode. The app tints itself `.primary` (white at night) and a switch
                // with no tint of its own took it. One rule here instead of one per screen.
                .toggleStyle(SystemGreenSwitch())
                .tint(.primary)   // monochrome: no iOS system-blue anywhere
                .progressViewStyle(FariinSpinnerStyle())   // one spinner everywhere (owner 2026-10-31)
                .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme ?? nil)
                .onOpenURL { url in handleDeepLink(url) }
                // "Hey Siri, call Eric on Fariin", and Fariin calls tapped in Recents (SiriCalls).
                .onContinueUserActivity(SiriCalls.activityTypes[0]) { SiriCalls.handle($0) }
                .onContinueUserActivity(SiriCalls.activityTypes[1]) { SiriCalls.handle($0) }
                .onContinueUserActivity(SiriCalls.activityTypes[2]) { SiriCalls.handle($0) }
                // Someone still on one of the removed tri-arrow icons has a name iOS can no longer
                // resolve — put them back on the default rather than leave them with a broken icon.
                .task { RetiredAppIcons.resetIfInUse() }
                // App update campaigns (2026-10-15): before anything else, signed in or not.
                .task { AppUpdateGate.shared.start() }
                // Voice notes whose send never finished keep a copy of their own bytes so a retry
                // survives a restart. Anything still there after a week belongs to a send nobody is
                // coming back for, so it goes — see AudioRecorder.sweepInFlight.
                .task { AudioRecorder.sweepInFlight() }
                // STORYUI CAN SEE THE APP'S DECODED-IMAGE CACHE, through one closure.
                //
                // A story video is hidden until its first frame is ready for display, the way
                // the reference app's is, and what shows in the meantime is the clip's cover. The player only
                // ever asked StoryUI's own two caches for that cover, and those are cold for a story
                // whose cover came down for the ROW rather than for the viewer — so there was nothing
                // to hold the frame and you saw black. See `StoryPosterSource`.
                //
                // Installed HERE rather than in `StoriesService.init` for two reasons: that singleton
                // is lazy and is not necessarily touched before the viewer opens, and it is not
                // main-actor isolated, which this is. Memory only and synchronous, which is what the
                // hook asks for; a miss falls through to the old path unchanged.
                .task {
                    // ⛔ ONLY A LIVE CALL OF OURS KEEPS THE AUDIO FROM A STORY (owner 2026-10-12: story
                    // sound from the earpiece). Any other `.playAndRecord` is a leftover the story
                    // takes over for the loudspeaker. See `StoryAudioSession.claim`.
                    StoryAudioSession.callIsLive = {
                        let s = CallService.shared.state
                        return (s != .idle && s != .ended) || GroupCallService.shared.isActive
                    }
                    // 2026-10-10: a Stories-page card now holds only its small copy (`StoryImage
                    // .cardPixels`), so the open falls back to that as its first frame.
                    // "Get notifications" in the story menu (owner 2026-10-16).
                    StoryNotifyStore.installSeam()
                    // "Show Stories" in the story menu for a hidden author (owner 2026-12-03).
                    StoryUnhide.installSeam()
                    // 2026-10-17: story view receipts follow the account (owner).
                    StoryReceiptPrefs.start()
                    StoryPosterSource.provider = {
                        DiskImageCache.shared.memoryImage($0)
                            ?? DiskImageCache.shared.memoryImage("\($0)#\(Int(StoryImage.cardPixels))")
                    }
                    StoryPosterSource.fullMedia = { DiskImageCache.shared.memoryImage($0) }
                    // The reaction sticker's emoji, moving, INSIDE its bubble (2026-12-01, the
                    // reference app loops it there), at the emoji's own box.
                    // Owner 2026-12-02: a NORMAL animated emoji (Noto Emoji Animation, CC BY 4.0),
                    // looping with no pause; no custom emoji here any more. An emoji Noto does not
                    // have keeps the still glyph (nil).
                    StoryReactionEffectSeam.animated = { (emoji: String, side: CGFloat) -> AnyView? in
                        NotoEmoji.isAvailable(emoji) ? AnyView(LoopingNotoEmoji(emoji: emoji, side: side)) : nil
                    }
                    // STORYIMG# lines from the story viewer's photo loads (owner 2026-11-29).
                    StoryDiagSeam.log = { DiagLog.add($0) }
                    // A failed or slow story load sends the log (2026-11-29; capped in StoryUI).
                    StoryDiagSeam.flag = { DiagUpload.flag() }
                    // ⛔ AND THE SAME CACHE FOR THE STORY HEADER'S AVATAR, for the same reason one
                    // level down. That view knew only `URLCache.shared`, which nothing else in this
                    // app writes to — so the profile picture the app had just seeded on disk when
                    // the person changed it was invisible to it, and the story header drew a grey
                    // disc and then downloaded a file it already had. The owner's report: "already I
                    // have cache, why is it grey".
                    //
                    // `cachedNow` is memory-only and synchronous so the first frame can already have
                    // the picture; `cached` adds the disk read for the far more common case of a
                    // photo cached in a previous session; `store` hands a fresh download back so the
                    // next surface to ask gets a hit rather than a second fetch.
                    // `smallImageSync`, not `memoryImage`: it is the reader written for avatars,
                    // and it adds a gated disk read to the memory lookup. That is what removes the
                    // grey frame outright rather than shortening it — a photo cached in an earlier
                    // session is on disk with memory cold, which is every cold launch.
                    // 2026-09-25 photo audit: all three go through `ProfilePhotoLoader`, the one
                    // profile-photo pipeline. `load` is the one that matters most: the package's
                    // own URLSession cannot open a `fariin-photo://` name at all.
                    StoryUIImages.cachedNow = { ProfilePhotoLoader.shared.cachedAvatar($0) }
                    StoryUIImages.cached = { await ProfilePhotoLoader.shared.avatar($0) }
                    StoryUIImages.load = { await ProfilePhotoLoader.shared.avatar($0) }
                    StoryUIImages.store = { image, data, url in
                        DiskImageCache.shared.store(image, data: data, for: url)
                    }
                    // And the no-photo circle. `AvatarView` with NO url renders exactly its letter
                    // fallback and never touches the network, so the story header gets the real
                    // component rather than a second drawing of it — same initial, same gradient,
                    // same person, same colour as the chat list and the profile.
                    StoryUIImages.avatarFallback = { name, size in
                        AnyView(AvatarView(name: name, photoUrl: nil, size: size))
                    }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            // .inactive (Control Center, Notification Center, the app switcher on its way) is not a
            // presence change: only active and background write (perf audit 2026-11-11, E7).
            if phase != .inactive { Task { await PresenceService.set(online: phase == .active) } }
            // "Last active" on the Devices screen is only as true as this. Foreground beats,
            // background stops. See DeviceRegistry.startHeartbeat.
            if phase == .active { DeviceRegistry.shared.startHeartbeat() }
            else { DeviceRegistry.shared.stopHeartbeat() }
        }
    }

    // TWO SHAPES, ONE MEANING.
    //   https://fariin.com/u/<handle>  ·  kulan://u/<handle>   open (or start) a chat with them
    //   https://fariin.com/g/<code>    ·  kulan://g/<code>     open the "Join group" sheet
    //
    // The https form is what we now put in every share sheet, because a custom scheme is only a
    // link on a phone that already has the app. Sent to anybody else it is dead text: no page, no
    // preview, nothing to tap. For a messenger, where invites are how anyone new arrives, that is
    // a hole in the product rather than a rough edge. An https link works for all of them, and
    // opens the app for the people who have it.
    //
    // kulan:// is KEPT, not replaced. Links already sent live in other people's chat histories
    // forever, and the fallback pages on fariin.com use the scheme themselves to hop into the app
    // (an https link back to the domain you are already on does not re-trigger a Universal Link).
    private func handleDeepLink(_ url: URL) {
        guard let route = Self.route(from: url) else { return }
        switch route {
        // A Home Screen widget. Only what the widget is showing right now is obeyed: kulan:// can be
        // opened by anything, and the widget data is cleared on sign-out.
        case .widgetChat(let id):
            guard WidgetShared.read().chats.contains(where: { $0.id == id }) else { return }
            AppRouter.shared.pendingChatId = id
        case .widgetStory(let id):
            guard WidgetShared.read().stories.contains(where: { $0.id == id }) else { return }
            Task { @MainActor in
                let repo = StoriesRepository.shared
                for _ in 0..<40 where repo.others.first(where: { $0.authorUid == id }) == nil {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard let g = repo.others.first(where: { $0.authorUid == id }) else { return }
                StoryDoor.open(g, among: repo.others, from: "widget-\(id)", deliveredToMe: true)
            }
        case .widgetAddStory:
            guard WidgetShared.read().signedIn else { return }
            AppRouter.shared.pendingAddStory = true
        case .group(let code):
            guard Flags.groupsEnabled else { return }
            AppRouter.shared.pendingInviteCode = code
        case .user(let handle):
            // 2026-09-24 decision D4: kept, not resolved here. Signed out (or still on the front
            // door, onboarding or the two-step page) the lookup has no session and the link was lost;
            // RootView opens it once the app reaches its main screen, the invite code's pattern.
            AppRouter.shared.pendingUserHandle = handle
        case .name(let name):
            openNameLink(name)
        case .adminInvite(let code):
            AppRouter.shared.pendingAdminInvite = code
        case .call(let key):
            joinCallLink(key: key)
        case .story(let id, let handle):
            // Opened in the app (owner, 2026-10-11). A launch from the link lands before sign-in has
            // finished, so it waits for the uid the way a call link does.
            Task { @MainActor in
                for _ in 0..<40 where AuthService.shared.uid == nil {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                guard AuthService.shared.uid != nil else {
                    // L-48: kept, and opened once the app reaches its main screen (RootView).
                    AppRouter.shared.pendingStoryId = id
                    AppRouter.shared.pendingStoryHandle = handle
                    return
                }
                _ = await StoryDoor.openLink(storyId: id, handle: handle)
            }
        case .stickerSet(let name):
            SharedStickerSetDoor.open(name: name)
        case .post(let name, let cid, let mid):
            // A channel post's link (owner 2026-11-08): the channel, at that post. Waits for a
            // session like a story link.
            guard Flags.groupsEnabled else { return }
            Task { @MainActor in
                for _ in 0..<40 where AuthService.shared.uid == nil {
                    try? await Task.sleep(nanoseconds: 250_000_000)
                }
                let target = ChannelPostLink.Target(name: name, cid: cid, mid: mid)
                // L-48: signed out, kept for the main screen (RootView) instead of dropped.
                guard AuthService.shared.uid != nil else { AppRouter.shared.pendingPostLink = target; return }
                guard !DemoMode.active else { return }
                // A link to an article opens its reader once the channel lands on the post.
                ArticleEntry.openReaderOnLanding()
                _ = await ChannelPostLink.open(target, push: false)
            }
        }
    }

    /// 2026-10-19 groups v2: a bare fariin.com/<name>. People and public groups share one namespace,
    /// so the server says which this is (`resolveUsername` with groups). A group opens its join page;
    /// anything else goes down the /u/ path (`pendingUserHandle`), which opens the person or says
    /// nobody was found. Waits for a session like a call link; signed out, the /u/ path keeps it.
    private func openNameLink(_ name: String) {
        guard Flags.groupsEnabled else { AppRouter.shared.pendingUserHandle = name; return }
        Task { @MainActor in
            for _ in 0..<40 where AuthService.shared.uid == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard AuthService.shared.uid != nil, !DemoMode.active else {
                // L-48: may be a group: RootView resolves it first once signed in.
                AppRouter.shared.pendingUserHandleIsName = AuthService.shared.uid == nil
                AppRouter.shared.pendingUserHandle = name
                return
            }
            let found = await GroupDirectory.resolve(name)
            guard case .group(let cid) = found else {
                AppRouter.shared.pendingUserHandle = name
                return
            }
            GroupDirectory.open(cid: cid, name: name)
        }
    }

    /// A call link joins straight away, the reference app's lobby-less path: no "Join call?" step.
    /// Not over a live call (the busy alert says why), and not before there is a session — a cold
    /// launch from the link reaches here before `AuthService.bootstrap` has set the uid, so this
    /// waits up to ten seconds for it rather than dropping the link. Signed out, it is dropped.
    private func joinCallLink(key: String) {
        Task { @MainActor in
            for _ in 0..<40 where AuthService.shared.uid == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard AuthService.shared.uid != nil else { return }
            guard !GroupCallService.shared.isActive, !GroupCallService.shared.connecting,
                  !CallService.shared.isLive else {
                GroupCallService.presentOverTop(GroupCallService.busyNotice)
                return
            }
            GroupCallService.shared.openLobby(key: key)   // the pre-join screen first (2026-10-06)
        }
    }

    /// ⚠️ `story` CARRIES AN ID THE APP CAN LOOK UP, which is the whole point of the shape — see
    /// `storyLink`. Nothing consumes it yet: opening a shared story inside the app needs the site to
    /// serve `/s/<id>` and the apple-app-site-association file on fariin.com to claim that path, and
    /// neither is done. Parsed now so a link shared today is a link the app already understands the
    /// day those two land, rather than one it has to be taught to recognise afterwards.
    /// `name`: a bare fariin.com/<name> (2026-10-19 groups v2), a person's or a public group's @name.
    /// `post`: a channel post (2026-11-08), fariin.com/<name>/<id> for a public channel or
    /// fariin.com/c/<cid>/<id> for a private one (see `ChannelPostLink`).
    enum DeepLink: Equatable { case user(String), group(String), story(String, handle: String?), call(key: String), name(String), adminInvite(String), widgetChat(String), widgetStory(String), widgetAddStory, post(name: String?, cid: String?, mid: String), stickerSet(String) }

    /// The web host every shared link points at. One constant, because the entitlement, the
    /// apple-app-site-association file on fariin.com and the parser below must all name the same
    /// host or the link quietly opens Safari with no error anywhere.
    static let linkHost = "https://fariin.com"

    /// Built HERE, beside the parser that reads them back, so a change to one shape cannot leave
    /// the other behind. Percent-encoded because a handle is user-supplied text.
    static func userLink(handle: String) -> String {
        "\(linkHost)/u/\(handle.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? handle)"
    }

    /// ⛔ GROUP INVITE LINKS LIVE ON THEIR OWN HOST (owner 2026-10-20): https://group.fariin.com/<code>.
    /// fariin.com/g/<code> is still read, for links already sent.
    static let groupHost = "group.fariin.com"
    /// ⚠️ STILL HANDED OUT ON fariin.com/g/ until group.fariin.com is live (the owner adds it as a
    /// custom domain and the site change is pushed); then set this to true. The app already opens
    /// both forms.
    static let groupHostLive = false
    static func groupLink(code: String) -> String {
        let c = code.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? code
        return groupHostLive ? "https://\(groupHost)/\(c)" : "\(linkHost)/g/\(c)"
    }

    /// ⛔ A STORY'S OWN ADDRESS — owner, 2026-09-11, with what Share was actually putting on his
    /// clipboard pasted in full:
    ///
    ///     https://firebasestorage.googleapis.com:443/v0/b/kulan-2ef85.firebasestorage.app/o/
    ///     stories%2FECBC3CED-…%2Fphoto.jpg?alt=media&token=813b9092-…
    ///
    /// "Please make it a simple link, use my domain."
    ///
    /// ⚠️ AND IT WAS WORSE THAN UGLY. That address is the FILE, not the story: it carries a
    /// permanent unauthenticated download token, so anybody it is forwarded to can fetch the picture
    /// for ever, with no account, after the story has expired and after it has been deleted. Sharing
    /// a story must hand over a reference the app and the site can decide about, not a key to the
    /// bucket.
    ///
    /// ⛔ SHORT, AND IT NAMES THE AUTHOR (owner, 2026-10-11, "make it short"): fariin.com/<username>/s/<id>,
    /// the reference app's shape. The username is what lets someone the story was never sent to find
    /// it on the author's public stories. No username yet: the old /s/<id> form, still understood.
    static func storyLink(id: String, handle: String? = nil) -> String {
        let short = StoryLinkId.short(id)   // an old UUID id goes out as 22 characters
        let i = short.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? short
        let h = (handle ?? ProfileStore.shared.me?.handle ?? "").trimmingCharacters(in: .whitespaces)
        guard !h.isEmpty, let he = h.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return "\(linkHost)/s/\(i)"
        }
        return "\(linkHost)/\(he)/s/\(i)"
    }

    /// One path piece that is safe to use as a Firestore document id (see the note in `route`).
    /// fariin.com's own pages and route prefixes: never a name (the panel refuses them too).
    static let sitePages: Set<String> = ["download", "privacy", "terms", "support", "help", "about", "faq",
        "news", "safety", "security", "reset", "admin", "console", "index", "g", "u", "s", "hc",
        "call", "voice", "video", "link", "addstickers"]

    static func safeSegment(_ value: String) -> Bool {
        !value.isEmpty && !value.contains("/") && value != "." && value != ".."
            && !(value.hasPrefix("__") && value.hasSuffix("__")) && value.count <= 128
    }

    /// Reads either link shape into one answer. Static and pure so it can be tested without a
    /// running app, and so the two shapes cannot drift apart the way parallel parsers do.
    static func route(from url: URL) -> DeepLink? {
        let kind: String
        let value: String

        switch url.scheme?.lowercased() {
        case "kulan":
            // kulan://u/<handle> — the host carries the kind, the path carries the value.
            kind = url.host ?? ""
            value = url.pathComponents.last(where: { $0 != "/" }) ?? ""

        case "https":
            // Only our own domains, and only the paths the site actually claims. Anything
            // else reaching this method is not ours to act on.
            let host = (url.host ?? "").lowercased()
            let parts = url.pathComponents.filter { $0 != "/" }
            // A CALL LINK, the path form (owner, 2026-10-07): https://call.fariin.com/video/<id>
            // or /voice/<id>, the key as exactly 22 base62 characters (`CallLinkKey.compact`).
            // Its own host carries nothing else. The main hosts take the same two paths because
            // one site-association file serves every domain of the site, so iOS hands
            // fariin.com/video/… to us as well. Downstream sees the key in its text form, as ever.
            if host == CallLinkKey.linkHost {
                guard parts.count == 2, parts[0] == "voice" || parts[0] == "video",
                      let key = CallLinkKey(compact: parts[1]) else { return nil }
                return .call(key: key.text)
            }
            // A GROUP LINK on its own host (owner 2026-10-20): the code is the whole path.
            if host == KulanApp.groupHost {
                guard parts.count == 1, Self.safeSegment(parts[0]) else { return nil }
                return .group(parts[0])
            }
            guard host == "fariin.com" || host == "www.fariin.com" else { return nil }
            if parts.count == 2, parts[0] == "voice" || parts[0] == "video" {
                guard let key = CallLinkKey(compact: parts[1]) else { return nil }
                return .call(key: key.text)
            }
            // The OLD call link carries its key in the fragment, not the path: /call/#key=bcdf-ghkm-…
            // Still read, for ever: it sits in old chats. Only a key that parses is accepted.
            if parts == ["call"] {
                let pairs = (url.fragment ?? "").split(separator: "&")
                guard let raw = pairs.first(where: { $0.hasPrefix("key=") })?.dropFirst(4),
                      let key = CallLinkKey(text: String(raw)) else { return nil }
                return .call(key: key.text)
            }
            // The short story link: /<username>/s/<id>.
            if parts.count == 3, parts[1] == "s" {
                let h = parts[0], id = parts[2]
                guard Self.safeSegment(h), Self.safeSegment(id) else { return nil }
                return .story(StoryLinkId.full(id), handle: h)
            }
            // A private channel's post link: /c/<cid>/<post id> (2026-11-08). Opens for its members.
            if parts.count == 3, parts[0] == "c" {
                let c = parts[1], m = parts[2]
                guard Self.safeSegment(c), Self.safeSegment(m),
                      m.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { return nil }
                return .post(name: nil, cid: c, mid: m)
            }
            // A shared sticker set (owner 2026-12-04): /addstickers/<name>.
            if parts.count == 2, parts[0].lowercased() == "addstickers" {
                let n = parts[1]
                guard n.range(of: "^[A-Za-z][A-Za-z0-9_]{3,31}$", options: .regularExpression) != nil else { return nil }
                return .stickerSet(n)
            }
            // A public channel's post link: /<name>/<post id> (2026-11-08). Not one of the site's own
            // two-part paths (/u/, /g/, /a/, /s/ and the rest), which are read below.
            if parts.count == 2 {
                let n = parts[0], m = parts[1]
                if n.range(of: "^[A-Za-z0-9_]{1,30}$", options: .regularExpression) != nil,
                   !Self.sitePages.contains(n.lowercased()), n.lowercased() != "a", n.lowercased() != "c",
                   Self.safeSegment(m), m.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil {
                    return .post(name: n, cid: nil, mid: m)
                }
            }
            // A public link, /<name> (2026-10-19 groups v2): only the shape a name can have, so the
            // site's own pages never read as one. 1 to 30 since 2026-10-26: the admin panel gives
            // groups short names (@a, @fc); people and groups in the app still need 5.
            if parts.count == 1 {
                let n = parts[0]
                guard n.range(of: "^[A-Za-z0-9_]{1,30}$", options: .regularExpression) != nil,
                      !Self.sitePages.contains(n.lowercased())
                else { return nil }
                return .name(n)
            }
            guard parts.count >= 2 else { return nil }
            kind = parts[0]
            value = parts[1]

        default:
            return nil
        }

        guard !value.isEmpty else { return nil }
        // A LINK IS OUTSIDE TEXT (audit, 2026-09-24). `pathComponents` decodes percent escapes, so
        // /u/a%2Fb arrives here as "a/b", and the value ends up as a Firestore document id
        // (`findByHandle` → `usernames/<value>`). `document(_:)` does not fail on a bad id, it raises
        // an ObjC exception nothing can catch, so a hostile link crashed the app on tap. Refused here,
        // once, for all three shapes; no real handle, invite code or story id looks like these.
        guard Self.safeSegment(value) else { return nil }
        let custom = url.scheme?.lowercased() == "kulan"
        switch kind {
        case "u": return .user(value)
        case "g": return .group(value)
        case "a": return .adminInvite(value)   // a channel admin invite (2026-10-29)
        case "s": return .story(StoryLinkId.full(value), handle: nil)
        // The web landing page's "Open in Kulan" button, for a phone that had the app but did not
        // get the universal link: kulan://video/<22-char id>, kulan://voice/<id>, and
        // kulan://call/<bcdf-ghkm-…> for the old form. Custom scheme only; the https shapes were
        // answered above.
        // (A `where` binds to ONE pattern, so each has its own.)
        case "voice" where custom, "video" where custom:
            return CallLinkKey(compact: value).map { .call(key: $0.text) }
        case "call" where custom:
            return CallLinkKey(text: value).map { .call(key: $0.text) }
        case "wchat" where custom: return .widgetChat(value)
        case "wstory" where custom: return .widgetStory(value)
        case "wadd" where custom: return .widgetAddStory
        default:  return nil
        }
    }
}

/// The iOS switch, green when on, whatever the app's accent is (see `.toggleStyle` above).
struct SystemGreenSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Toggle(configuration).toggleStyle(.switch).tint(.green)
    }
}
