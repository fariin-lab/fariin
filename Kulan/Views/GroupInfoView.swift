import SwiftUI
import FirebaseFirestore
import FirebaseFunctions
import Photos

// ⛔ GROUP INFO, IN THE PERSON PROFILE'S DESIGN — owner 2026-10-18: "make it exactly the design the
// user profile is using". The 1:1 page's own pieces (`ProfileInfoRow`, `ProfileMediaCard`,
// `profileSurface`) on the same grey page: the ROUND photo always (never the big photo header; that
// is a person's), name and member count, the actions, the description as an About card (the Fariin
// official chat's), the members, the media, one settings card, and the red card. Who-can-do-what,
// admins, the member list and invites live on Group Settings (`GroupSettingsView`), not here. Edit
// changes the name and the photo (`EditGroupView`).
//
// owner 2026-10-18 (upgrade): labelled tiles in place of the round actions (Call, Video, Share or
// Add, Search), the ••• menu in the top bar with the QR of the invite link beside it, a pinned
// Members · Media · Settings switcher, Member Changes, Media and Storage rows, Save to Photos per
// chat, Encryption, Export Chat and Create a Similar Group. No empty description card any more:
// an "Add group description" link under the count instead. The new pieces are in GroupInfoExtras.
//
// ⛔ owner's mockup 2026-10-19 REPLACES THE LAYOUT ABOVE: a photo group gets the person profile's
// big photo header and its colour; no photo, a glass disc of three faces. Then five glass circles
// (Add, Video, Mute, Search, More), one card (Disappearing, Sounds, Invite link), Group Settings,
// All Members as a cloud of faces, All Media. Nothing else on the page: every other item is in the
// ••• menu (`moreMenuItems`). Glass cards here (`profileGlassSurface`); a person's stay flat.
struct GroupInfoView: View {
    let cid: String
    /// The chat's search, opened from the Search tile (the profile's own wiring).
    let onSearch: (() -> Void)?
    /// Opened from inside the story viewer (its header photo). The viewer keeps the photo it opened
    /// from hidden while it is up, and that is this page's "groupcircle-" slot, so here the photo
    /// reports under no key (owner 2026-10-29: "after profile opened the avatar is not appearing").
    let fromStory: Bool
    init(cid: String, onSearch: (() -> Void)? = nil, fromStory: Bool = false) {
        self.cid = cid; self.onSearch = onSearch; self.fromStory = fromStory
        // ⛔ THE MEDIA ALREADY FETCHED, FROM THE FIRST FRAME (owner 2026-10-31, frame by frame: on
        // Follow the All Media card vanished as this page took over from the visitor page, the rows
        // below jumped up, then it came back and pushed them down). The visitor page fetches this
        // channel's media (`PublicGroupSheet.prefetchMedia`); this page used to start empty and wait.
        _media = State(initialValue: ChatService.cachedSharedMedia(cid) ?? [])
        _mediaHint = State(initialValue: ChatService.SharedMediaPresence.count(cid))
        // The storage figure too, if this chat was measured before (owner 2026-10-31): no blank row.
        _storage = State(initialValue: ChatMediaStorage.known[cid])
    }
    @Environment(\.dismiss) private var dismiss
    private var repo = ConversationsRepository.shared
    private var me: String { AuthService.shared.uid ?? "" }

    @State private var showDescEdit = false
    @State private var descText = ""
    @State private var showDisappear = false
    @State private var pendingDisappear: Int?   // chosen timer awaiting the "for all members" confirm
    @State private var showAdd = false
    @State private var memberAction: MemberAction?
    @State private var notice = ""
    @State private var noticeShown = false
    @State private var profileOf: MemberAction?   // Info on a member's sheet (owner 2026-10-19)
    /// An @name in the description, pushed from THIS page (owner 2026-10-21: it opened with no
    /// animation). The page is itself an `isPresented` destination, and appending to the chats path
    /// from here swapped the stack without a slide; its own destination is the system push.
    @State private var mentionChat: ChatTarget?
    /// My own @name tapped (owner 2026-10-21, "@v does nothing"): My Profile, pushed the same way.
    @State private var mentionSelf = false
    @State private var confirmLeave = false
    @State private var rejoining = false
    @State private var confirmEnd = false
    @State private var confirmClear = false
    @State private var confirmReport = false
    @State private var confirmDelete = false
    @State private var showChannelDelete = false
    /// Clear Messages (owner 2026-11-08): the owner's "delete every message for everyone".
    @State private var confirmClearAll = false
    @State private var clearingAll = false
    /// A refused Leave / Delete Group. Both used to close the page on `try?` whatever happened.
    @State private var actionError: String?
    /// The members in page order, re-sorted only when `membersKey` changes (see `memberIds`).
    @State private var sortedIds: [String] = []
    /// Ends the previous notice's timer, so a second notice gets its full time on screen.
    @State private var noticeTask: Task<Void, Never>?
    /// The first load of the link code and the media figures has run (see the `.task` in `core`).
    @State private var figuresLoaded = false
    @State private var media: [Message] = []
    /// How many media this chat had last time (ChatService.SharedMediaPresence, on disk): reserves
    /// the All Media card with placeholder tiles on the first frame, as the person page does, so it
    /// does not appear late and push Members down. 0 = never had media, nothing is drawn.
    @State private var mediaHint = 0
    @State private var showAllMedia = false
    /// A channel's articles, loaded here so All Media opens with its Articles tab already known
    /// (owner 2026-12-03: the Articles and Drafts rows moved into All Media as a tab). nil = not a
    /// channel, or articles are off for it.
    @State private var channelArticles: ChannelArticlesModel?
    @State private var viewerImage: Message?
    @State private var viewerVideo: Message?
    @State private var showCall = false
    @State private var showSoloCall = false
    @State private var showInvite = false
    /// The invite link being shared through the app's Send To sheet (Share Group).
    @State private var shareGroupText: String?
    @State private var showMemberLink = false
    @State private var showAllMembers = false   // the members header's search, and See All under the first five
    @State private var showSounds = false
    @State private var showSettings = false
    @State private var showStats = false
    /// The channel's Followers page, from its own row (owner 2026-10-30: Add Followers was hidden
    /// inside Channel Settings, he could not find it).
    @State private var showFollowers = false
    /// People asking to join, for the admins' Join Requests row (owner 2026-10-20). Its listener
    /// lives in `feeds`, as long as the page (audit 2026-11-26 A23).
    private var joinReqs: [JoinRequest] { feeds.joinReqs }
    /// The call and join-request listeners, owned by a model whose callbacks never hold this page,
    /// so they go when it is popped (audit 2026-11-26 A23; they used to stay for good).
    @State private var feeds = GroupPageFeeds()
    @State private var showJoinRequests = false
    @State private var showEdit = false
    @State private var editAtDescription = false   // Edit Group opened from "Add group description..."
    @State private var showGroupPhoto = false    // tap the photo → the same morph a person's photo uses
    /// A public channel's live stories for someone who does not follow it (owner 2026-12-04: "when
    /// channel I'm not following I can't see stories"). The Stories row only has followed channels.
    @State private var visitorStories: StoryGroup?
    /// The bar while the photo is up (X instead of the back chevron and the story button). Split from
    /// `showGroupPhoto` the way ContactInfoView does it: it fades out on open and back in as the close
    /// BEGINS, with the same 0.28 s ease-out, while `showGroupPhoto` keeps the viewer up until it lands.
    @State private var chromeHiddenForPhoto = false
    /// Add Story tapped below the story minimum: the explaining alert (owner 2026-11-08).
    @State private var storyTooSmall = false
    /// Statistics tapped below the minimum (owner 2026-11-15).
    @State private var statsTooSmall = false
    @State private var photoCloseTick = 0        // toolbar X → viewer close (see ProfilePhotoViewer.closeSignal)
    /// Where the header's photo is drawn, for the viewer's flight. A plain box, not observed: the
    /// header reports it while scrolling and a re-render per frame is the scroll lag of 2026-10-18.
    @State private var artRect = GroupArtRect()
    /// The colour read out of the group's photo (the person profile's own reading, `ProfilePalette`).
    // 2026-10-18 upgrade.
    @State private var showEncryption = false
    @State private var showQR = false
    @State private var showSimilar = false
    @State private var saveChoice: AutoSaveToPhotos.ChatChoice = .standard
    @State private var photosDenied = false
    /// Media, links and files in this chat (the gallery's own count), nil until known.
    @State private var galleryCount: Int?
    /// The messages the storage figure was summed from, so Clear removes exactly those files.
    @State private var storageMessages: [Message] = []
    @State private var storage: ChatMediaStorage.Usage?
    @State private var confirmClearStorage = false
    @State private var showStorage = false
    @State private var exportFile: ExportFile?
    @State private var exportError: String?
    @State private var exporting = false

    struct MemberAction: Identifiable, Hashable { let id: String; let name: String; let isAdmin: Bool }

    /// The group's own document first (owner 2026-10-20: a role given or taken showed only after a
    /// refresh), the chat list's copy until it answers.
    @State private var live = LiveGroupDoc()
    // A group I left this session last (owner 2026-10-25): its info page draws me out of it.
    // ⛔ AND THE FOLLOW LIST'S COPY (owner 2026-10-31, his slowed-down recording: Follow, then a
    // blank page with a spinner, then this page). The visitor page hands over as soon as the follow
    // list holds the channel (`PublicGroupSheet.body`), but this page did not read that list, so it
    // had nothing until its own document answered.
    private var conv: Conversation? {
        live.conv ?? repo.conversations.first { $0.id == cid }
            ?? ChannelFollows.shared.conversations.first { $0.id == cid } ?? FormerGroups.removed[cid]
    }
    private var iAmAdmin: Bool { conv?.isAdmin(me) ?? false }
    private var iAmOwner: Bool { conv?.createdBy == me && !(conv?.createdBy.isEmpty ?? true) }
    /// Not known yet counts as a member, so the page never flashes the left-group rows.
    private var iAmMember: Bool { conv.map { $0.users.contains(me) } ?? true }

    /// Join a public group I left again (owner 2026-10-25). A request when it needs approval.
    private func rejoin() {
        guard !rejoining else { return }
        rejoining = true
        Task {
            do {
                // A channel follows the channel way (owner 2026-10-30: the group join skipped
                // `ChannelService.follow`, so the count and the follow list lagged a minute).
                let outcome: GroupDirectory.JoinResult
                if isChannel {
                    outcome = try await ChannelService.follow(cid: cid) == "requested" ? .requested : .joined
                } else {
                    outcome = try await GroupDirectory.join(cid: cid)
                }
                switch outcome {
                case .joined, .already:
                    FormerGroups.removed[cid] = nil
                    flashNotice(isChannel ? "You're following this channel." : "You joined the group.")
                case .requested:
                    flashNotice("Your request is waiting for an admin.")
                }
            } catch {
                actionError = error.localizedDescription
            }
            rejoining = false
        }
    }
    // Per-flag admin right check (owner = all; legacy admin with no adminRights entry = all).
    private func can(_ r: Conversation.Right) -> Bool { conv?.adminCan(me, r) ?? false }
    // An admin with the matching right can; members can too when the group's permission is on.
    // A member an admin restricted from it may not, whatever the group's switch (2026-10-19 fix round).
    private var canEditInfo: Bool {
        // An ended group is closed: no edits and no new members (audit G1; the rules refuse them).
        guard let c = conv, c.groupMod.state != "ended", !c.fariinLocked else { return false }
        return c.adminCan(me, .changeInfo)
            || (c.membersCanEditInfo && !c.isRestricted(me, .changeInfo, now: Date().timeIntervalSince1970 * 1000))
    }
    private var canAdd: Bool {
        guard let c = conv, c.groupMod.state != "ended", !c.fariinLocked else { return false }
        return c.adminCan(me, .inviteUsers)
            || (c.membersCanAdd && !c.isRestricted(me, .addMembers, now: Date().timeIntervalSince1970 * 1000))
    }
    private var title: String { conv?.title ?? "Group" }
    private var muted: Bool {
        if isFollowerHere { return ChannelFollows.shared.entry(cid)?.isMuted ?? false }
        return conv?.isMuted(me, now: Date().timeIntervalSince1970 * 1000) ?? false
    }
    /// A channel (2026-10-28), and me only following it (not one of its admins).
    private var isChannel: Bool { conv?.isChannel == true }
    /// Outside the channel's admins: a follower, or a visitor (the follower's page, with Follow).
    private var isFollowerHere: Bool { isChannel && !iAmMember }
    /// Really following (2026-10-29: a visitor's page said Following and offered Muted). The
    /// server's yes counts at once (owner 2026-11-20: Leave right after Join waited for the list).
    private var followingNow: Bool { ChannelFollows.shared.followsNow(cid) }
    @State private var unfollowing = false
    @State private var following = false   // a Follow from this page on its way
    @State private var deletingChannel = false   // Delete Channel sent, the server not answered yet
    @State private var confirmChannelReport = false
    @State private var channelReport: ReportTarget?   // the report sheet (2026-11-08)
    @State private var confirmUnfollow = false
    private var pageBackground: Color { Color(uiColor: .systemGroupedBackground) }
    /// The group's photo, only when there is a real one: it decides the big header and the colour.
    private var groupPhoto: String? {
        // A photo saved on this phone shows at once, before its upload lands (owner 2026-11-29).
        let u = pendingPhoto.url(for: cid, fallback: conv?.avatarUrl)
        return ProfilePhotoIndex.hasPicture(u) ? u : nil
    }
    @ObservedObject private var pendingPhoto = PendingGroupPhoto.shared
    private var hasGroupPhoto: Bool { groupPhoto != nil }
    /// ⛔ A GROUP PAGE TAKES NO COLOUR FROM ITS PHOTO (owner 2026-10-19, after seeing it on device):
    /// always the plain grouped background.
    private var palette: ProfilePalette? { nil }
    /// ContactInfoView's bar rule: iOS 26 is handed light for the glass, iOS 27 reads its backdrop.
    private var barScheme: ColorScheme? {
        guard palette != nil else { return nil }
        if #available(iOS 27.0, *) { return .dark }
        return .light
    }
    /// The group's invite link, only while it has one (2026-10-18: a private group shows no Share/QR).
    /// Admins share the link; members only when "Share the group link" is on (owner 2026-10-19,
    /// a course group whose admins keep the door to themselves).
    private var mayShareLink: Bool {
        guard let c = conv else { return false }
        return c.isAdmin(me) || c.isOwner(me) || c.membersCanShareLink
    }
    /// 2026-10-19 groups v2 step 4: the primary link's code from the server (getShareLink), "" when
    /// the group has none. nil until it answers (or when it fails): then the group doc's old
    /// `inviteCode`, which the server still copies there for builds from before.
    @State private var shareCode: String?
    private var inviteLink: String? {
        guard mayShareLink, let code = shareCode ?? conv?.inviteCode, !code.isEmpty,
              let link = URL(string: KulanApp.groupLink(code: code)) else { return nil }
        return link.absoluteString
    }

    /// The same capsule the profile page raises: up on a spring, gone after a second and a half.
    private func flashNotice(_ text: String) {
        Haptics.notify(.warning)
        notice = text
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { noticeShown = true }
        // The previous notice's timer is cancelled: it used to hide this one early.
        noticeTask?.cancel()
        noticeTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) { noticeShown = false }
        }
    }

    var body: some View {
        AnyView(coreWithLoads)
            .overlay(alignment: .bottom) {
                if noticeShown {
                    Text(notice)
                        .font(.subheadline.weight(.medium)).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.horizontal, 24)
                        .padding(.bottom, 40)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                        .allowsHitTesting(false)
                }
            }
            .navigationDestination(isPresented: $showMemberLink) {
                if let link = inviteLink { GroupLinkShareView(title: title, photo: conv?.avatarUrl, link: link) }
            }
            // owner 2026-10-23, third report ("my own @name opens nothing"): the push to My Profile
            // from here never showed; it rises as its own page instead, as Open Profile does.
            .sheet(isPresented: $mentionSelf) {
                NavigationStack { MyProfileView() }.presentationDetents([.large])
            }
            .navigationDestination(item: $mentionChat) { t in
                ThreadView(cid: t.id, title: t.name, photoUrl: t.photo).id(t.id)
            }
            .navigationDestination(item: $profileOf) { m in
                ContactInfoView(cid: ChatService.convId(me, m.id), name: m.name,
                                photoUrl: conv?.photos[m.id], source: .member)
            }
            .sheet(isPresented: $showAllMembers) { GroupMembersSheet(cid: cid) }
            .sheet(isPresented: $showEncryption) { ChatEncryptionSheet() }
            .sheet(isPresented: $showQR) {
                if let link = inviteLink {
                    // A channel's card counts followers and says "follow" (owner 2026-10-30).
                    GroupLinkQRSheet(title: title, link: link, photo: conv?.avatarUrl, memberCount: conv?.users.count,
                                     channelFollowers: isChannel ? (conv?.subscriberCount ?? 0) : nil)
                }
            }
            .sheet(isPresented: $showSimilar) {
                NewGroupView(initial: similarPeople) { t in openCreatedGroup(t) }
            }
            // Export Chat: the decrypted text is deleted the moment the share sheet closes.
            .sheet(item: $exportFile, onDismiss: { DataExport.cleanup() }) { f in ActivityView(items: [f.url]) }
            .modifier(GroupInfoUpgradeDialogs(
                photosDenied: $photosDenied, exportError: $exportError,
                storage: storage, confirmClearStorage: $confirmClearStorage, onClearStorage: clearStorage))
    }

    /// The page and its look. Split from `core` (2026-10-31): the one long chain timed out the
    /// release compiler's type check after the not-yet page joined it.
    private var coreBase: some View {
        // The live conversation arriving swaps the spinner page for the real one: a cross-fade
        // (`conv == nil` flips once; a page opened with the conversation in hand never animates).
        Group {
            if conv == nil { AnyView(notYetPage).transition(.opacity) }
            else { AnyView(page).transition(.opacity) }
        }
            .animation(.easeOut(duration: 0.25), value: conv == nil)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            // Pinned tabs (owner 2026-12-19): a blurred bar with the tab's title, as the reference app.
            .toolbar {
                if let t = tabsTitle, !chromeHiddenForPhoto {
                    ToolbarItem(placement: .principal) { Text(t).font(.headline).foregroundStyle(.primary) }
                }
            }
            .toolbarBackground(tabsTitle != nil ? .visible : .automatic, for: .navigationBar)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .navigationBarBackButtonHidden(chromeHiddenForPhoto)
            // The person profile's bar over a photo (ContactInfoView `coreScrollWithBars`): no
            // material over the picture, the glass scheme for this OS, and the chevron held white
            // by the tint so it stays white through the iOS 26 flip.
            .toolbarColorScheme(barScheme, for: .navigationBar)
            .tint(palette != nil ? Color.white : nil)
            .overlay {
                if showGroupPhoto {
                    // Out of the round photo, landing on the whole picture square, as my own photo
                    // does in Settings (owner 2026-10-19: "now is a circle, make it like Settings").
                    ProfilePhotoViewer(name: title, photoUrl: groupPhoto ?? "",
                                       sourceFrame: artRect.rect, landsSquare: true, squareCrop: true,
                                       squircle: isChannel, closeSignal: photoCloseTick,
                                       onClosingBegan: {
                                           withAnimation(.easeOut(duration: 0.28)) {
                                               chromeHiddenForPhoto = false
                                           }
                                       },
                                       isPresented: $showGroupPhoto)
                        .ignoresSafeArea()
                }
            }
    }

    private var coreMid: some View {
        coreBase
            .modifier(GroupInfoDialogs(cid: cid, current: conv?.disappearSeconds ?? 0,
                                       showDescEdit: $showDescEdit, descText: $descText,
                                       showDisappear: $showDisappear, pendingDisappear: $pendingDisappear,
                                       actionError: $actionError))
            .modifier(GroupInfoExits(cid: cid, conv: conv, me: me,
                                     confirmLeave: $confirmLeave, confirmEnd: $confirmEnd,
                                     confirmClear: $confirmClear,
                                     confirmReport: $confirmReport, confirmDelete: $confirmDelete,
                                     actionError: $actionError, onGone: { dismiss() },
                                     onReported: { flashNotice("Thanks for reporting. We'll take a look.") }))
            // ⛔ THE REFERENCE APP'S DELETE (owner 2026-10-29: "completely redesign, exactly like the
            // reference app"). Read from its PeerInfoScreen.openDeletePeer: a system action sheet,
            // one warning sentence, a red Delete Channel and Cancel. It replaces the full page with
            // its password (that page was the owner's 2026-10-29 ask; this is his newer one). Our
            // words, not theirs.
            // Apple's centred alert (owner 2026-10-29: "use exactly the Apple dialog"): iOS 26 drew
            // the confirmation dialog as a popover hanging off the header, as with Report.
            .alert("Delete \u{201C}\(conv?.title ?? "this channel")\u{201D}?", isPresented: $showChannelDelete) {
                Button("Delete", role: .destructive) { deleteChannel() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every post goes for all its followers. This can't be undone.")
            }
            .alert(isChannel ? "Channel stories aren't open yet" : "Group stories aren't open yet",
                   isPresented: $storyTooSmall) {
                Button("OK", role: .cancel) {}
            } message: {
                let need = AppLimits.shared.groupStoryMinMembers
                let have = conv.map(GroupStoryRights.size) ?? 0
                Text(isChannel
                     ? "Stories open when this channel reaches \(need) followers. It has \(have) now."
                     : "Stories open when this group reaches \(need) members. It has \(have) now.")
            }
            .alert("Clear all messages?", isPresented: $confirmClearAll) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) { clearAllMessages() }
            } message: {
                Text(isChannel
                     // Owner 2026-11-08: "for you and all followers" read as if followers were deleted.
                     ? "All posts in this channel will be deleted for everyone. Your followers stay. You can't undo this."
                     : "All messages in this group will be deleted for everyone. Members stay in the group. You can't undo this.")
            }
            // A full page, pushed (owner 2026-10-18), not a half sheet.
            .sheet(item: Binding(get: { shareGroupText.map { ShareText(id: $0) } },
                                 set: { shareGroupText = $0?.id })) { t in
                SendContactSheet(contactText: t.id)   // the profile's Share with sheet (owner 2026-10-20)
            }
            .navigationDestination(isPresented: $showInvite) {
                InviteLinkSheet(cid: cid, groupTitle: title, groupPhoto: conv?.avatarUrl,
                                initialCode: conv?.inviteCode ?? "", embedded: true)
            }
            .sheet(item: $memberAction) { m in memberSheet(m) }
            .sheet(isPresented: $showAdd) { AddMembersSheet(cid: cid, existing: Set(conv?.users ?? [])) }
            .sheet(isPresented: $showEdit) {
                // Reopened while the new photo uploads: that photo, not the old one (owner 2026-11-29).
                EditGroupView(cid: cid, title: title, photoUrl: pendingPhoto.url(for: cid, fallback: conv?.avatarUrl),
                              description: conv?.groupDescription ?? "", focusDescription: editAtDescription)
            }
            .onChange(of: showEdit) { _, on in if !on { editAtDescription = false } }
            .fullScreenCover(item: $viewerImage) { msg in
                ImageViewerView(message: msg, cid: cid, rectScope: .profile)
            }
            .fullScreenCover(item: $viewerVideo) { msg in
                VideoPlayerScreen(message: msg, cid: cid, clipProvider: { nil }, rectScope: .profile,
                                  onForcedClose: { viewerVideo = nil })
            }
    }

    private var core: some View {
        coreMid
            .navigationDestination(isPresented: $showStorage) {
                ChatStorageView(cid: cid, title: title, messages: storageMessages) {
                    Task { await loadMediaFigures() }
                }
            }
            .navigationDestination(isPresented: $showAllMedia) {
                MediaGalleryView(cid: cid, title: title, photoUrl: conv?.avatarUrl, articles: channelArticles)
            }
            .navigationDestination(isPresented: $showSounds) { SoundsNotificationsView(cid: cid) }
            .navigationDestination(isPresented: $showSettings) { GroupSettingsView(cid: cid) }
            .navigationDestination(isPresented: $showJoinRequests) { GroupRequestsView(cid: cid) }
            .navigationDestination(isPresented: $showFollowers) {
                ChannelFollowersView(cid: cid, count: conv?.followerCount ?? 0)
            }
            .navigationDestination(isPresented: $showStats) { GroupStatsView(cid: cid, title: title, isChannel: conv?.isChannel ?? false) }
            .fullScreenCover(isPresented: $showCall) { GroupCallView() }
            // Nobody to call (owner 2026-10-20): said in a centred alert.
            // One wording with the chat (A11, 2026-10-23): nothing failed, there is nobody to ring.
            .alert("Can't Call", isPresented: $showSoloCall) {
                Button("OK", role: .cancel) {}
            } message: { Text("You're the only one in this group.") }
            // Local first (offline + instant), then the server; a failed load leaves what we have.
            .task {
                live.start(cid)   // roles and rights change in front of you (2026-10-20)
                followGroupCall()
                saveChoice = AutoSaveToPhotos.choice(for: cid)
                if let local = ThreadMessageCache.shared.messages(for: cid) {
                    let localMedia = local
                        .filter { ($0.isImage || $0.isVideo || $0.isAlbum) && !$0.predatesThisDevice && !$0.viewOnce }   // owner 2026-11-10
                        .reversed()
                        .flatMap { $0.expandedGalleryItems(cid: cid) }
                    if !localMedia.isEmpty { setMedia(Array(localMedia), hint: mediaHint) }
                }
                // The same rules as the person page: the server's answer is authoritative; a failed
                // load keeps what we have, and with nothing local drops the remembered guess so no
                // grey tiles wait for media that will never come.
                if let fresh = await ChatService.sharedMedia(cid) {
                    setMedia(fresh, hint: fresh.count)
                } else {
                    setMedia(media, hint: media.count)
                }
            }
            // After a `FirestoreHub.swap` the call and requests listeners follow by themselves
            // (`GroupPageFeeds`), as the group document does (`LiveGroupDoc`).
    }

    /// The group call's live flag, for the Call button; started once per page.
    private func followGroupCall() {
        guard CallFeatures.groupCalls else { return }
        feeds.followCall(cid)   // once; a no-op when already following (audit 2026-11-26 A23)
    }

    /// `core` with its loads and the member-order cache, apart so neither chain grows too long for
    /// the type checker.
    private var coreWithLoads: some View {
        core
            // The gallery count, the storage figure and the link's code: once when the page opens
            // (2026-10-19 fix round: every return from any page ran the server call and the
            // gallery merge again), then only on coming back from a page that can change them.
            .task {
                guard !figuresLoaded else { return }
                figuresLoaded = true
                Task { await loadShareCode() }
                Task { await loadMediaFigures() }
            }
            // The link page (here or under Group Settings) may have reset or turned off the link.
            .onChange(of: showInvite) { _, open in if !open { Task { await loadShareCode() } } }
            .onChange(of: showSettings) { _, open in if !open { Task { await loadShareCode() } } }
            // The gallery or a clear may have changed the figures.
            .onChange(of: showAllMedia) { _, open in if !open { Task { await loadMediaFigures() } } }
            .onChange(of: showStorage) { _, open in if !open { Task { await loadMediaFigures() } } }
            // The member order, sorted again only when the members, admins or names change.
            .onChange(of: membersKey, initial: true) { _, _ in sortedIds = GroupMembers.sorted(conv, me: me) }
            // A channel's articles for the All Media tab: again once the channel itself is known.
            .task(id: isChannel) { await loadChannelArticles() }
    }

    /// The All Media Articles tab's list (`ChannelArticlesModel`), for a channel with articles on.
    @MainActor private func loadChannelArticles() async {
        guard let conv, conv.isChannel, ArticleFeature.writerOn(cid: conv.id) else { return }
        let model = channelArticles ?? ChannelArticlesModel(conv: conv)
        model.conv = conv
        if channelArticles == nil { channelArticles = model }
        await model.reload(me: me)
    }

    /// The All Media card: media, or (a channel) articles even before any media is posted.
    private var showsMediaCard: Bool {
        !media.isEmpty || mediaHint > 0 || channelArticles?.hasContent(me: me) == true
    }

    private func loadShareCode() async {
        guard mayShareLink else { shareCode = nil; return }
        // A failed lookup keeps the group doc's code (see `shareCode`); nothing is changed by it.
        do { shareCode = try await GroupInviteService.shareCode(cid: cid) ?? "" } catch { shareCode = nil }
    }

    // ⛔ THE OWNER'S MOCKUP, AND ONLY WHAT IS IN IT (2026-10-19): the header, five round glass
    // actions, one card of three rows, Group Settings, All Members as a cloud of faces, All Media.
    // Everything else the page used to carry (About, the member rows, storage, export, QR,
    // encryption, a similar group, leave / report / delete) is in the ••• action's menu.
    private var page: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(spacing: 20) {
                AnyView(header)
                AnyView(cards)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        // A tab tapped (owner 2026-12-19): the tab bar goes up under the nav bar.
        .onChange(of: tabsScroll) { _, _ in
            withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo(ProfileTabsSection.scrollID, anchor: .top) }
        }
        }
        // Named so the big header can read its own offset and stretch on a pull.
        .coordinateSpace(name: Self.scrollSpace)
        .modifier(RestrictedCapture(cid: cid))
        // The person profile's page: one flat colour off the photo, washing in when it is read;
        // the plain grouped background for a group with no photo.
        .background { ProfileAdaptiveBackdrop(palette: palette, fallback: pageBackground) }
        .environment(\.profilePalette, palette)
        // A coloured page is always the dark family (the profile's rule, owner 2026-08-19).
        .environment(\.colorScheme, palette != nil ? .dark : scheme)
    }
    @Environment(\.colorScheme) private var scheme
    private static let scrollSpace = "groupInfoScroll"
    /// The pinned tab bar's title for the nav bar, nil while it sits in the page (ProfileTabsSection).
    @State private var tabsTitle: String?
    /// Bumped on a tab tap: the page scrolls the tabs to the top.
    @State private var tabsScroll = 0

    /// ⛔ ONE CARD FOR ABOUT AND THE LINK (owner's mockup 2026-10-26): an "About" title with its
    /// icon, the description left-aligned with every line shown, a thin line, then the public link
    /// row. Either half alone when the group has only one of them.
    private var aboutCard: some View {
        GroupAboutCard(desc: desc, linkName: conv?.publicName ?? "", title: title, cardColor: cardColor,
                       photo: conv?.avatarUrl, memberCount: conv?.users.count, openURL: descLinkAction)
            // The link row's QR card: "Channel · N followers" on a channel (owner 2026-10-30).
            .environment(\.groupQRChannelFollowers, isChannel ? (conv?.subscriberCount ?? 0) : nil)
    }

    /// Links and @usernames in the description (owner 2026-10-21): a web link in the in-app browser,
    /// an @name opens that person's chat on top of this page.
    private var descLinkAction: OpenURLAction {
        OpenURLAction { url in
            switch url.scheme?.lowercased() {
            case "http", "https": WebLink.open(url)
            case "kulan":
                let handle = url.lastPathComponent
                // ⛔ MY OWN @name DOES NOTHING (owner 2026-10-23: "that's my profile, don't open it").
                if handle == (ProfileStore.shared.me?.handle ?? "").lowercased() { return .handled }
                Task { @MainActor in
                    guard let u = await ChatService.findByHandle(handle, allowSelf: true) else { return }
                    if u.id == me { return }
                    mentionChat = ChatTarget(id: ChatService.convId(me, u.id),
                                             name: u.name.isEmpty ? u.handle : u.name, photo: u.photoUrl)
                    // The chat document is written behind the open, as the card door does.
                    Task { _ = try? await ChatService.openConversation(other: u) }
                }
            default: return .discarded
            }
            return .handled
        }
    }

    // ⛔ NOTHING GUESSED BEFORE THE DETAILS ARRIVE (owner 2026-10-30, his recording: Follow flashed
    // "Group · 0 Members", Voice and Video, Leave Group). This one page serves groups and channels,
    // and with no conversation yet every question it asks answers "group": the title fell back to
    // "Group", the count to 0, the buttons and rows to a group's. The reference app's profile page
    // likewise draws nothing of the peer until its data is in (PeerInfoScreen marks itself ready
    // only once `data` is set, and every action starts with `guard let data`). So: an empty page
    // with the system spinner until the conversation lands, and a plain line if it never does.
    @State private var notYetTimedOut = false

    private var notYetPage: some View {
        VStack(spacing: 12) {
            if notYetTimedOut {
                Text("This isn't available right now.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(pageBackground.ignoresSafeArea())
        .task {
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if conv == nil { notYetTimedOut = true }
        }
    }

    @ViewBuilder private var cards: some View {
        if conv?.fariinLocked == true {
            // ⛔ UNAVAILABLE (owner 2026-10-26, the reference app's blocked group): why, and Leave.
            // Nothing else: no settings, members, media or links while the hold lasts.
            Text(ChannelWords.forChat(cid, conv?.groupMod.noticeText ?? ""))
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(16)
                .profileSurface(plain: cardColor)
            exitCard
        } else {
            unlockedCards
            // Keep this below both channel layouts, including the optional media tabs.
            if isChannel, let line = createdLine {
                Text(line)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
            }
        }
    }

    @ViewBuilder private var unlockedCards: some View {
        if isFollowerHere {
            // A follower's channel page (owner 2026-10-29, the reference app's): about, the media and
            // storage rows with Muted, what kind of channel it is, then Unfollow / Report.
            aboutCard
            followerStorageCard
            if showsMediaCard, !ProfileTabsGate.isOn {
                ProfileMediaCard(cid: cid, media: media, hint: mediaHint, cardColor: cardColor,
                                 onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                                 onSeeAll: { showAllMedia = true })
            }
            // Similar Channels (owner 2026-10-31): hidden until there are some.
            SimilarChannelsSection(cid: cid, cardColor: cardColor)
            exitCard
            if ProfileTabsGate.isOn { profileTabs }
        } else {
            memberCards
        }
    }

    // MARK: A follower's channel page (owner 2026-10-29)

    /// Following ✓ (tap: Unfollow?), Share, Search: equal cards, the reference app's channel row.
    /// A follower's (or visitor's) buttons, in the owner's own round circles (owner 2026-10-29: one
    /// design for everyone, not the reference app's square cards): Following or Follow, Mute,
    /// Search, Share.
    private var followerCircles: some View {
        HStack(spacing: 0) {
            // ⛔ LEAVE AND MUTE AT THE TAP (owner 2026-10-31, "never make something jump"): Follow
            // went plus → ring → and only then Leave and Mute pushed in, three buttons becoming four.
            // A follow on its way (`following`) already draws the follower's row, in one smooth change.
            if followingNow || following {
                // His leave icon and word (owner 2026-10-29), was a checkmark + "Following". In the
                // row's own colour like its neighbours, not red (owner 2026-10-30).
                Button { confirmUnfollow = true } label: {
                    PosterActionIcon(icon: "ic_channel_leave", onPhoto: false, label: "Leave")
                }
                    .tint(.primary)
                    .accessibilityLabel("Leave channel")
            } else {
                // While it runs the plus turns into the ring (owner 2026-10-29: "Following…" under a
                // plus looked broken); when it lands the circle becomes Following ✓ and Mute slides in.
                Button { followFromPage() } label: {
                    PosterActionIcon(icon: "plus", onPhoto: false, label: "Follow", busy: following)
                }
                    .tint(.primary)
                    .disabled(following)
            }
            // ⛔ ONE ORDER, BEFORE AND AFTER (owner 2026-11-01: "only Follow should change"): Follow
            // or Leave, Share, Search, Mute, the visitor page's order (`PublicGroupSheet`).
            if let name = conv?.publicName, !name.isEmpty {
                Button { shareGroupText = "Follow " + (conv?.title ?? "this channel") + " on Fariin: https://fariin.com/" + name } label: {
                    actionIcon("ic_share_up", "Share")
                }
                .tint(.primary)
            } else {
                // No public link: still in its place, faded, as the visitor page draws it.
                actionIcon("ic_share_up", "Share").opacity(0.45)
            }
            Button { onSearch?() } label: { actionIcon("magnifyingglass", "Search") }
                .tint(.primary)
                .disabled(onSearch == nil)
                .opacity(onSearch == nil ? 0.45 : 1)
            if followingNow || following {
                Menu { muteMenuItems } label: { actionIcon(muted ? "ic_bell" : "ic_bell_off", muted ? "Unmute" : "Mute") }
                    .tint(.primary)
                    .accessibilityLabel(muted ? "Unmute" : "Mute")
            } else {
                Button { ToastNotice.show("Follow this channel to change its notifications.") } label: {
                    actionIcon("ic_bell_off", "Mute")
                }
                .tint(.primary)
                .opacity(0.45)
            }
            // More (owner 2026-12-19): what the red card under the page held.
            Menu { followerMoreItems } label: { actionIcon("ellipsis", "More") }
                .tint(.primary)
                .accessibilityLabel("More")
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: followingNow)
        .animation(.smooth(duration: 0.2), value: following)
    }

    /// The follower's More menu (owner 2026-12-19): Add / Remove from News, Report Channel, Leave
    /// Channel. Same actions and confirmations as the card it replaced.
    @ViewBuilder private var followerMoreItems: some View {
        if NewsFeature.isOn, conv?.isPublic == true, !followingNow {
            Section {
                if NewsChannelNews.shared.status(cid) == .newsOnly {
                    Button(role: .destructive) { setNewsFromPage(false) } label: { Label("Remove from News", systemImage: "minus.circle") }
                } else {
                    Button { setNewsFromPage(true) } label: { Label("Add to News", systemImage: "newspaper") }
                }
            }
        }
        if followingNow {
            Section {
                if conv?.groupNoReport != true {
                    Button(role: .destructive) { reportChannel() } label: { Label("Report Channel", systemImage: ReportIcon.symbol) }
                }
                Button(role: .destructive) { confirmUnfollow = true } label: {
                    Label("Leave Channel", systemImage: "rectangle.portrait.and.arrow.right")
                }
            }
        } else if conv?.groupNoReport != true {
            Section {
                Button(role: .destructive) { reportChannel() } label: { Label("Report Channel", systemImage: ReportIcon.symbol) }
            }
        }
    }

    /// Storage Used, in the owner's card style. Media is the All Media strip under it; mute is a circle.
    private var followerStorageCard: some View {
        // The group's card, row for row (owner 2026-10-29: "Sounds & Notifications exactly like
        // group"; Your Privacy removed).
        // Shown before following too (owner 2026-10-29: "before joining sound and notification is
        // not appearing"), so the page looks the same either way. A visitor has no follow record to
        // mute yet (audit U2: the page's Mute was refused and snapped back), so their tap says to
        // follow first instead of opening a page that cannot save. A plain notice, not the
        // "Could not do that" alert (owner 2026-10-30): nothing went wrong.
        VStack(spacing: 0) {
            ProfileInfoRow(title: "Sounds & Notifications", icon: "ic_notifications",
                           value: muted ? "Off" : "On", badge: "groupInfo.sounds") {
                if followingNow { showSounds = true }
                else { ToastNotice.show("Follow this channel to change its notifications.") }
            }
            rowDivider
            ProfileInfoRow(title: "Storage Used", icon: "internaldrive",
                           value: storage.map { Self.bytes($0.total) } ?? "", badge: "groupInfo.storage") { showStorage = true }
        }
        .profileSurface(plain: cardColor)
    }

    /// Follow from the channel's page (a visitor, or after unfollowing). A private channel without
    /// its link is refused by the server, and that is said.
    private func followFromPage() {
        guard !following else { return }
        withAnimation(.smooth(duration: 0.25)) { following = true }
        Haptics.notify(.success)
        Task {
            do {
                // A channel that approves each follower files a request (owner 2026-10-30: the ring
                // waited 5 s for a follow that never comes, then the plus came back without a word).
                // Say so and stop at once, as `rejoin()` does.
                if try await ChannelService.follow(cid: cid) == "requested" {
                    withAnimation(.smooth(duration: 0.25)) { following = false }
                    ToastNotice.show("Request sent. An admin will review it.")
                    return
                }
                // The follow list arrives by listener: hold the follower's row until it does (up to
                // 5 s), so Follow never flashes back between the server's yes and the list.
                for _ in 0..<25 where !ChannelFollows.shared.followsNow(cid) {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            catch { actionError = error.localizedDescription }
            withAnimation(.smooth(duration: 0.25)) { following = false }
        }
    }

    /// "Add to News" / "Remove from News" on the page (owner 2026-12-04): a News-only follow, never Chats.
    private func setNewsFromPage(_ on: Bool) {
        let id = cid
        Task { @MainActor in
            do {
                if on { _ = try await NewsChannelNews.shared.addToNews(cid: id) }
                else { _ = try await NewsChannelNews.shared.setNews(cid: id, on: false) }
                ToastNotice.show(on ? "Added to News" : "Removed from News")
            } catch {
                ToastNotice.show(NewsError(channelError: error).barWords)
            }
        }
    }

    private func unfollowNow() {
        // ⛔ GONE AT THE TAP (owner 2026-11-08: "Leaving..." sat on the row while the server
        // answered). The channel closes and leaves the list at once; the server unfollows behind.
        // If it refuses, the channel comes back to the list and a toast says so.
        // ⛔ WITH THE UNDO BAR (owner 2026-11-16: leaving a followed channel showed none). The
        // channel closes and leaves the list at once (`start` hides it, ThreadView then dismisses,
        // one step to the chat list); the unfollow runs after the 5 s bar unless Undo comes first.
        // A refusal brings it back with the bar's failure line.
        LeaveGroupUndo.shared.start(cid: cid, title: conv?.displayName(me) ?? "the channel", kind: .unfollow)
        if fromStory { dismiss() }
    }

    private func reportChannel() {
        let title = conv?.title ?? ""
        channelReport = ReportTarget(kind: .channel, cid: cid, name: title,
                                     leaveTitle: followingNow ? "Leave Channel" : nil,
                                     onLeave: { unfollowNow() })
    }

    @ViewBuilder private var memberCards: some View {
        // The description and a public group's own link (copy, share, QR) share one card.
        aboutCard
        settingsCard
        // The bubble cloud is the admin panel's call (config/features memberCloud), live.
        if Flags.memberCloud(for: cid), !membersHidden, !isChannel { memberCloudCard }
        if showsMediaCard, !ProfileTabsGate.isOn {
            ProfileMediaCard(cid: cid, media: media, hint: mediaHint, cardColor: cardColor,
                             onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                             onSeeAll: { showAllMedia = true })
        }
        // Fariin staff only: the switch that hides this group's members (2026-10-27).
        // Members between All Media and the red rows (owner's mockup 2026-10-19).
        if !membersHidden, !isChannel { membersSection }   // a channel shows followers, not members
        exitCard
        if ProfileTabsGate.isOn { profileTabs }
    }

    /// The tabbed shared content, after the cards (owner 2026-12-08, @nan only: `ProfileTabsSection`).
    private var profileTabs: some View {
        ProfileTabsSection(cid: cid, seedMedia: media, cardColor: cardColor,
                           onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                           onSeeAll: { showAllMedia = true },
                           pinnedTitle: $tabsTitle,
                           onPick: { tabsScroll &+= 1 })
            .id(ProfileTabsSection.scrollID)
            .padding(.top, 4)
    }

    // MARK: Header

    /// This group's live stories, as the Stories row has them (ring key "g:" + cid).
    private var trayGroupStories: StoryGroup? {
        StoriesRepository.shared.others.first {
            $0.authorUid == StoryGroup.groupKeyPrefix + cid && !$0.stories.isEmpty
        }
    }
    /// The Stories row's copy first; outside the group or channel, the visitor's copy of a public one.
    private var groupStories: StoryGroup? {
        trayGroupStories ?? (iAmMember ? nil : visitorStories)
    }

    /// Opens the group's stories from its photo; false when there are none.
    private func openGroupStory() -> Bool {
        guard let g = groupStories else { return false }
        // A visitor's copy was found by opening the page, not sent to me, so no reply bar (the
        // public group page's rule, PublicGroupSheet).
        StoryDoor.open(g, from: "groupcircle-\(cid)", deliveredToMe: trayGroupStories != nil && !g.isMine)
        return true
    }

    /// When the visitor's copy is needed: a public group or channel I am not in. Changes when the
    /// page's details arrive or I follow, so the load runs again then.
    private var visitorStoriesKey: String {
        guard let c = conv, c.isPublic, !iAmMember else { return "" }
        return cid
    }

    /// The live stories of a public group or channel I am not in (`publicGroupStories`: the server
    /// names them, each is read through the rules). Nothing for a private one.
    private func loadVisitorStories() async {
        guard !visitorStoriesKey.isEmpty, let c = conv else { visitorStories = nil; return }
        let g = await StoriesRepository.shared.publicGroupStories(cid: cid, name: c.title,
                                                                  photoUrl: c.avatarUrl)
        guard !Task.isCancelled else { return }
        visitorStories = g
    }

    /// ⛔ NO BIG PHOTO HEADER FOR A GROUP (owner 2026-10-19, on device): a group with a photo shows
    /// it as a round picture; without one, the group's own round avatar. Either way the
    /// name, the count and the description, then the actions.
    private var header: some View {
        VStack(spacing: 16) {
            Group {
            if let groupPhoto {
                AvatarView(name: title, photoUrl: groupPhoto, size: Self.photoSide)
                    .opacity(showGroupPhoto ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { artRect.rect = $0 }
                    // Only the circle opens it (owner 2026-10-20: a tap on the name below opened the
                    // photo; the filled picture reached past its clip for taps).
                    .frame(width: Self.photoSide, height: Self.photoSide)
                    .contentShape(Circle())
                    // ⛔ TAP = STORY, HOLD = PHOTO, NO SHEET (owner 2026-11-08, replacing the same day's
                    // "Select an action" sheet): a tap opens the story when there is one, else the
                    // photo; a long press always opens the photo.
                    .onTapGesture { if !openGroupStory() { openGroupPhoto() } }
                    .onLongPressGesture(minimumDuration: 0.4) {
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        openGroupPhoto()
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Group photo")
                    .accessibilityAddTraits(.isButton)
            } else {
                // The group's own round avatar, as everywhere else. No faces bubble (owner
                // 2026-10-19: "we don't need it any more").
                AvatarView(name: title, photoUrl: nil, size: Self.photoSide)
                    .frame(width: Self.photoSide, height: Self.photoSide)
                    .contentShape(Circle())
                    // No photo yet: whoever may change it goes straight to Edit Group.
                    .onTapGesture { if !openGroupStory(), canEditInfo { showEdit = true } }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(canEditInfo ? "Add Group Photo" : "Group photo")
                    .accessibilityAddTraits(canEditInfo ? .isButton : [])
            }
            }
            .avatarSquircle(isChannel)
            // A group story going up turns round the group's photo here (owner 2026-10-23, the
            // reference app's way), not on My Story. The posted picture flies into this circle
            // (`StoryPostFlight`, `groupCircleKey`).
            // A channel's photo is the squircle, so its story lands as one (owner 2026-10-30: it
            // landed as a circle): about a third of the drawn side, as `StoryCameraDoor` lands it.
            // ⛔ THE RECT IS THE SQUIRCLE'S, NOT THE BOX'S (owner 2026-11-03: closing a channel story
            // here left black blocks round the photo). A channel photo draws its squircle at
            // `SquircleShape.scale` of its 132pt box, so the box has a ~4pt band of page all round.
            // Reported at the box, the story landed 8pt too big and the close's picture of the photo
            // (`renderBehindCover`) took that black band in with it. Measured at the drawn side, both
            // fit the photo itself.
            .frame(width: Self.drawnSide(isChannel), height: Self.drawnSide(isChannel))
            .modifier(MediaRectReporter(id: fromStory ? "" : "groupcircle-\(cid)", scope: .storyRow,
                                        cornerRadius: isChannel ? Self.drawnSide(true) * 0.34
                                                                : Self.photoSide / 2))
            .frame(width: Self.photoSide, height: Self.photoSide)
            // ⛔ THE GROUP'S STORIES RING ITS PHOTO (owner 2026-10-23: "when the upload completes the
            // story is not appearing"; they were only in the Stories row). The same ring as a person's
            // page, one arc per story, seen ones grey; a tap on the photo opens them.
            .overlay {
                if let g = groupStories, !StoriesService.shared.uploadingGroups.contains(cid) {
                    StoryRingView(seen: StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt), lineWidth: 3,
                                  squircle: isChannel)
                        .frame(width: Self.photoSide + 14, height: Self.photoSide + 14)
                        .allowsHitTesting(false)
                }
            }
            .overlay { GroupStoryUploadRing(active: StoriesService.shared.uploadingGroups.contains(cid),
                                                 squircle: isChannel) }
            headerCaption(.primary)
            if conv?.fariinLocked != true {
                if isFollowerHere { followerCircles.padding(.top, 2) } else { actionsRow.padding(.top, 2) }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
        .task(id: visitorStoriesKey) { await loadVisitorStories() }
    }
    /// The person profile's no-photo slot (ContactInfoView, 132pt).
    private static let photoSide: CGFloat = 132
    /// The side of what is actually drawn: a channel's squircle fills `SquircleShape.scale` of the box.
    private static func drawnSide(_ squircle: Bool) -> CGFloat {
        squircle ? photoSide * SquircleShape.scale : photoSide
    }

    /// The description with its links and @usernames in blue (the text's own grey would win over
    /// the tint otherwise).
    static func blueLinks(_ text: String) -> AttributedString {
        var out = ProfileAboutContent.linkedText(text)
        // A long web link reads short (owner 2026-10-21): no https://, cut to 28 characters with
        // "…". The tap still opens the whole address (the run keeps its link).
        let webRuns = out.runs.filter { ["http", "https"].contains($0.link?.scheme?.lowercased() ?? "") }
            .map(\.range)
        for range in webRuns.reversed() {
            let shown = String(out[range].characters)
            var short = shown.replacingOccurrences(of: #"^https?://(www\.)?"#, with: "", options: .regularExpression)
            if short.count > 28 { short = String(short.prefix(27)) + "…" }
            guard short != shown else { continue }
            var piece = AttributedString(short)
            piece.link = out[range].runs.first?.link
            out.replaceSubrange(range, with: piece)
        }
        for run in out.runs where run.link != nil {
            out[run.range].foregroundColor = Color.fariinAction
        }
        return out
    }

    /// Name, "N Members" and the description line, centred.
    private func headerCaption(_ ink: Color) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(title).font(.title.weight(.bold)).foregroundStyle(ink)
                    .lineLimit(2).multilineTextAlignment(.center)
                    .holdToCopy(title)   // owner 2026-11-11: hold to copy, as on a person's profile
                GroupVerifiedMark(on: conv?.showsGroupBadge == true, size: 20, kind: conv?.groupVerifiedType, explains: true,
                                  label: conv?.groupMod.label ?? "")
            }
            // The count stays under the name (owner 2026-10-20, reversing the same day's removal).
            // The first faces in front of the count (owner 2026-10-20), people with a photo first.
            // Owner 2026-10-28: a group whose members are hidden still shows HOW MANY (the count
            // says nothing about who); only the faces in front of it go, with the list.
            HStack(spacing: 6) {
                // Never on a channel (2026-10-29): its members are its admins, and a channel does not
                // show who runs it.
                if !membersHidden, !isChannel, !countFaces.isEmpty {
                    HStack(spacing: -7) {
                        ForEach(Array(countFaces.enumerated()), id: \.element) { i, uid in
                            AvatarView(name: conv?.names[uid] ?? "", photoUrl: conv?.photos[uid], size: 22)
                                .overlay(Circle().stroke(Color(uiColor: .systemGroupedBackground), lineWidth: 1.5))
                                .zIndex(Double(3 - i))
                        }
                    }
                    .accessibilityHidden(true)
                }
                // The reference app's subtitle (owner 2026-10-20): 16 pt regular, its grey.
                Text(memberCountText).font(.system(size: 16)).foregroundStyle(Color(hex: 0x8E8E93))
            }
            // The description itself is a card under the actions now (owner 2026-10-26).
            if desc.isEmpty, canEditInfo {
                // No description yet: whoever may edit is offered one, the reference app's line
                // (owner 2026-10-19). It opens Edit Group, as the Edit button does.
                Button { editAtDescription = true; showEdit = true } label: {
                    // A grey prompt, not a blue link (owner 2026-10-20, from the reference app).
                    Text(isChannel ? "Add channel description..." : "Add group description...").font(.body).foregroundStyle(Color(hex: 0x8E8E93))
                        .multilineTextAlignment(.center)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 8)
    }

    /// Up to three members for the faces beside the count, the ones with a photo first.
    private var countFaces: [String] {
        let users = conv?.users ?? []
        let withPhoto = users.filter { !(conv?.photos[$0] ?? "").isEmpty }
        let rest = users.filter { (conv?.photos[$0] ?? "").isEmpty }
        return Array((withPhoto + rest).prefix(3))
    }

    // MARK: Hidden members (owner 2026-10-27, the founder)

    /// ⛔ THE GROUP'S MEMBERS ARE HIDDEN ON ITS PROFILE (`hideMembers`): no list, no faces, no admins
    /// and no Owner label for anyone but Fariin staff, the group's own owner and admins included.
    /// Messages are unchanged (his choice). The count stays (owner 2026-10-28). Only staff set it.
    private var membersHidden: Bool { conv?.hideMembers == true && !AdminStore.shared.isAdmin }

    private var memberCountText: String {
        if isChannel {   // followers, never who (2026-10-28); admins counted, as the reference app does
            let f = conv?.subscriberCount ?? 0
            return "\(Self.compactCount(f)) Follower\(f == 1 ? "" : "s")"
        }
        let n = conv?.users.count ?? 0
        return "\(Self.compactCount(n)) Member\(n == 1 ? "" : "s")"
    }

    /// 950, 1.2k, 168k, 1.5M.
    static func compactCount(_ n: Int) -> String {
        func short(_ v: Double, _ unit: String) -> String {
            if v >= 10 { return "\(Int(v))\(unit)" }
            let tenths = Int((v * 10).rounded(.down))
            return tenths % 10 == 0 ? "\(tenths / 10)\(unit)" : "\(tenths / 10).\(tenths % 10)\(unit)"
        }
        if n < 1000 { return "\(n)" }
        if n < 1_000_000 { return short(Double(n) / 1000, "k") }
        // A B step (audit E9): a billion read "1000M".
        if n < 1_000_000_000 { return short(Double(n) / 1_000_000, "M") }
        return short(Double(n) / 1_000_000_000, "B")
    }

    // MARK: Actions

    /// Five equal glass circles, no labels: Voice, Video, Mute, Search, More. The person profile's
    /// own circle (`PosterActionIcon`). What I may not do stays on the row, greyed, and a tap says
    /// why (owner 2026-10-19), instead of a hole in the row. Voice took the Add circle's place:
    /// the members card has its own Add Members row (owner 2026-10-19).
    private var actionsRow: some View {
        HStack(spacing: 0) {
            // No calls in a channel (2026-10-28).
            if !isChannel {
            Button { callTapped(video: false) } label: { actionIcon("phone.fill", "Voice") }
                .tint(.primary)
                .opacity(callReady ? 1 : 0.45)
                .accessibilityLabel("Voice Call")
            Button { callTapped(video: true) } label: { actionIcon("video.fill", "Video") }
                .tint(.primary)
                .opacity(callReady ? 1 : 0.45)
                .accessibilityLabel("Video Call")
            }
            // The person profile's own bells (owner 2026-10-21: "use exactly the icons of the chat profile").
            Menu { muteMenuItems } label: { actionIcon(muted ? "ic_bell" : "ic_bell_off", muted ? "Unmute" : "Mute") }
                .tint(.primary)
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            Button { onSearch?() } label: { actionIcon("magnifyingglass", "Search") }
                .tint(.primary)
                .disabled(onSearch == nil)
                .opacity(onSearch == nil ? 0.45 : 1)
                .accessibilityLabel("Search")
            // A channel's link, one tap (owner 2026-11-07: four buttons on the channel page, Share added).
            if isChannel, let link = inviteLink {
                Button {
                    if can(.inviteUsers) { shareGroupText = link } else { showMemberLink = true }
                } label: { actionIcon("ic_share_up", "Share") }
                    .tint(.primary)
                    .accessibilityLabel("Share")
            }
            Menu { moreMenuItems } label: { actionIcon("ellipsis", "More") }
                .tint(.primary)
                .accessibilityLabel("More")
        }
    }

    /// The person profile's circle at its own size (owner 2026-10-19: "exactly match the User
    /// Profile").
    private func actionIcon(_ name: String, _ label: String) -> some View {
        PosterActionIcon(icon: name, onPhoto: false, label: label)
    }

    private var mayCall: Bool { CallFeatures.groupCalls && (conv?.canStartCall(me) ?? false) }
    private var callReady: Bool { (mayCall || callLive) && !busyElsewhere && !groupEnded }
    /// Ended by its owner (audit 2026-10-26 item 4): the page reads as closed, nothing to call or edit.
    private var groupEnded: Bool { conv?.groupMod.state == "ended" }
    /// This group's call is going (its own call doc), so the circles join it.
    private var callLive: Bool { feeds.callLive }

    /// On a 1:1 call, or on another group's call. This group's own running call is not "busy":
    /// the tile joins it.
    private var busyElsewhere: Bool {
        let s = CallService.shared.state
        if s == .outgoing || s == .incoming || s == .active || s == .reconnecting { return true }
        if let other = GroupCallService.shared.activeCid, other != cid { return true }
        return false
    }

    // ⛔ THE CALL BUTTON STAYS, GREYED, WHEN I CANNOT START ONE (owner 2026-10-19): already on
    // another call, or the group leaves calls to admins. A tap says which.
    private func callTapped(video: Bool) {
        if !CallFeatures.groupCalls { flashNotice("Group calls are not available yet"); return }
        // A2/A3 (2026-10-23): my own call of this group comes back (no second cover); any other
        // call, joining or live, is "already on a call".
        switch GroupCallService.shared.door(for: cid) {
        case .restore: GroupCallService.shared.restoreCall(); return
        case .busy: flashNotice("You're already on a call"); return
        case .open: break
        }
        if groupEnded { flashNotice("This group has ended."); return }
        // Joining a call that is already going is open to every member (audit 2026-10-20).
        if !mayCall && !callLive { flashNotice("Only admins can start a call"); return }
        // Nobody to ring (owner 2026-10-19): said here, not after an empty call screen.
        // A10/A11: only once the group has loaded, and in the chat's centred alert.
        if let c = conv, c.users.count <= 1 { showSoloCall = true; return }
        startCall(video: video)
    }

    @ViewBuilder private var muteMenuItems: some View {
        // A follower gets the group's own menu (owner 2026-10-29: "exactly like group, days and
        // weeks"); `setMuted` routes a followed channel to its own entry (`ChatService.setMute`).
        if muted {
            Section(muteUntilLabel) {
                Button("Unmute") { setMuted(0) }
            }
        } else {
            Section("Mute this chat for…") {
                Button("1 hour") { setMuted(ChatService.muteUntil(1)) }
                Button("8 hours") { setMuted(ChatService.muteUntil(8)) }
                Button("1 day") { setMuted(ChatService.muteUntil(24)) }
                Button("1 week") { setMuted(ChatService.muteUntil(168)) }
                Button("Always") { setMuted(ChatService.muteUntil(nil)) }
            }
        }
    }

    /// The bell reads the group document, which drops a refused write by itself; the refusal is
    /// also said (2026-10-19 fix round), so a mute that did not take is not left unexplained.

    /// Clear Messages: the server deletes them all (ChatService.clearGroupMessages, which also empties
    /// the open chat on this phone).
    /// ⛔ EMPTY AT THE TAP (owner 2026-11-19: "Clearing…" sat on the row; the reference app shows the
    /// chat empty at once).
    /// ⛔ WITH AN UNDO, AS LEAVE HAS (owner 2026-11-21: "when I clear and go to the message page
    /// there should be the undo bar counting 5 seconds, working exactly like when I leave a
    /// channel"; the old toast sat over posts still on screen). The chat empties on this phone at
    /// once, the chat's own Undo bar counts 5 s, and the server clear runs only after that (or when
    /// the chat is left or the app goes away). Undo puts everything back; nothing was sent. A
    /// refusal is said on the bar's failure line. See `LeaveGroupUndo` kind `.clearAll`.
    private func clearAllMessages() {
        guard iAmOwner, !clearingAll else { return }
        LeaveGroupUndo.shared.start(cid: cid, title: conv?.displayName(me) ?? (isChannel ? "the channel" : "the group"),
                                    kind: .clearAll)
        // Back to the chat, now empty (owner 2026-11-19: "after it is cleared, go to the channel
        // or group chat by itself").
        dismiss()
    }

    /// The action sheet's Delete Channel: the server deletes it for everyone; the chat closes and
    /// leaves the list, as on leaving. A refusal is said on this page.
    /// ⛔ GONE AT THE TAP (owner 2026-10-31: "Deleting…" sat on the row, slow and ugly). The chat
    /// closes and leaves the list the moment Delete is confirmed, as the big apps do; the server
    /// deletes behind. If it refuses, the channel comes back to the list and the toast says so.
    /// `deletingChannel` still stops a second delete.
    private func deleteChannel() {
        guard !deletingChannel else { return }
        deletingChannel = true
        // Gone at the tap, "Channel deleted. Undo" for 5 s, then deleted for real (owner 2026-10-31).
        LeaveGroupUndo.shared.start(cid: cid, title: conv?.displayName(me) ?? "the channel", kind: .deleteChannel)
        // One step to the chat list, as on unfollow (`unfollowNow`).
        if fromStory { dismiss() }
    }

    private func setMuted(_ until: Double) {
        Task {
            let ok = await ChatService.setMute(cid, until: until)
            if !ok { actionError = "Your mute setting was not changed. Check your connection and try again." }
        }
    }

    private var muteUntilLabel: String {
        // A follower's end is on their own entry (0 = always).
        if isFollowerHere {
            let end = ChannelFollows.shared.entry(cid)?.mutedUntil ?? 0
            if end <= 0 { return "Muted always" }
            let date = Date(timeIntervalSince1970: end / 1000)
            let t = Calendar.current.isDateInToday(date)
                ? date.formatted(date: .omitted, time: .shortened)
                : date.formatted(date: .abbreviated, time: .shortened)
            return "Muted until \(t)"
        }
        let secs = (conv?.mutedBy[me] ?? 0) / 1000
        if secs > Date().addingTimeInterval(3600 * 24 * 365 * 5).timeIntervalSince1970 { return "Muted always" }
        let date = Date(timeIntervalSince1970: secs)
        let t = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
        return "Muted until \(t)"
    }

    // MARK: The ••• menu

    /// Everything the mockup leaves off the page, in the system menu: the group, its members, its
    /// media and data, then Clear and the red exits last. Each piece is its own small builder so
    /// the menu never becomes one long expression for the type checker.
    @ViewBuilder private var moreMenuItems: some View {
        // Member Changes (admins, Group Settings), Storage (a page row) and Clear Chat are not in
        // this menu (owner 2026-10-20).
        menuGroupItems
        menuMediaItems
        if ProfileTabsGate.isOn, iAmOwner { menuOwnerItems }
        // Groups still show creation details in More. Channels have a page footer.
        if !isChannel, let line = createdLine {
            Section { Text(line.replacingOccurrences(of: "\n", with: " ")) }
        }
    }

    /// ⛔ THE OWNER'S RED ROWS LIVE IN MORE ON THE NEW PAGE (owner 2026-12-19, the Clear Messages /
    /// Delete Channel card ringed: "put inside the More button like the reference app"). Same actions
    /// and confirmations as the card they replace (`exitCard`, which drops that card there).
    @ViewBuilder private var menuOwnerItems: some View {
        Section {
            if !(conv?.groupMod.state == "ended"), !isChannel {
                Button(role: .destructive) { confirmEnd = true } label: {
                    Label("End Group", systemImage: "xmark.circle")
                }
            }
            Button(role: .destructive) { if !clearingAll { confirmClearAll = true } } label: {
                Label("Clear Messages", systemImage: "eraser")
            }
            .disabled(clearingAll)
            Button(role: .destructive) {
                if isChannel { if !deletingChannel { showChannelDelete = true } } else { confirmDelete = true }
            } label: {
                Label(isChannel ? "Delete Channel" : "Delete Group", systemImage: "trash")
            }
            .disabled(deletingChannel)
        }
    }

    @ViewBuilder private var menuGroupItems: some View {
        Section {
            // Edit Group is the bar's Edit button now (owner 2026-10-19).
            if canEditInfo {
                // No Edit Description here (owner 2026-10-19): the bar's Edit opens the same page.
                // The group's wallpaper is everyone's, so only someone who may change group info
                // (owner 2026-10-18; firestore.rules says the same).
                Button { changeWallpaper() } label: {
                    Label { Text("Change Wallpaper") } icon: { MenuIcon("ic_wallpaper") }
                }
            }
            // Admins send the link straight away; a member gets the link's own page (owner 2026-10-19).
            if let link = inviteLink {
                Button {
                    if can(.inviteUsers) { shareGroupText = link } else { showMemberLink = true }
                } label: { Label { Text(ChannelWords.forChat(cid, "Share Group")) } icon: { MenuIcon("ic_link_share") } }
                Button { showQR = true } label: {
                    Label { Text("QR Code") } icon: { MenuIcon("ic_qr") }
                }
            } else if !isChannel, let name = conv?.publicName, !name.isEmpty {
                // ⛔ A PUBLIC GROUP IS SHAREABLE BY ANY MEMBER (owner 2026-11-13: "members have no way
                // to share the group"). Its fariin.com/<name> link is public anyway; only a private
                // group's invite link stays with the admins (or "Share the group link").
                Button {
                    shareGroupText = "Join " + (conv?.title ?? "this group") + " on Fariin: https://fariin.com/" + name
                } label: { Label { Text("Share Group") } icon: { MenuIcon("ic_link_share") } }
            }
        }
    }

    @ViewBuilder private var menuMediaItems: some View {
        Section {
            // This phone only (2026-10-18): follows Settings > Chats, or overrides it for this chat.
            Menu {
                // Just On / Off (owner 2026-10-20: no "Default (Off)"). The untouched state shows
                // what it does today, the Settings switch's value.
                Picker("Save to Photos", selection: Binding(
                    get: { saveOn },
                    set: { pickSaveChoice($0 ? .always : .never) })) {
                    Text("On").tag(true)
                    Text("Off").tag(false)
                }
            } label: {
                // Drawn at the size of the menu's own icons (owner 2026-10-20: these two looked small).
                Label { Text("Save to Photos: \(saveOn ? "On" : "Off")") } icon: { MenuIcon(system: "square.and.arrow.down", size: 24) }
            }
        }
    }

    @ViewBuilder private var menuChatItems: some View {
        Section {
            // No Create a Similar Group (owner 2026-10-19): rarely used; New Group does the same.
            Button { confirmClear = true } label: { Label("Clear Chat", systemImage: "eraser") }
        }
    }

    /// ⛔ THE FOOT OF THE PAGE, TWO CARDS (owner 2026-10-20, with the reference app's page): Leave
    /// Group and Report Spam (members only) in one, End Group (and Delete Group) in the other, for the
    /// owner. Red words and red icons, the rows the rest of the page uses.
    private var exitCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            // ⛔ NO ADMIN CARDS HERE (owner 2026-10-29, crossed out): pending admin invites live on
            // Administrators, Followers and Scheduled Posts in Channel Settings, invites via Share
            // and Add Admin.
            if isFollowerHere {
                // ⛔ NO CARD HERE (owner 2026-12-19, two screenshots ringed: "remove follow channel card
                // ... and Remove from News ... add more menu"). Follow and Leave are the first circle;
                // Add / Remove from News, Report and Leave live in the More circle (`followerMoreItems`).
                // This empty anchor only carries the Leave alert and the report sheet they open.
                Color.clear.frame(height: 0)
                // One word for one action (owner 2026-10-29 audit U9): the circle says Leave, so the
                // row, the alert and its button say it too.
                .alert("Leave Channel?", isPresented: $confirmUnfollow) {
                    Button("Leave Channel", role: .destructive) { unfollowNow() }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("Are you sure you want to leave “\(conv?.title ?? "this channel")”? You'll stop getting its posts.") }
                // Apple's centred system alert (owner 2026-10-29: "use the real Apple design"), not a
                // confirmation dialog, which iOS 26 draws as a bubble pointing at the row.
                // The report sheet (owner 2026-11-08); its thanks page offers Leave Channel, which
                // was the alert's "Report and Leave".
                .sheet(item: $channelReport) { ReportSheet(target: $0) }
            } else if !iAmMember {
                // A group I left (owner 2026-10-25, "make leave work like the reference app"): no
                // Leave, Report, End or Delete for a group I am not in. A public one can be joined
                // again; leaving is never a ban.
                if conv?.isPublic == true {
                    ProfileInfoRow(title: rejoining ? (isChannel ? "Following…" : "Joining…") : (isChannel ? "Follow Channel" : "Join Group"), icon: "person.badge.plus",
                                   chevron: false) { rejoin() }
                        .profileSurface(plain: cardColor)
                }
            } else {
            // A channel's owner deletes it; leaving would hand followers to nobody (2026-10-29).
            if !(isChannel && iAmOwner) {
            VStack(spacing: 0) {
                ProfileInfoRow(title: isChannel ? "Leave Channel" : "Leave Group", icon: "rectangle.portrait.and.arrow.right",
                               tint: Self.exitRed, chevron: false) { confirmLeave = true }
                // Kasim 2026-10-21: an admin or the owner reporting their own group is odd (the
                // reference app hides Report for both too), so Report is for plain members only.
                // No Block Group row: neither big app has one. Blocking rides inside Report as
                // "Report and Leave" (see the Report alert), as the other big app does it.
                // And not on a group the admin panel marked (owner 2026-10-26: official groups).
                if !(iAmAdmin || iAmOwner), conv?.groupNoReport != true {
                    rowDivider
                    ProfileInfoRow(title: "Report Group", icon: ReportIcon.symbol, tint: Self.exitRed, chevron: false) { confirmReport = true }
                }
            }
            .profileSurface(plain: cardColor)
            }
            // On the new page these rows are in More (`menuOwnerItems`).
            if iAmOwner, !ProfileTabsGate.isOn {
                VStack(spacing: 0) {
                    // A channel is deleted, not ended (it has no members to keep its history for).
                    if !(conv?.groupMod.state == "ended"), !isChannel {
                        ProfileInfoRow(title: "End Group", icon: "xmark.circle", tint: Self.exitRed, chevron: false) { confirmEnd = true }
                        rowDivider
                    }
                    // Clear Messages (owner 2026-11-08): the owner only, not other admins. Every
                    // message or post goes for everyone; the group or channel itself stays.
                    ProfileInfoRow(title: "Clear Messages",   // never "Clearing…": empty at the tap
                                   icon: "eraser", tint: Self.exitRed, chevron: false) {
                        if !clearingAll { confirmClearAll = true }
                    }
                    .disabled(clearingAll)
                    rowDivider
                    // Only the owner can permanently delete the whole group (for everyone).
                    ProfileInfoRow(title: isChannel ? "Delete Channel" : "Delete Group",
                                   icon: "trash", tint: Self.exitRed, chevron: false) {
                        // A channel: its own page with the password (owner 2026-10-29).
                        if isChannel { if !deletingChannel { showChannelDelete = true } } else { confirmDelete = true }
                    }
                    .disabled(deletingChannel)
                }
                .profileSurface(plain: cardColor)
                .padding(.top, 10)
            }
            }
        }
    }

    /// A deeper red than the system one for these rows (owner 2026-10-19: ours read pale). The
    /// system red stays at night, where the deep one would sink into the dark card.
    static let exitRed = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? .systemRed : UIColor(red: 0.80, green: 0.12, blue: 0.22, alpha: 1)
    })

    /// "Created by Adnan." / "Created yesterday at 3:54 AM." when known.
    private var createdLine: String? {
        guard let c = conv else { return nil }
        var parts: [String] = []
        // A channel never names its admins to its followers.
        if !c.createdBy.isEmpty, !(c.isChannel && !c.users.contains(me)) {
            let who = c.createdBy == me ? "you" : (c.names[c.createdBy] ?? "")
            if !who.isEmpty { parts.append("Created by \(who).") }
        }
        if let at = c.createdAt {
            var when = Self.createdFormat.string(from: at)
            // "Today at…" / "Yesterday at…" read mid-sentence; a real date keeps its capital.
            if when.hasPrefix("Today") || when.hasPrefix("Yesterday") { when = when.prefix(1).lowercased() + when.dropFirst() }
            parts.append("Created \(when).")
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Shared with the visitor's page (`PublicGroupInfoView`), so both say "Created …" the same way.
    static let createdFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    private func startCall(video: Bool) {
        // Always the group's call, however few are in it (owner 2026-10-20; see ThreadView
        // startGroupCall). Nobody else in it: said, as in the chat.
        if let c = conv, c.users.count <= 1 { showSoloCall = true; return }
        // A5 (2026-10-23): on a live call the circles JOIN it; if it ended a moment ago that says
        // "Call ended" instead of ringing the whole group with a new call.
        Task { await GroupCallService.shared.start(cid: cid, title: title, video: video, requireLive: callLive) }
        InstantCover.run { showCall = true }   // a cut, not a slide (owner, 2026-10-06)
    }

    /// Back to the chat, then its wallpaper picker (the profile's own route).
    private func changeWallpaper() {
        // ⛔ A CHANNEL'S WALLPAPER IS FARIIN PLUS (owner 2026-11-28: "channels, to use wallpaper, make
        // it premium"). Feature `channelWallpaper`; the server's setGroupWallpaper refuses it too.
        // Locked = the Plus gate; off (or Plus not offered to this account) = said plainly. Groups
        // stay free.
        if conv?.isChannel == true {
            switch PlusStore.shared.state("channelWallpaper") {
            case .on: break
            case .locked:
                PlusStore.presentLocked(feature: "channelWallpaper")
                return
            default:
                ToastNotice.show("Channel wallpapers come with Fariin Plus.")
                return
            }
        }
        let target = cid
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(name: .openChatWallpaper, object: target)
        }
    }

    // MARK: Export, Create Similar

    private func exportChat() {
        exporting = true
        let t = title
        Task {
            defer { exporting = false }
            do { exportFile = ExportFile(url: try await DataExport.groupChatExport(cid: cid, title: t)) }
            catch { exportError = error.localizedDescription }
        }
    }

    /// The group's members, me left out, in the page's order, for New Group's ticks.
    private var similarPeople: [NewGroupView.Person] {
        GroupMembers.sorted(conv, me: me).filter { $0 != me }.map {
            NewGroupView.Person(id: $0, name: conv?.names[$0] ?? "User", photo: conv?.photos[$0])
        }
    }

    /// The new group opens the way a notification's chat does, once the sheet has gone.
    private func openCreatedGroup(_ t: ChatTarget) {
        showSimilar = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
            let router = AppRouter.shared
            router.pendingChatName = t.name
            router.pendingChatPhoto = t.photo
            router.pendingChatId = t.id
        }
    }

    // MARK: Cards

    private var desc: String { conv?.groupDescription ?? "" }

    /// The mockup's three rows. Each keeps its old gate: a member's tap on what only an admin may
    /// change says so instead of doing nothing (owner 2026-10-19).
    private var settingsCard: some View {
        VStack(spacing: 0) {
            // Disappearing Messages lives in Group Settings now (owner 2026-10-20).
            ProfileInfoRow(title: "Sounds & Notifications", icon: "ic_notifications",
                           value: muted ? "Off" : "On", badge: "groupInfo.sounds") { showSounds = true }
            // Storage on the page, under Sounds (owner 2026-10-20), out of the ⋯ menu.
            rowDivider
            ProfileInfoRow(title: "Storage Used", icon: "internaldrive",
                           value: storage.map { Self.bytes($0.total) } ?? "", badge: "groupInfo.storage") { showStorage = true }
            // ⛔ NO ARTICLES OR DRAFTS ROWS HERE (owner 2026-12-03, "remove those ones"): a channel's
            // articles are the Articles tab of All Media, with "Drafts (n)" at its top for admins
            // (`ArticleGalleryPage`).
            // No Chat Bubble row (owner 2026-11-07, "remove profile this card"): styles are picked in
            // Settings > Appearance, the long-press menu and the wallpaper sheet. Not on a channel
            // (its posts are never styled).
            // ⛔ NO BUBBLE STYLES SWITCH ON THIS PAGE (owner 2026-11-08: "in group remove bubble
            // styles here"), and not in Group Settings either (owner 2026-11-08: "completely
            // remove"). The server's setGroupBubbleStyles stays; a group already switched off keeps it.
            // No invite link row here (owner 2026-10-20: it is in Group Settings, shown twice). The
            // link lives on the Group Settings page, for the admins who manage it.
            // Group Settings (and Join Requests) in this same card (owner 2026-10-20: one card).
            if iAmAdmin {
                rowDivider
                groupSettingsRows
            }
            // Statistics (owner 2026-10-26): owner/admins of a big enough group, last row.
            if showStatsRow {
                rowDivider
                ProfileInfoRow(title: "Statistics", icon: "ic_statistics", badge: "groupInfo.statistics") {   // his drawing
                    if statsReachable { showStats = true } else { statsTooSmall = true }
                }
                // Statistics below the minimum (owner 2026-11-15): the row is shown, the tap explains.
                // ⚠️ On the ROW, not on the page body: one more modifier there made the body's
                // chain too long to type-check (CI 43744742560).
                .alert("Statistics", isPresented: $statsTooSmall) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(statsTooSmallText)
                }
            }
        }
        .profileSurface(plain: cardColor)
        .onAppear { followJoinRequests() }
        // Made an admin while the page is open: the requests start then (audit 2026-10-20).
        .onChange(of: can(.inviteUsers)) { _, _ in followJoinRequests() }
    }

    /// ⛔ THE ROW IS FOR EVERY OWNER AND ADMIN (owner 2026-11-15), at any size. Below the minimum a
    /// tap explains the number instead of opening the page (`statsReachable`).
    private var showStatsRow: Bool {
        guard Flags.groupStatsEnabled, let c = conv, !c.fariinLocked else { return false }
        return c.createdBy == me || c.isAdmin(me)
    }

    /// Same gate as the server's `groupStats` (owner 2026-10-26). A Fariin admin sees it at any size.
    /// A channel counts followers against its own minimum (owner 2026-10-29); users[] is its admins.
    private var statsReachable: Bool {
        guard let c = conv else { return false }
        if AdminStore.shared.isAdmin { return true }
        return c.isChannel ? c.followerCount >= AppLimits.shared.channelStatsMinFollowers
                           : c.users.count >= AppLimits.shared.groupStatsMinMembers
    }

    /// "Statistics are available after reaching 100 followers." with the live minimum.
    private var statsTooSmallText: String {
        let channel = conv?.isChannel ?? false
        let n = channel ? AppLimits.shared.channelStatsMinFollowers : AppLimits.shared.groupStatsMinMembers
        return "Statistics are available after reaching \(n) \(channel ? "followers" : "members")."
    }

    /// Invite links are an admin right (fix-all #226): that admin manages them; a member who may
    /// share gets the link's own page; anyone else is told why.
    private func inviteRowTapped() {
        if can(.inviteUsers) { showInvite = true }
        else if inviteLink != nil { showMemberLink = true }
        // Owner 2026-10-19: a member is told why there is no link for them.
        else { flashNotice(ChannelWords.forChat(cid, "This group is private. Only admins can share its link.")) }
    }

    // ⛔ JOIN REQUESTS UNDER GROUP SETTINGS, IN ONE CARD (owner 2026-10-20): only while someone is
    // waiting, and only to an admin who may let people in (the owner, or `inviteUsers`). The faces
    // of the first three people asking; the row opens the requests page.
    @ViewBuilder private var groupSettingsRows: some View {
        // A channel's followers, with Add Followers and Invite via Link at the top of that page.
        if isChannel {
            ProfileInfoRow(title: "Followers", icon: "person.2", value: "\(conv?.subscriberCount ?? 0)", badge: "groupInfo.followers") { showFollowers = true }
            rowDivider
        }
        ProfileInfoRow(title: isChannel ? "Channel Settings" : "Group Settings", icon: "ic_group_settings", badge: "groupInfo.settings") { showSettings = true }
        if can(.inviteUsers) && !joinReqs.isEmpty {
            rowDivider
            joinRequestsRow
                .transition(.opacity)
        }
    }

    private var joinRequestsRow: some View {
        Button { showJoinRequests = true } label: {
            HStack(spacing: 14) {
                // The owner's request icon (2026-10-21), as on Group Settings.
                Image("ic_gs_join_requests").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 24, height: 24).frame(width: 26)
                // A channel's are follow requests (owner 2026-10-30).
                Text(ChannelWords.forChat(cid, "Join Requests"))
                Spacer()
                HStack(spacing: -8) {
                    ForEach(Array(joinReqs.prefix(3).enumerated()), id: \.element.uid) { i, r in
                        AvatarView(name: r.name, photoUrl: r.photo, size: 28)
                            .overlay(Circle().stroke(cardColor, lineWidth: 2))
                            .zIndex(Double(3 - i))
                    }
                }
                if joinReqs.count > 3 {
                    Text("+\(joinReqs.count - 3)").font(.subheadline).foregroundStyle(.secondary)
                }
                Image(systemName: "chevron.right")
                    .font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(ChannelWords.forChat(cid, "Join Requests") + ", \(joinReqs.count) waiting")
    }

    /// The requests listener, for admins who may answer them; started once per page.
    private func followJoinRequests() {
        guard can(.inviteUsers) else { return }
        // In an animation, so the row's .opacity transition plays when the first request lands
        // (owner 2026-10-30: it popped in). Held by `feeds` (audit 2026-11-26 A23).
        feeds.followJoinRequests(cid, animated: true)
    }

    /// The person profile's flat card colour and separator (ContactInfoView `cardColor`,
    /// `rowDivider`): on a tinted page the palette's own line, else the system one.
    private var cardColor: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    @ViewBuilder private var rowDivider: some View {
        if let palette {
            Color(uiColor: palette.separator).frame(height: 0.5).padding(.leading, 56)
        } else {
            Divider().padding(.leading, 56)
        }
    }

    private var disappearLabel: String {
        let s = conv?.disappearSeconds ?? 0
        return s == 0 ? "Off" : ChatService.disappearShortLabel(s)
    }

    // MARK: Members

    /// The reference app's members section (owner's mockup 2026-10-19): "N Members" over the card
    /// with a search button, then Add Members, then the members. The search and See All open the
    /// full list; a row is that member's card.
    private var membersSection: some View {
        VStack(alignment: .leading, spacing: 1) {
            membersHeader
            membersCard
        }
    }

    /// The reference's section header: headline, secondary grey, 16pt in, the search glyph in the
    /// same grey at the trailing edge.
    /// Tapping "N Members" opens the whole list (owner 2026-10-19: it replaces Members in the ⋯ menu).
    private var membersHeader: some View {
        Button { showAllMembers = true } label: {
            HStack(spacing: 4) {
                Text(membersTitle).font(.headline)
                Image(systemName: "chevron.right").font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
            }
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .padding(.leading, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(membersTitle), See All")
    }

    private var membersTitle: String {
        let n = conv?.users.count ?? 0
        return "\(n) Member\(n == 1 ? "" : "s")"
    }

    /// The reference shows six members; past six, the first five and See All.
    private static let membersShown = 6

    /// What the member order depends on. The sort runs when one of these changes, not on every
    /// redraw of the page (2026-10-19 fix round: a large group made each redraw slow).
    struct MembersKey: Equatable {
        let users: [String]
        let admins: [String]
        let names: [String: String]
    }
    private var membersKey: MembersKey {
        let c = conv
        return MembersKey(users: c?.users ?? [], admins: c?.admins ?? [], names: c?.names ?? [:])
    }
    /// The members in page order, from the cache (`sortedIds`); sorted here only until it fills.
    private var memberIds: [String] {
        if sortedIds.isEmpty, let c = conv, !c.users.isEmpty { return GroupMembers.sorted(c, me: me) }
        return sortedIds
    }

    private var membersCard: some View {
        let c = conv
        let all = memberIds
        let hasMore = all.count > Self.membersShown
        let shown = hasMore ? Array(all.prefix(Self.membersShown - 1)) : all
        return VStack(spacing: 0) {
            if canAdd {
                MemberCircleRow(icon: "plus", title: "Add Members") { showAdd = true }
                memberDivider
            }
            ForEach(Array(shown.enumerated()), id: \.element) { i, uid in
                if i > 0 { memberDivider }
                GroupInfoMemberRow(conv: c, uid: uid, me: me) { openMember(uid) }.equatable()
            }
            if hasMore {
                memberDivider
                MemberCircleRow(icon: "chevron.down", title: "See All") { showAllMembers = true }
            }
        }
        .profileSurface(plain: cardColor)
    }

    /// The reference's separator starts at the text: 16 in + the 36pt photo + 12.
    private var memberDivider: some View { Divider().padding(.leading, 64) }

    private func openMember(_ uid: String) {
        memberAction = MemberAction(id: uid, name: conv?.names[uid] ?? "User",
                                    isAdmin: conv?.isAdmin(uid) ?? false)
    }

    /// "All Members" and See All over a loose cloud of up to eleven faces, the biggest in the
    /// middle. The whole card is one button to the full, searchable list (owner 2026-10-19: a face
    /// does NOT open that member's card). Shown only where the admin panel turns it on
    /// (`Flags.memberCloud`).
    private var memberCloudCard: some View {
        Button { showAllMembers = true } label: {
            VStack(alignment: .leading, spacing: 4) {
                memberCloudHeader
                MemberBubbleCloud(faces: MemberFace.list(conv, Array(memberIds.prefix(MemberBubbleCloud.capacity))))
                    .equatable()
                    .padding(.horizontal, 8)
                    .padding(.bottom, 10)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .profileSurface(plain: cardColor)
        .accessibilityLabel("All Members, See All")
    }

    private var memberCloudHeader: some View {
        HStack(spacing: 8) {
            Text("All Members").font(.headline).foregroundStyle(.primary)
            Spacer(minLength: 8)
            HStack(spacing: 3) {
                Text("See All").font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, ProfileMediaCard.inset)
        .padding(.top, ProfileMediaCard.inset)
    }

    private func memberSheet(_ m: MemberAction) -> some View {
        GroupMemberSheet.make(cid: cid, conv: conv, me: me, uid: m.id,
                              onInfo: { uid in profileOf = MemberAction(id: uid, name: conv?.names[uid] ?? "User", isAdmin: false) },
                              onRemoved: { name in flashNotice("\(name) was removed from \(title).") })
    }

    // MARK: Media figures

    static func bytes(_ n: Int) -> String {
        n == 0 ? "None" : ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }

    /// The gallery's own list (memory, then its disk copy, else one read that also warms the gallery)
    /// gives the count; that list plus the open chat's cached messages give the storage.
    @MainActor private func loadMediaFigures() async {
        var all = GalleryCache.seed(cid)
        if all == nil, let fetched = await ChatService.galleryContent(cid) {
            let shown = fetched.filter { !HiddenMessages.isHidden($0.id) }
            GalleryCache.store[cid] = shown
            all = shown
        }
        if let all { galleryCount = MediaGalleryView.itemCount(all, cid: cid) }
        var byId: [String: Message] = [:]
        for m in (all ?? []) + (ThreadMessageCache.shared.messages(for: cid) ?? []) { byId[m.id] = m }
        let msgs = Array(byId.values)
        storageMessages = msgs
        let measured = await Task.detached(priority: .utility) { ChatMediaStorage.measure(msgs) }.value
        storage = measured
        ChatMediaStorage.known[cid] = measured
    }

    private func clearStorage() {
        let msgs = storageMessages
        ChatMediaStorage.clearCache(msgs)
        // The cache deletes are queued on its own disk queue; measure after they have run.
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            let measured = await Task.detached(priority: .utility) { ChatMediaStorage.measure(msgs) }.value
            storage = measured
            ChatMediaStorage.known[cid] = measured
        }
    }

    // MARK: Save to Photos

    /// Always asks for Photos access on the tap, as the Settings switch does (a refusal from a
    /// background save would otherwise leave "Always" showing while nothing is saved).
    private var saveOn: Bool {
        switch saveChoice {
        case .always: true
        case .never: false
        case .standard: AutoSaveToPhotos.isOn
        }
    }

    private func pickSaveChoice(_ c: AutoSaveToPhotos.ChatChoice) {
        AutoSaveToPhotos.setChoice(c, for: cid)
        saveChoice = c
        guard c == .always else { return }
        Task { @MainActor in
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status != .authorized, status != .limited else { return }
            AutoSaveToPhotos.setChoice(.standard, for: cid)
            saveChoice = .standard
            photosDenied = true
        }
    }

    /// Media from the cache or the server. Only when that makes the All Media card appear or go
    /// (the remembered count was wrong) does it animate, so the cards below slide instead of
    /// jumping; refreshing the tiles of a card already on screen stays a plain write.
    private func setMedia(_ next: [Message], hint: Int) {
        let wasShown = !media.isEmpty || mediaHint > 0
        let willShow = !next.isEmpty || hint > 0
        if wasShown == willShow {
            media = next; mediaHint = hint
        } else {
            withAnimation(.smooth(duration: 0.25)) { media = next; mediaHint = hint }
        }
    }

    /// Opens the photo viewer. The viewer runs its own morph, so `showGroupPhoto` is set plainly;
    /// only the bar fades, matching the close in `onClosingBegan`.
    private func openGroupPhoto() {
        showGroupPhoto = true
        withAnimation(.easeOut(duration: 0.28)) { chromeHiddenForPhoto = true }
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        // The bar sits above the viewer overlay and eats its touches, so the viewer's X is a bar
        // item, wired through closeSignal (ContactInfoView's rule). Otherwise the system's own
        // glass back button is the only thing up there (the mockup).
        if chromeHiddenForPhoto {
            ToolbarItem(placement: .topBarLeading) {
                Button { photoCloseTick &+= 1 } label: {
                    Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                }
                .tint(.primary)
            }
        } else {
            // ADD GROUP STORY, top right (owner 2026-10-23): the owner, and admins while the owner
            // allows it. The normal camera and editor; the last sheet posts to this group.
            // ⛔ SHOWN TO EVERYONE WHO MAY POST, WHATEVER THE SIZE (owner 2026-11-08): below the
            // minimum the tap explains when stories open instead of opening the camera.
            if let c = conv, GroupStoryRights.hasRight(c, me) {
                ToolbarItem(placement: .topBarTrailing) {
                    // The Stories tab's new-story mark, not a bare plus (owner 2026-10-26).
                    Button {
                        if GroupStoryRights.bigEnough(c) { GroupStoryCompose.open(GroupStoryTarget(c)) }
                        else { storyTooSmall = true }
                    } label: {
                        Image("ic_new_story").renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 26, height: 26)
                    }
                    .accessibilityLabel(ChannelWords.forChat(cid, "Add group story"))
                }
                // Two buttons, not one capsule (owner 2026-10-23): iOS 26 groups neighbouring bar
                // items into one glass shape unless a spacer splits them.
                if canEditInfo { ToolbarSpacer(.fixed, placement: .topBarTrailing) }
            }
            if canEditInfo {
                // Edit Group, top right (owner 2026-10-19).
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Edit") { showEdit = true }
                }
            }
        }
    }
}

/// The header photo's drawn rect, held outside SwiftUI's observation (see `artRect`).
final class GroupArtRect { var rect: CGRect = .zero }

// MARK: - Faces

/// One member's face: their photo, or their initial on their own colour pair
/// (`AvatarPalette.gradient(for:)`, the person profile's letter colours).
struct GroupFace: View {
    let name: String
    let photo: String?
    let size: CGFloat

    var body: some View {
        if ProfilePhotoIndex.hasPicture(photo) {
            AvatarView(name: name, photoUrl: photo, size: size)
        } else {
            Circle()
                .fill(LinearGradient(colors: AvatarPalette.gradient(for: name),
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: size, height: size)
                .overlay {
                    Text(initial).font(.system(size: size * 0.42, weight: .semibold)).foregroundStyle(.white)
                }
        }
    }

    private var initial: String {
        name.trimmingCharacters(in: .whitespaces).first.map { String($0).uppercased() } ?? "?"
    }
}

/// All Members as a loose cloud (owner's mockup 2026-10-19): two rows of faces of different sizes,
/// the biggest in the middle, smaller ones toward the edges. Fixed spots as shares of the card's
/// width, so it reads organic on every phone and never overlaps. Faces are not buttons: the card
/// around the cloud is.
private struct MemberBubbleCloud: View, Equatable {
    /// Plain values (2026-10-19 fix round), so the cloud is not redrawn while its faces stay the same.
    let faces: [MemberFace]

    static let height: CGFloat = 160
    /// x as a share of the width, y as a share of the height, diameter; the first member (me, then
    /// the admins) takes the middle.
    private static let slots: [(x: CGFloat, y: CGFloat, d: CGFloat)] = [
        (0.50, 0.50, 70), (0.30, 0.33, 54), (0.70, 0.35, 56), (0.32, 0.75, 46),
        (0.68, 0.74, 48), (0.12, 0.30, 40), (0.88, 0.30, 42), (0.14, 0.72, 36),
        (0.86, 0.72, 38), (0.50, 0.09, 28), (0.50, 0.91, 28),
    ]
    static var capacity: Int { slots.count }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                ForEach(Array(faces.prefix(Self.slots.count).enumerated()), id: \.element.uid) { i, f in
                    bubble(i, f, width: geo.size.width)
                }
            }
            .frame(width: geo.size.width, height: Self.height)
        }
        .frame(height: Self.height)
    }

    private func bubble(_ i: Int, _ f: MemberFace, width: CGFloat) -> some View {
        let s = Self.slots[i]
        return GroupFace(name: f.name, photo: f.photo, size: s.d)
            .position(x: s.x * width, y: s.y * Self.height)
            .accessibilityHidden(true)
    }
}

/// One face in the no-photo disc or the member cloud, as plain values.
private struct MemberFace: Equatable {
    let uid: String
    let name: String
    let photo: String?

    static func list(_ conv: Conversation?, _ ids: [String]) -> [MemberFace] {
        ids.map { MemberFace(uid: $0, name: GroupMemberRow.freshName(conv, $0) ?? conv?.names[$0] ?? "User",
                             photo: GroupMemberRow.freshPhoto(conv, $0)) }
    }
}

/// One member on the group page, the reference app's contact cell (owner's mockup 2026-10-19):
/// 36pt photo, 12 to the text, the name in the body style with their Role under it as a tinted
/// pill, Owner / Admin in grey at the end, 7 above and below. The trailing word stays beside a
/// Role here: that is the reference look the owner asked for.
private struct GroupInfoMemberRow: View, Equatable {
    // Plain values, read out of the group once (2026-10-19 fix round): a row whose member did not
    // change compares equal and is not redrawn when anything else in the group moves.
    let uid: String
    let name: String
    let photo: String?
    let rank: String?
    let role: GroupRole?
    let onTap: () -> Void

    init(conv: Conversation?, uid: String, me: String, onTap: @escaping () -> Void) {
        self.uid = uid
        self.name = uid == me ? "You" : (GroupMemberRow.freshName(conv, uid) ?? conv?.names[uid] ?? "User")
        self.photo = GroupMemberRow.freshPhoto(conv, uid)
        self.rank = GroupMembers.rank(conv, uid)
        self.role = conv?.roles[uid]
        self.onTap = onTap
    }

    static func == (a: Self, b: Self) -> Bool {
        a.uid == b.uid && a.name == b.name && a.photo == b.photo && a.rank == b.rank && a.role == b.role
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                AvatarView(name: name, photoUrl: photo, size: 36)
                nameStack
                Spacer(minLength: 8)
                if let rank {
                    Text(rank).font(.subheadline).foregroundStyle(MemberCircleRow.accessoryGrey)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var nameStack: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(name).font(.body).foregroundStyle(.primary).lineLimit(1)
                VerifiedMark(uid: uid, size: 13)
            }
            if let role { MemberLabelPill(role: role, uid: uid) }
        }
    }
}

/// A member's Role as the reference draws its member label off a bubble: caption text in the
/// member's name colour (the chat's sender colour), on a capsule of that colour at 14% (32% at
/// night), 8 either side and 1 above and below.
private struct MemberLabelPill: View {
    let role: GroupRole
    let uid: String
    @Environment(\.colorScheme) private var scheme

    /// The tag's own colour when it has one (owner 2026-10-28: the list ignored it), else the
    /// member's name colour as before.
    private var tint: Color {
        GroupRole.rgb(role.color).map { Color(hex: $0) } ?? Color(uiColor: BubblePalette.senderColor(uid))
    }

    var body: some View {
        Text(role.display)
            .font(.caption)
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 8).padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(scheme == .dark ? 0.32 : 0.14)))
    }
}

/// Add Members and See All: a glyph in a pale circle the size of a member's photo, then the title.
struct MemberCircleRow: View {
    let icon: String
    let title: String
    let onTap: () -> Void

    /// The reference's trailing-label grey (gray45 by day, gray25 at night).
    static let accessoryGrey = Color(uiColor: UIColor { t in
        t.userInterfaceStyle == .dark ? UIColor(white: 0xB9 / 255.0, alpha: 1) : UIColor(white: 0x84 / 255.0, alpha: 1)
    })

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                glyph
                Text(title).font(.body).foregroundStyle(.primary).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// A bold glyph in the reference's 20pt box, centred in the 36pt circle.
    /// GLASS, not the reference's flat grey (owner 2026-10-25: "+ button make it liquid glass"). It
    /// also takes the colour of a contact's photo-tinted profile, where this row is used too.
    private var glyph: some View {
        Image(systemName: icon)
            .font(.system(size: 16, weight: .bold))
            .foregroundStyle(.primary)
            .frame(width: 20, height: 20)
            .frame(width: 36, height: 36)
            .liquidGlass(Circle(), interactive: false)
    }
}

/// The upgrade's questions (2026-10-18): Photos access refused for Save to Photos, an export that
/// failed, and clearing this chat's cached media.
private struct GroupInfoUpgradeDialogs: ViewModifier {
    @Binding var photosDenied: Bool
    @Binding var exportError: String?
    let storage: ChatMediaStorage.Usage?
    @Binding var confirmClearStorage: Bool
    let onClearStorage: () -> Void

    func body(content: Content) -> some View {
        content
            .alert("Photos access is off", isPresented: $photosDenied) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Allow Fariin to add to your Photos in the iPhone Settings app, then choose Always again.")
            }
            .alert("Could not export this chat", isPresented: Binding(
                get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(exportError ?? "") }
            .alert("Clear cached media?", isPresented: $confirmClearStorage) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) { onClearStorage() }
            } message: {
                Text("This frees \(GroupInfoView.bytes(storage?.clearable ?? 0)) of copies that download again when you open them. No messages are deleted, and photos, videos and voice messages kept only on this phone stay.")
            }
    }
}

/// The group's members in the order every list shows them: me, then admins, then by name.
enum GroupMembers {
    /// 2026-10-19 fix round: each name lowercased once and the admins put in a Set, instead of
    /// both on every comparison of the sort (a large group redrew the page slowly).
    static func sorted(_ conv: Conversation?, me: String) -> [String] {
        guard let c = conv else { return [] }
        let admins = Set(c.admins)
        let keys = c.users.map { uid -> (String, Bool, String) in
            (uid, admins.contains(uid), (c.names[uid] ?? "").lowercased())
        }
        return keys.sorted { a, b in
            if a.0 == me { return true }
            if b.0 == me { return false }
            if a.1 != b.1 { return a.1 }
            return a.2 < b.2
        }.map(\.0)
    }

    /// "Owner" / "Admin" / nil, the trailing word on a member row.
    static func rank(_ conv: Conversation?, _ uid: String) -> String? {
        if let c = conv, !c.createdBy.isEmpty, c.createdBy == uid { return "Owner" }
        return (conv?.isAdmin(uid) ?? false) ? "Admin" : nil
    }
}

/// One member: photo, name, their Role under it, and Owner / Admin on the right.
struct GroupMemberRow: View, Equatable {
    /// ⛔ THE MEMBER'S OWN NAME WHEN THIS RUN HAS READ IT (audit 2026-10-26 item 22). The group's
    /// `names` / `photos` maps are copies made when someone joined, and went stale after a profile
    /// change until the server's copy job caught up. A profile this run already read
    /// (`ProfileStore.known`, memory only, no fetch) is fresher; otherwise the map. A deleted
    /// account keeps the map's "Deleted Account".
    static func freshName(_ conv: Conversation?, _ uid: String) -> String? {
        guard conv?.isDeletedAccount(uid) != true, let p = ProfileStore.shared.known(uid) else { return nil }
        let n = p.name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? nil : n
    }
    /// The same for the photo, under the member's own photo setting, as their profile page reads it.
    static func freshPhoto(_ conv: Conversation?, _ uid: String) -> String? {
        let mirror = conv?.photos[uid]
        guard conv?.isDeletedAccount(uid) != true, let p = ProfileStore.shared.known(uid),
              p.photoUrl != mirror else { return mirror }
        return PrivacyPrefs.allows(p.privacy, "photo", contactOfMine: PrivacyPrefs.mayViewPhotoOf(uid)) ? p.photoUrl : nil
    }

    // Plain values, read out of the group once (2026-10-19 fix round): a row whose member did not
    // change compares equal and is not redrawn when anything else in the group moves.
    let uid: String
    let name: String
    let photo: String?
    let rank: String?
    let role: GroupRole?
    /// "Promoted by <name>" under an admin, on the Administrators page only (owner 2026-11-14).
    let promoter: String?
    let onTap: () -> Void

    init(conv: Conversation?, uid: String, me: String, showPromoter: Bool = false, onTap: @escaping () -> Void) {
        self.uid = uid
        self.name = uid == me ? "You" : (GroupMemberRow.freshName(conv, uid) ?? conv?.names[uid] ?? "User")
        self.photo = GroupMemberRow.freshPhoto(conv, uid)
        self.rank = GroupMembers.rank(conv, uid)
        self.role = conv?.roles[uid]
        // Who made them admin (`adminBy`, written since 2026-10-18). Not for the owner, and not for
        // an admin from before that field, who simply has no second line.
        if showPromoter, uid != conv?.createdBy, let by = conv?.adminBy[uid], !by.isEmpty {
            let who = by == me ? "You" : (GroupMemberRow.freshName(conv, by) ?? conv?.names[by] ?? "User")
            self.promoter = "Promoted by \(who)"
        } else {
            self.promoter = nil
        }
        self.onTap = onTap
    }

    static func == (a: Self, b: Self) -> Bool {
        a.uid == b.uid && a.name == b.name && a.photo == b.photo && a.rank == b.rank && a.role == b.role
            && a.promoter == b.promoter
    }

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 12) {
                AvatarView(name: name, photoUrl: photo, size: 40)
                // The Role sits on the name's line, right of it (owner 2026-10-18: "not under the
                // name"). The name gives way first, so a long one truncates before the chip does.
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(name).foregroundStyle(.primary).lineLimit(1)
                        VerifiedMark(uid: uid, size: 13)
                        if let role { RoleChip(role: role).layoutPriority(1) }
                    }
                    if let promoter {
                        Text(promoter).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                // Owner / Admin at the reference app's size for this label (owner 2026-10-18): the
                // subheadline style (15pt), secondary grey, not the 17pt the name uses.
                // Owner / Admin always shows here, tag or no tag (owner 2026-10-19: "don't touch the
                // Owner and Admin text when I use a label"). The one-chip rule is for the chip only.
                if let rank { Text(rank).font(.subheadline).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 16).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// A member's Role (owner 2026-10-18): one line in the accent colour on a pale capsule, the emoji
/// in front when there is one.
struct RoleChip: View {
    let role: GroupRole
    var body: some View {
        // Its own colour when it has one (owner 2026-10-20), else the plain chip as before.
        let tint = GroupRole.rgb(role.color).map { Color(hex: $0) } ?? Color.fariinAction
        Text(role.display)
            .font(.subheadline)
            .lineLimit(1)
            .foregroundStyle(tint)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(Capsule().fill(tint.opacity(0.14)))
    }
}

/// The description editor and the disappearing timer, as the page always asked them.
private struct GroupInfoDialogs: ViewModifier {
    let cid: String
    /// The group's timer now, for the page's tick.
    let current: Int
    @Binding var showDescEdit: Bool
    @Binding var descText: String
    @Binding var showDisappear: Bool
    @Binding var pendingDisappear: Int?
    /// The timer picked on the page, asked about once the page is down (its onDismiss).
    @State private var chosenDisappear: Int?
    /// The page's "Could not do that" alert (`GroupInfoExits`), for a timer the server refused.
    @Binding var actionError: String?

    /// `setDisappear` answers false when nothing was written (2026-10-19 fix round): say so, the
    /// timer row stays on the value the group really has.
    private func setTimer(_ seconds: Int) {
        Task {
            let ok = await ChatService.setDisappear(cid, seconds: seconds)
            if !ok { actionError = "The disappearing message timer was not changed. Check your connection and try again." }
        }
    }

    func body(content: Content) -> some View {
        content
            .alert("Group description", isPresented: $showDescEdit) {
                TextField("Description", text: $descText)
                Button("Save") { let t = descText; Task { try? await ChatService.setGroupDescription(cid: cid, text: t) } }
                Button("Cancel", role: .cancel) {}
            }
            // ⛔ THE ONE-TO-ONE CHAT'S PAGE (owner 2026-10-18: "open the page exactly like a normal user's,
            // with all its features"): every preset and Custom, not a three-line menu. Off applies at
            // once; turning it ON still asks first, because in a group it deletes for every member.
            // The question after the page is really down (its onDismiss), not on a guessed delay
            // (audit 2026-10-20: a slow close dropped the alert).
            .sheet(isPresented: $showDisappear, onDismiss: {
                if let s = chosenDisappear { chosenDisappear = nil; pendingDisappear = s }
            }) {
                DisappearingMessagesView(cid: cid, current: current) { s in
                    // Off only when it is on: "no change" writes nothing, which is not a failure.
                    if s == 0 { if current != 0 { setTimer(0) } }
                    else if s != current {
                        // After the page has gone, so the question is not asked under a closing sheet.
                        chosenDisappear = s
                    }
                }
            }
            .alert("Turn on disappearing messages?", isPresented: Binding(
                get: { pendingDisappear != nil },
                set: { if !$0 { pendingDisappear = nil } }
            )) {
                Button("Cancel", role: .cancel) { pendingDisappear = nil }
                Button("Turn On") {
                    if let s = pendingDisappear { setTimer(s) }
                    pendingDisappear = nil
                }
            } message: {
                Text(ChannelWords.forChat(cid, "New messages in this group will be deleted for ALL members after \(ChatService.disappearLabel(pendingDisappear ?? 86_400)). Everyone will see that you turned this on."))
            }
    }
}

/// Clear, Leave, Report and Delete, each asked first, as the page always asked them.
private struct GroupInfoExits: ViewModifier {
    let cid: String
    let conv: Conversation?
    let me: String
    @Binding var confirmLeave: Bool
    @Binding var confirmEnd: Bool
    @Binding var confirmClear: Bool
    @Binding var confirmReport: Bool
    @Binding var confirmDelete: Bool
    @Binding var actionError: String?
    let onGone: () -> Void
    /// The page's own notice after a report (owner 2026-10-19: it was silent).
    var onReported: () -> Void = {}
    /// The owner's "Choose Another Owner" (owner 2026-10-25), and whether it handed the group over.
    @State private var pickOwner = false
    @State private var handedOver = false
    @State private var reportSheet: ReportTarget?

    private var iOwnIt: Bool { conv.map { !$0.createdBy.isEmpty && $0.createdBy == me } ?? false }

    private var otherMembers: [(id: String, name: String, photo: String?)] {
        guard let conv else { return [] }
        return conv.users.filter { $0 != me }.map { uid in
            (uid, conv.names[uid].flatMap { $0.isEmpty ? nil : $0 } ?? "Member", conv.photos[uid])
        }
    }

    private func leaveNow() {
        LeaveGroupUndo.shared.start(cid: cid, title: conv?.displayName(me) ?? "the group")
        Self.closeAfterShellPop(onGone)
    }

    /// ⛔ ONE MOVE TO THE CHAT LIST (owner 2026-11-08: after Leave Group he saw a white empty page,
    /// then the chat list). `start` hides the group, and MainShell empties the whole stack in one
    /// pop. Dismissing this page at the same moment popped it FIRST, onto the chat that had just
    /// gone blank, and the shell's pop came after: two pages. So this page no longer dismisses
    /// itself; only if it is still up after the shell's pop (opened outside the chat stack) does it.
    static func closeAfterShellPop(_ onGone: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { onGone() }
    }

    /// The owner leaving hands the group on (`ChatService.leaveGroup`: the longest-serving admin who
    /// is still a member, else the longest-serving member). Kasim 2026-10-21: say who, before it
    /// happens, so the owner never leaves without knowing.
    private var leaveMessage: String {
        let plain = ChannelWords.forChat(cid, "You won't get messages from this group any more.")
        guard let conv, !conv.createdBy.isEmpty, conv.createdBy == me else { return plain }
        let heir = conv.admins.first(where: { $0 != me && conv.users.contains($0) })
            ?? conv.users.first(where: { $0 != me })
        guard let heir else { return plain }
        let name = conv.names[heir].flatMap { $0.isEmpty ? nil : $0 } ?? "another member"
        return plain + ChannelWords.forChat(cid, " You own this group, so \(name) will become the owner.")
    }

    /// Who a group report names: admins.first can be ME (self-report), so another admin, else the
    /// creator, else any other member.
    private var reportTarget: String {
        let creator = conv?.createdBy
        return conv?.admins.first(where: { $0 != me })
            ?? ((creator?.isEmpty == false && creator != me) ? creator : nil)
            ?? conv?.users.first(where: { $0 != me })
            ?? ""
    }

    /// Close only on success (audit, 2026-09-24): a refused leave or delete was swallowed by `try?`
    /// and the page closed anyway.
    private func run(_ op: @escaping () async throws -> Void) {
        Task {
            do {
                try await op()
                await MainActor.run { onGone() }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run { actionError = msg }
            }
        }
    }

    func body(content: Content) -> some View {
        content
            // Apple's centred alert, as Leave and Report (owner 2026-10-19: the dialog came up as a
            // bubble pointing at a random spot). Hides history for ME only, on all my devices
            // (clearedAt on the group doc); nobody else loses anything.
            .alert("Clear this chat?", isPresented: $confirmClear) {
                Button("Cancel", role: .cancel) {}
                Button("Clear Chat", role: .destructive) { Task { await ChatService.deleteForMe(cid) } }
            } message: { Text(ChannelWords.forChat(cid, "Messages are cleared for you on all your devices. Others in the group still have them.")) }
            // owner 2026-10-18: Leave, Report and Delete ask in Apple's centred alert, not a sheet.
            .alert(ChannelWords.forChat(cid, "Leave Group?"), isPresented: $confirmLeave) {
                Button("Cancel", role: .cancel) {}
                // Out of the list and the screen at once, with an Undo bar; the real leave runs after
                // 5 s (owner 2026-10-25). See `LeaveGroupUndo`.
                // The owner may pick the next owner instead (the reference app's "Appoint Another Owner").
                if iOwnIt && !otherMembers.isEmpty {
                    Button("Choose Another Owner") { pickOwner = true }
                }
                Button("Leave", role: .destructive) { leaveNow() }
            } message: { Text(leaveMessage) }
            .sheet(isPresented: $pickOwner, onDismiss: {
                // No Undo after a hand-over (audit 2026-10-25): the transfer is already done, so an
                // Undo would leave the old owner in the group as a plain admin. The leave runs now.
                if handedOver { handedOver = false; leaveNow(); LeaveGroupUndo.shared.commit() }
            }) {
                NavigationStack {
                    ChooseNewOwnerSheet(cid: cid, members: otherMembers) {
                        handedOver = true
                        pickOwner = false
                    }
                }
            }
            .alert("End This Group?", isPresented: $confirmEnd) {
                Button("Cancel", role: .cancel) {}
                Button("End Group", role: .destructive) {
                    Task {
                        do { try await ChatService.endGroup(cid: cid) }
                        catch { await MainActor.run { actionError = error.localizedDescription } }
                    }
                }
            } message: { Text("Nobody will be able to send messages or start calls, and invite links stop working. Messages stay. This can't be undone.") }
            // The report sheet (owner 2026-11-08) replaced the "Report Spam?" alert. Its thanks page
            // offers Leave, which is the old "Report and Leave": it also blocks, so nobody in the
            // group can add me back (ChatService.blockGroup). The report lands while I am a member.
            .onChange(of: confirmReport) { _, on in
                guard on else { return }
                confirmReport = false
                let title = conv?.displayName(me) ?? "this group"
                reportSheet = ReportTarget(kind: .group, cid: cid, name: title, muteCid: cid,
                                           leaveTitle: "Leave \(title)",
                                           onLeave: { run { try await ChatService.blockGroup(cid: cid) } })
            }
            .sheet(item: $reportSheet) { ReportSheet(target: $0) }
            .alert(conv?.isChannel == true ? "Delete Channel?" : "Delete Group?", isPresented: $confirmDelete) {
                Button("Cancel", role: .cancel) {}
                Button("Delete for Everyone", role: .destructive) {
                    // Gone at the tap with 5 s to take it back (owner 2026-10-31); its chat closes
                    // too, not only this page (owner 2026-10-29).
                    LeaveGroupUndo.shared.start(cid: cid, title: conv?.displayName(me) ?? "the group",
                                                kind: conv?.isChannel == true ? .deleteChannel : .deleteGroup)
                    Self.closeAfterShellPop(onGone)
                }
            } message: {
                Text(conv?.isChannel == true
                     ? "This permanently deletes the channel and all its posts for everyone. Its followers lose it too. This cannot be undone."
                     : "This permanently deletes the group and all its messages for everyone. This cannot be undone.")
            }
            .alert("Could not do that", isPresented: Binding(get: { actionError != nil },
                                                              set: { if !$0 { actionError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(actionError ?? "") }
    }
}

// Multi-select sheet to add 1:1 contacts who aren't already in the group.
struct AddMembersSheet: View {
    let cid: String
    let existing: Set<String>
    init(cid: String, existing: Set<String>) { self.cid = cid; self.existing = existing }
    @Environment(\.dismiss) private var dismiss
    private var convRepo = ConversationsRepository.shared
    private var me: String { AuthService.shared.uid ?? "" }
    @State private var selected = Set<String>()
    @State private var query = ""
    @State private var results: [UserProfile] = []
    @State private var adding = false
    @State private var errorText: String?
    @State private var noticeText: String?

    private var candidates: [(id: String, name: String, photo: String?)] {
        convRepo.conversations
            // No demo chats (audit, 2026-09-24): same leak as New Group, a made-up person added
            // into a real group's `users`.
            .filter { !$0.isGroup && !$0.isCleared(me) && !DemoMode.isDemoConversation($0.id) }
            .compactMap { c in
                let u = c.otherUid(me)
                guard !u.isEmpty, !existing.contains(u) else { return nil }
                return (u, c.name(for: me), c.photoUrl(for: me))
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    /// Everyone this sheet has shown, for the chips of those picked (a search result stays named
    /// after the search changes).
    @State private var known: [String: (name: String, photo: String?)] = [:]

    /// Your chats, A to Z, as Select Members groups them.
    private func lettered(_ candidates: [(id: String, name: String, photo: String?)])
        -> [(letter: String, people: [(id: String, name: String, photo: String?)])] {
        let groups = Dictionary(grouping: candidates) { p -> String in
            let f = p.name.trimmingCharacters(in: .whitespaces).uppercased().first
            return f.map { $0.isLetter ? String($0) : "#" } ?? "#"
        }
        return groups.keys.sorted { $0 == "#" ? false : ($1 == "#" ? true : $0 < $1) }
            .map { ($0, groups[$0] ?? []) }
    }

    /// ⛔ SELECT MEMBERS' PAGE, EXACTLY (owner 2026-10-18: "make it look exactly like the select members
    /// page"): the picked people as chips on top, A to Z under it, results while searching, the
    /// Forward page's rows, X on the left and a blue Add with its spinner inside.
    var body: some View {
        // Built once per body (2026-10-19 fix round): the chat list was filtered and sorted twice.
        let candidates = self.candidates
        let letterGroups = lettered(candidates)
        return NavigationStack {
            List {
                if !selected.isEmpty {
                    Section("Adding · \(selected.count)") {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 14) {
                                ForEach(Array(selected).sorted(), id: \.self) { id in
                                    let p = known[id]
                                    Button { toggle(id) } label: {
                                        VStack(spacing: 4) {
                                            ZStack(alignment: .topTrailing) {
                                                AvatarView(name: p?.name ?? "", photoUrl: p?.photo, size: 52)
                                                Image(systemName: "xmark.circle.fill")
                                                    .font(.system(size: 18))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.white, .gray)
                                                    .offset(x: 4, y: -4)
                                            }
                                            Text(p?.name ?? "").font(.caption2).lineLimit(1).frame(width: 56)
                                                .foregroundStyle(.primary)
                                        }
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                if query.isEmpty {
                    if candidates.isEmpty {
                        Section {
                            Text("Search by name or username to add anyone.").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(letterGroups, id: \.letter) { group in
                        Section(group.letter) {
                            ForEach(group.people, id: \.id) { p in memberPickRow(p.id, p.name, p.photo) }
                        }
                    }
                } else {
                    Section("Results") {
                        let found = results.filter { $0.id != me && !existing.contains($0.id) }
                        if found.isEmpty { Text("No one found").foregroundStyle(.secondary) }
                        ForEach(found) { p in
                            memberPickRow(p.id, p.name.isEmpty ? p.handle : p.name, p.photoUrl)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $query, prompt: "Name or username")
            // One search per pause in typing (2026-10-19 fix round): each key used to start its own
            // search, and a slow early one could land after, and over, the last.
            .task(id: query) { await search(query) }
            .navigationTitle("Add Members")
            .navigationBarTitleDisplayMode(.inline)
            .alert("Couldn't add members", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(errorText ?? "") }
            .alert("Members added", isPresented: Binding(get: { noticeText != nil }, set: { if !$0 { noticeText = nil } })) {
                Button("OK") { dismiss() }
            } message: { Text(noticeText ?? "") }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { add() } label: {
                        if adding { ProgressView().tint(Color.onFariinAction) } else { Text("Add").fontWeight(.semibold) }
                    }
                    .disabled(selected.isEmpty || adding)
                    .buttonStyle(.borderedProminent).tint(Color.fariinAction)
                    .foregroundStyle(Color.onFariinAction)
                }
            }
        }
    }

    private func add() {
        let ids = Array(selected)
        adding = true
        Task {
            do {
                let keyless = try await ChatService.addGroupMembers(cid: cid, add: ids)
                await MainActor.run {
                    if keyless.isEmpty { dismiss() }
                    else {
                        noticeText = "\(keyless.joined(separator: ", ")) hasn't opened Fariin yet. They'll see messages once they do."
                        adding = false
                    }
                }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run { errorText = msg; adding = false }
            }
        }
    }

    /// Select Members' row (`NewGroupView.memberRow`): the Forward page's spacing and circle.
    @ViewBuilder private func memberPickRow(_ id: String, _ name: String, _ photo: String?) -> some View {
        Button { known[id] = (name, photo); toggle(id) } label: {
            HStack(spacing: 12) {
                AvatarView(name: name, photoUrl: photo, size: 40)
                HStack(spacing: 4) {
                    Text(name).font(.system(size: 17)).foregroundStyle(.primary)
                    VerifiedMark(uid: id, size: 13)
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: selected.contains(id) ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(selected.contains(id) ? Color.fariinAction : Color.secondary)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .alignmentGuide(.listRowSeparatorLeading) { _ in 52 }
    }

    /// Run by `.task(id: query)`: a newer query cancels this one, during the pause or after.
    private func search(_ q: String) async {
        let trimmed = q.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { results = []; return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        var r = await ChatService.searchUsers(prefix: trimmed)
        guard !Task.isCancelled else { return }
        if r.isEmpty, let exact = await ChatService.findByHandle(trimmed) { r = [exact] }
        guard !Task.isCancelled else { return }
        results = r
    }

    private func toggle(_ id: String) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }
}

// Tap a group member → see their profile (avatar, name, @handle, about) + admin actions.
struct GroupMemberSheet: View {
    let cid: String
    let member: GroupInfoView.MemberAction
    let iAmAdmin: Bool
    let ownerUid: String
    var canManageAdmins: Bool = false      // Conversation.canManageAdmin: promote/demote + set their rights
    var canRestrict: Bool = false          // I hold the Restrict-members right → can remove/mute
    var currentRights: [String]? = nil      // this admin's granted rights (nil = the defaults/legacy)
    var grantable: [String] = []            // owner 2026-10-18: the rights I may hand out (all, for the owner)
    // owner 2026-10-25: Transfer Ownership asks the server first, then for my password.
    @State private var showTransferPassword = false
    @State private var memberPhotoFrame: CGRect = .zero
    /// While the photo is out, the circle is empty: the flying copy lands into it (no double, no flash).
    @State private var memberPhotoOpen = false
    @State private var transferred = false
    @State private var noPasswordAlert = false
    @State private var showCreatePassword = false
    @State private var transferRefused: String?
    @State private var showMyRights = false
    var mutedUntil: Double = 0              // ms; > now = currently restricted
    var role: GroupRole? = nil              // their Role (owner 2026-10-18), nil = none
    var canEditRole: Bool = false           // Conversation.canSetRole: admins only, never the owner's by an admin
    @Environment(\.dismiss) private var dismiss
    @State private var profile: UserProfile?
    @State private var confirmRemove = false
    @State private var confirmPromote = false
    @State private var rights: Set<String> = []
    @State private var rightsLoaded = false
    private var me: String { AuthService.shared.uid ?? "" }
    private var isOwner: Bool { member.id == ownerUid }
    private var iAmOwner: Bool { ownerUid == me }
    // An admin is never held back (the rules exempt them), so no "Lift Restrictions" for one (audit).
    private var isMuted: Bool { !member.isAdmin && !isOwner && mutedUntil > ServerClock.now.timeIntervalSince1970 * 1000 }

    @State private var busy = false
    @State private var actionError: String?
    @State private var showProfileHere = false
    // ⛔ ONE PAGE (owner 2026-10-19): Member | Admin, the rights and the tag are edited here and
    // written together by Done, instead of on their own pushed pages.
    @State private var baseRights: Set<String> = []
    /// The Member | Admin switch: nil until touched, so it opens on what they are now.
    @State private var adminChoice: Bool? = nil
    @State private var roleText = ""
    @State private var roleColor: String?
    @State private var confirmDismissAdmin = false
    var onInfo: ((String) -> Void)? = nil   // push their profile on the opener's stack
    /// Said by the opener after a removal (owner 2026-10-19: it was silent), with their name.
    var onRemoved: ((String) -> Void)? = nil

    /// Every member action goes through here (audit, 2026-09-24). Each one was `try?` then dismiss:
    /// a refused Make Admin / Remove closed the sheet as if it had worked, and a second tap while the
    /// first was still waiting on the server wrote the change, and its "is now an admin" line, twice.
    private func run(_ op: @escaping () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            do {
                // Capped (loading audit 2026-11-17): offline a Firestore write never completes, so
                // the button spun forever. Refused at once offline, reported after the cap.
                try await GroupSettingWrite.confirmed(op)
                await MainActor.run { busy = false; dismiss() }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run { busy = false; actionError = msg }
            }
        }
    }

    /// owner 2026-10-25: Transfer Ownership. The server says first whether it can happen at all (no
    /// password on my account, or one made or changed in the last 5 hours), so nobody types a
    /// password for a transfer that will be refused. Then the password page.
    private func startTransfer() {
        guard !busy else { return }
        busy = true
        let cid = cid, heir = member.id
        Task {
            do {
                try await ChatService.checkOwnershipTransfer(cid: cid, to: heir)
                await MainActor.run { busy = false; showTransferPassword = true }
            } catch let refusal as ChatService.OwnershipRefusal where refusal.needsPassword {
                await MainActor.run { busy = false; noPasswordAlert = true }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run { busy = false; transferRefused = msg }
            }
        }
    }

    /// No password on my account. The Create Password button only where Settings would offer the
    /// page too (`passwordAddress`, a proven address the person can type).
    private var noPasswordMessage: String {
        AuthService.shared.passwordAddress == nil
            ? ChannelWords.forChat(cid, "To transfer group ownership, your account needs a password. Add one in Settings, then try again after 5 hours.")
            : ChannelWords.forChat(cid, "To transfer group ownership, your account needs a password. You can transfer ownership 5 hours after you create it.")
    }
    private var noPasswordActions: [DarkAlertAction] {
        if AuthService.shared.passwordAddress == nil { return [DarkAlertAction.cancel("OK")] }
        return [DarkAlertAction.cancel(), DarkAlertAction.confirm("Create Password") { showCreatePassword = true }]
    }

    /// My own admin rights, read only, in the edit page's rows with the switches off to the touch.
    /// The owner holds them all.
    private var myRightsPage: some View {
        let held = Set(currentRights ?? Conversation.Right.defaults.map(\.rawValue))
        return Form {
            if iAmOwner {
                Section {
                    Label("All rights", systemImage: "crown.fill")
                } footer: {
                    Text("You are the owner of this \(Conversation.Right.isChannel(cid) ? "channel" : "group"), so you can do everything in it, including adding admins and transferring ownership.")
                }
            } else {
                Section {
                    ForEach(Conversation.Right.allCases.filter { $0.applies(channel: Conversation.Right.isChannel(cid)) }) { r in
                        Toggle(r.shortLabel(channel: Conversation.Right.isChannel(cid)), isOn: .constant(held.contains(r.rawValue)))
                            .disabled(true)
                    }
                } header: {
                    Text("What you can do")
                } footer: {
                    Text("Only the owner, or the admin who made you an admin, can change these.")
                }
            }
        }
        .navigationTitle("My Admin Rights")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showMyRights = false } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close")
            }
        }
    }

    private func mute(_ seconds: Double) {
        run { try await ChatService.muteMember(cid: cid, uid: member.id, name: member.name, seconds: seconds) }
    }

    /// Their audience map, applied the same way ContactInfoView applies it. Sharing a group is not
    /// the same as being a contact, so the "My Friends" test is the real message-history one.
    /// The group's own copy of their photo, drawn on the first frame while the profile loads
    /// (owner 2026-10-20: the card opened blank, then the photo and @name pushed it taller).
    var photoHint: String? = nil

    private var gatedMemberPhoto: String? {
        guard let p = profile else { return photoHint }
        return PrivacyPrefs.allows(p.privacy, "photo",
                                   contactOfMine: PrivacyPrefs.mayViewPhotoOf(member.id)) ? p.photoUrl : nil
    }
    private var gatedMemberAbout: String? {
        guard let p = profile else { return nil }
        return PrivacyPrefs.allows(p.privacy, "bio",
                                   contactOfMine: PrivacyPrefs.isContact(member.id)) ? p.about : nil
    }

    // ⛔ ONE PLAIN PAGE (owner 2026-10-19, his own layout, unlike the reference app's): centred
    // photo and name, Member | Admin, the rights as checkmark rows, one Tag field, then plain text
    // rows. No cards, no section headings, no bottom bar: Done in the top bar saves. Nothing here
    // pushes; the photo opens their regular profile on the group page's own stack, so Back lands
    // on the group again. Block and Report live on that profile, as for anyone else.
    private var card: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    private static let rowSide: CGFloat = 20
    private var rowLine: some View { Divider().padding(.leading, Self.rowSide) }

    // MARK: One-page editing (owner 2026-10-19)

    /// Someone else, and not the owner: the only people this page may change.
    private var isOther: Bool { member.id != me && !isOwner }
    private var firstName: String {
        member.name.split(separator: " ").first.map(String.init) ?? member.name
    }
    /// The rights I may hand out, in the model's order (the Edit Admin Rights page's own list).
    private var shownRights: [Conversation.Right] {
        Conversation.Right.allCases.filter { grantable.contains($0.rawValue) && $0.applies(channel: Conversation.Right.isChannel(cid)) }
    }
    /// What goes out: only rights I may grant, as AdminRightsView.save sends them.
    private var rightsList: [String] {
        Conversation.Right.allCases.map(\.rawValue).filter { rights.contains($0) && grantable.contains($0) }
    }
    private var mayEditRights: Bool { isOther && canManageAdmins }
    private var adminSelected: Bool { adminChoice ?? member.isAdmin }
    private var adminBinding: Binding<Bool> {
        Binding(get: { adminSelected }, set: { adminChoice = $0 })
    }
    private var rightsChanged: Bool { mayEditRights && member.isAdmin && adminSelected && rights != baseRights }
    private var promoting: Bool { mayEditRights && !member.isAdmin && adminSelected }
    /// Member picked for a current admin: dismissed as admin on Done, after the confirm.
    private var demoting: Bool { mayEditRights && member.isAdmin && !adminSelected }
    private var cleanedRole: String { GroupRole.clean(roleText) }
    private var roleChanged: Bool {
        canEditRole && (cleanedRole != (role?.text ?? "") || (!cleanedRole.isEmpty && roleColor != role?.color))
    }
    private var hasChanges: Bool { rightsChanged || promoting || demoting || roleChanged }
    /// Done only on a page with something it could save.
    private var showsSave: Bool { mayEditRights || canEditRole }

    /// Done. A demote asks first (the Dismiss confirm), everything else goes straight out.
    private func saveChanges() {
        guard hasChanges, !busy else { return }
        if demoting { confirmDismissAdmin = true; return }
        commit(demote: false)
    }

    /// Everything changed on the page in one go: demote, or promote (with the ticked rights), or
    /// the new rights, then the tag. Same calls the old pushed pages made.
    private func commit(demote: Bool) {
        let cid = cid, uid = member.id, name = member.name
        let list = rightsList
        let promote = !demote && promoting, newRights = !demote && rightsChanged
        let writeRole = roleChanged, roleWords = cleanedRole, roleEmoji = role?.emoji, roleTint = roleColor
        run {
            if demote, Conversation.Right.isChannel(cid) {
                // A channel's only members are its admins: a dismissed one follows it again.
                try await ChannelService.dismissAdmin(cid: cid, uid: uid)
                await MainActor.run { ToastNotice.show("\(name) is no longer an admin") }
            } else if demote {
                try await ChatService.demoteGroupAdmin(cid: cid, uid: uid, name: name)
            } else if promote {
                try await ChatService.promoteGroupAdmin(cid: cid, uid: uid, name: name, rights: list)
            } else if newRights {
                try await ChatService.setAdminRights(cid: cid, uid: uid, rights: list)
            }
            if writeRole {
                try await ChatService.setRole(cid: cid, uid: uid, text: roleWords, emoji: roleEmoji, color: roleTint)
            }
        }
    }

    // ⛔ SHORT CARD (owner 2026-10-19, after the reference app's member card): the sheet is as tall
    // as what is on it and never grows. Photo, name, Message/Voice/Video, then the rows that apply:
    // Make Group Admin, Info, Remove from Group. Rights, tag and the profile each rise as their own
    // sheet over it (owner 2026-10-22), so the card never grows.
    @State private var showEdit = false
    // The last card measured, so the next opens at about its size instead of jumping from a guess.
    @State private var cardHeight: CGFloat = MemberCardMemo.height
    /// "@name", or one blank space so the line keeps its height until the profile is in.
    private var handleLine: String {
        guard let h = profile?.handle, !h.isEmpty else { return " " }
        return "@\(h)"
    }

    var body: some View {
        NavigationStack {
            shortCard
            .toolbar(.hidden, for: .navigationBar)
            // ⛔ ITS OWN PAGE, STRAIGHT AWAY (owner 2026-10-20: "the sheet opens full first, then
            // the tag page"). It rises over the short card, which stays as it is behind it.
            .sheet(isPresented: $showEdit) {
                NavigationStack { editPage }
                    .presentationDetents([.large])
            }
            // ⛔ THE PROFILE RISES FROM THE BOTTOM, THE CARD STAYS SHORT (owner 2026-10-22: "dont make
            // sheet full ... make it bottom"). Reverses 2026-10-20's grow-then-push, as Edit above.
            .sheet(isPresented: $showProfileHere) {
                NavigationStack {
                    ContactInfoView(cid: ChatService.convId(me, member.id), name: member.name,
                                    photoUrl: gatedMemberPhoto, source: .member)
                }
                .presentationDetents([.large])
            }
            .task {
                // The phone's saved copy first (no network), then the server's (2026-10-20).
                if profile == nil { profile = await ProfileStore.shared.cachedPeer(member.id) }
                if let fresh = await ProfileStore.shared.fetch(member.id) { profile = fresh }
                // Audit round 2, A4 (2026-11-26): the bio doc as an audience gate, as ContactInfoView.
                // Refused = hidden; allowed or no answer keeps `about` under the client gate.
                if await ProfileStore.shared.bioVisibleToMe(member.id) == false { profile?.about = "" }
            }
            .onAppear {
                guard !rightsLoaded else { return }
                rightsLoaded = true
                rights = currentRights.map(Set.init) ?? Set(Conversation.Right.defaults.map(\.rawValue))
                baseRights = rights
                roleText = role?.text ?? ""
                roleColor = role?.color
            }
            .onChange(of: roleText) { _, new in
                // Typing or pasting past the limit keeps the first 24, as RoleEditorView does.
                if new.utf16.count > GroupRole.maxText { roleText = GroupRole.fit(new, max: GroupRole.maxText) }
            }
            // ⛔ BLUE MAKE ADMIN, WHITE TEXT — owner 2026-10-21 (blue) and 2026-10-22 (white text on
            // both buttons). A SwiftUI `.alert` paints every label in its tint, so blue fill meant blue
            // text; the UIKit alert sets the fill (tint) and the labels apart.
            .darkAlert("Make \(member.name) an admin?",
                       message: "They will be able to manage the group with the usual admin rights. You can change or remove them any time.",
                       isPresented: $confirmPromote,
                       tint: UIColor(red: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255, alpha: 1),
                       actions: [
                           DarkAlertAction(title: "Cancel", style: .cancel, run: {}, textColor: .white),
                           .confirm("Make Admin") {
                               let cid = cid, uid = member.id, name = member.name, list = rightsList
                               run { try await ChatService.promoteGroupAdmin(cid: cid, uid: uid, name: name, rights: list) }
                           }
                       ])
            .alert("Dismiss \(member.name) as admin?",
                                isPresented: Binding(get: { !showEdit && confirmDismissAdmin },
                                                     set: { confirmDismissAdmin = $0 })) {
                // Same write as Done with Member picked: demote, then the tag if it changed.
                Button("Dismiss Admin", role: .destructive) { commit(demote: true) }
                Button("Cancel", role: .cancel) {}
            }
            // owner 2026-10-25: the password page is the confirm (it names what happens). Closed after
            // a transfer, the card closes with it: I am no longer the owner it was drawn for.
            // owner 2026-10-25: a centred password dialog, not a page.
            .modifier(TransferPasswordAlert(isPresented: $showTransferPassword, cid: cid,
                                            heir: member.id, name: member.name) {
                transferred = true
                dismiss()
            })
            .darkAlert("Create a Password First", message: noPasswordMessage,
                       isPresented: $noPasswordAlert, actions: noPasswordActions)
            // The same page Settings opens for a first password.
            .sheet(isPresented: $showCreatePassword) {
                NavigationStack {
                    PasswordView(address: AuthService.shared.passwordAddress ?? "", isFirstPassword: true)
                }
            }
            .darkAlert("Can't Transfer Ownership",
                       message: transferRefused,
                       isPresented: Binding(get: { transferRefused != nil },
                                            set: { if !$0 { transferRefused = nil } }),
                       actions: [DarkAlertAction.cancel("OK")])
            // My own rights, to read (owner 2026-10-25: my row showed only Edit My Tag).
            .sheet(isPresented: $showMyRights) {
                NavigationStack { myRightsPage }
                    .presentationDetents([.medium, .large])
            }
            // ⛔ A REMOVAL IS A BAN (owner 2026-10-20, as the reference app): out of the group, and
            // until an admin unbans them they cannot rejoin, find it in search or open its page.
            .alert("Ban \(member.name)?",
                                isPresented: $confirmRemove) {
                Button("Ban", role: .destructive) {
                    let name = member.name, done = onRemoved
                    run {
                        try await ChatService.removeGroupMember(cid: cid, uid: member.id, name: name)
                        await MainActor.run { done?(name) }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(ChannelWords.forChat(cid, "They leave the group and can't rejoin, find it in search or open it until an admin unbans them."))
            }
            .alert("Could not do that", isPresented: Binding(get: { !showEdit && actionError != nil },
                                                              set: { if !$0 { actionError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(actionError ?? "") }
        }
        .presentationDetents([.height(cardHeight)])
        .presentationBackground(Color(uiColor: .systemGroupedBackground))
    }

    /// The card itself, measured so the sheet is exactly its height.
    private var shortCard: some View {
        VStack(spacing: 16) {
            header.padding(.top, 36)
            if member.id != me { tiles }
            quickRows
        }
        .padding(.horizontal, 16)
        // ⛔ The iOS 26 card floats above the home bar, so it needs no room for it (owner 2026-10-26:
        // empty space under Open Profile, too little over the photo).
        .padding(.bottom, 20)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { cardHeight = $0; MemberCardMemo.height = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle())
            }
            .padding(.top, 14).padding(.trailing, 14)
            .accessibilityLabel("Close")
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
    }

    /// Rights and tag, the owner's one-page editor, pushed from the card. Done writes it all.
    // ⛔ THE EDIT PAGE, REDESIGNED (owner 2026-10-20: "looks basic"). The person on top with their
    // badges as they will read, then the grouped cards the rest of the group pages use: Role, what
    // an admin may do, and the tag with its count, an example and Remove Tag.
    private var editPage: some View {
        ScrollViewReader { proxy in
        Form {
            Section {
                VStack(spacing: 8) {
                    AvatarView(name: member.name, photoUrl: gatedMemberPhoto, size: 80)
                    HStack(spacing: 6) {
                        Text(member.name).font(.title3.weight(.semibold)).lineLimit(1)
                        VerifiedMark(uid: member.id, size: 15)
                    }
                    HStack(spacing: 6) { headerChip }
                        .animation(.snappy(duration: 0.2), value: cleanedRole)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 4)
                .listRowBackground(Color.clear)
            }
            // No Member | Admin tabs here (owner 2026-10-21: "remove that bar"). Making someone an
            // admin or dismissing them is on the member card (Make Group Admin, Dismiss Admin).
            if mayEditRights && adminSelected {
                Section {
                    ForEach(shownRights, id: \.id) { r in
                        Toggle(r.shortLabel(channel: Conversation.Right.isChannel(cid)), isOn: Binding(
                            get: { rights.contains(r.rawValue) },
                            set: { on in if on { rights.insert(r.rawValue) } else { rights.remove(r.rawValue) } }))
                        .disabled(busy)
                    }
                } header: {
                    Text("What this admin can do")
                }
            }
            if canEditRole {
                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "tag").foregroundStyle(.secondary)
                        if let e = role?.emoji { Text(e) }
                        TagTextField(text: $roleText, autoFocus: canEditRole && !mayEditRights)
                            .disabled(busy)
                        Text("\(roleText.utf16.count)/\(GroupRole.maxText)")
                            .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    TagColourRow(color: $roleColor)
                    .disabled(busy)
                    .id("tagColours")
                } header: {
                    Text("Tag")
                } footer: {
                    Text(ChannelWords.forChat(cid, "A short word next to the name in this group, like Host or Teacher. Everyone in the group sees it."))
                }
                if !(role?.text ?? "").isEmpty || !roleText.isEmpty {
                    Section {
                        Button("Remove Tag", role: .destructive) { roleText = "" }
                            .disabled(busy)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        // The tag field and its colours rise above the keyboard (owner 2026-10-21: the keys covered
        // them). The field is UIKit (`TagTextField`), so the Form does not scroll to it by itself.
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            guard canEditRole else { return }
            withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo("tagColours", anchor: .bottom) }
        }
        }   // ScrollViewReader
        // The photo close under the title (owner 2026-10-20: a large empty band above it).
        .contentMargins(.top, 0, for: .scrollContent)
        .listSectionSpacing(.compact)
        .navigationTitle(canEditRole && !mayEditRights ? (member.id == me ? "My Tag" : "Tag") : firstName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { showEdit = false } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close")
            }
            ToolbarItem(placement: .topBarTrailing) { doneButton }
        }
        // Asked on this page when Member is picked here (audit 2026-10-20: the card's own confirm
        // is under this sheet and never showed, so Done did nothing).
        .alert("Dismiss \(member.name) as admin?",
               isPresented: Binding(get: { showEdit && confirmDismissAdmin },
                                    set: { confirmDismissAdmin = $0 })) {
            Button("Dismiss Admin", role: .destructive) { commit(demote: true) }
            Button("Cancel", role: .cancel) {}
        }
        // Said on this page: the card's own alert is under it while it is up.
        .alert("Could not do that", isPresented: Binding(get: { showEdit && actionError != nil },
                                                          set: { if !$0 { actionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(actionError ?? "") }
    }

    /// Done: live only once something changed, a spinner while it writes.
    @ViewBuilder private var doneButton: some View {
        if busy {
            ProgressView()
        } else if showsSave {
            // Blue, the app's prominent glass (owner 2026-10-20), as the story audience page's Done.
            Button("Done") { saveChanges() }
                .fontWeight(.semibold)
                .buttonStyle(.glassProminent)
                .tint(Color.fariinAction)
                .foregroundStyle(Color.onFariinAction)
                .disabled(!hasChanges)
        }
    }

    /// Centred: photo, name with one chip, @handle under. Tapping it opens their profile.
    private var header: some View {
        VStack(spacing: 6) {
            // Honor THEIR audience settings, like the 1:1 profile does (audit).
            AvatarView(name: member.name, photoUrl: gatedMemberPhoto, size: 96)
                // Owner 2026-11-13: the photo opens full screen out of its circle, like the profile
                // page, and lands back in it; the card stays open.
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { memberPhotoFrame = $0 }
                .opacity(memberPhotoOpen ? 0 : 1)
                .onTapGesture {
                    guard let url = gatedMemberPhoto, !url.isEmpty else { return }
                    memberPhotoOpen = true
                    PhotoViewerDoor.show(name: member.name, photoUrl: url, from: memberPhotoFrame) {
                        memberPhotoOpen = false
                    }
                }
                .padding(.bottom, 6)
            HStack(spacing: 6) {
                // The name gives way last (audit 2026-10-20: a long tag squeezed it to "Ab…").
                Text(member.name).font(.title2.weight(.bold)).lineLimit(1).layoutPriority(1)
                VerifiedMark(uid: member.id, size: 16, explains: true)
                headerChip
            }
            // The line is always there, blank until the @name is known, so the card's height
            // does not change (and the sheet does not jump) when the profile lands.
            Text(handleLine)
                .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Self.rowSide)
        .contentShape(Rectangle())
        .onTapGesture { if member.id != me { openProfile() } }
    }

    /// The tag as it reads right now: the field while it can be edited, else the saved one.
    private var liveTag: GroupRole? {
        let words = canEditRole ? cleanedRole : (role?.text ?? "")
        // The saved colour until the editor has loaded its own copy (owner 2026-10-21: the card
        // showed the tag grey; `roleColor` is only filled when Edit Admin Rights opens).
        return words.isEmpty ? nil : GroupRole(text: words, emoji: role?.emoji,
                                               color: canEditRole && rightsLoaded ? roleColor : role?.color)
    }

    /// One chip only (owner 2026-10-19): the tag, when there is one, stands in for Owner/Admin.
    /// Follows the Tag field and the Member | Admin switch as they change.
    /// ⛔ BOTH, side by side (owner 2026-10-20: "admin is the real badge, label is the label"):
    /// Owner / Admin is their rank, the tag is just a word, and one never hides the other.
    @ViewBuilder private var headerChip: some View {
        if isOwner || adminSelected { adminChip }
        if let t = liveTag { RoleChip(role: t) }
    }

    private var adminChip: some View {
        // Grey like the tag chip beside it, the icon kept (owner 2026-10-20: "no blue, a normal
        // grey badge, don't remove the icon").
        Label(isOwner ? "Owner" : "Admin", systemImage: isOwner ? "crown.fill" : "checkmark.shield.fill")
            .labelStyle(.titleAndIcon)
            .font(.subheadline)
            .lineLimit(1)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(Capsule().fill(Color(uiColor: .tertiarySystemFill)))
            .foregroundStyle(Color.primary)
    }

    /// Red Remove admin row (owner 2026-10-19), for an admin I may demote while Admin is still
    /// picked. Same confirm as the Member switch.
    private var showsRemoveAdmin: Bool { mayEditRights && member.isAdmin && adminSelected }

    /// Round glass circles with their names, the group page's own (owner 2026-10-20: the square
    /// tiles read boxy).
    private var tiles: some View {
        HStack(spacing: 0) {
            Button { openChat() } label: {
                PosterActionIcon(icon: "message.fill", diameter: 58, onPhoto: false, label: "Message")
            }
            .buttonStyle(.plain)
            Button {
                CallService.shared.startCall(to: member.id, name: member.name, photo: gatedMemberPhoto,
                                             video: false, fromProfile: true)
            } label: {
                PosterActionIcon(icon: "phone.fill", diameter: 58, onPhoto: false, label: "Voice")
            }
            .buttonStyle(.plain)
            Button {
                CallService.shared.startCall(to: member.id, name: member.name, photo: gatedMemberPhoto,
                                             video: true, fromProfile: true)
            } label: {
                PosterActionIcon(icon: "video.fill", diameter: 58, onPhoto: false, label: "Video")
            }
            .buttonStyle(.plain)
        }
    }

    /// What I may do to them in this group, then Info, then the red one last. The owner is protected:
    /// no admin demotes or removes them. Promote/demote/rights is `canManageAdmins`; removing needs
    /// the Restrict-members right, and removing an ADMIN is the owner's alone (firestore.rules
    /// nonOwnerAdminWriteOK).
    private var canMuteRow: Bool { isOther && canRestrict && !member.isAdmin }
    private var canTransfer: Bool { isOther && iAmOwner }

    /// Removing a member needs the Restrict-members right; removing an admin is the owner's alone.
    private var canRemove: Bool { isOther && canRestrict && (!member.isAdmin || iAmOwner) }
    private var makesAdmin: Bool { mayEditRights && !member.isAdmin }

    /// One card of icon rows under the tiles; only the rows I may use. Make Group Admin promotes at
    /// once with the default rights (owner 2026-10-19: "quick thing like remove and make admin").
    @ViewBuilder private var quickRows: some View {
        let rows = quickRowList
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(rows.indices, id: \.self) { i in
                    if i > 0 { Divider().padding(.leading, 58) }
                    rows[i]
                }
            }
            // The system's inset-grouped card (owner 2026-10-20: "Apple's size and corners"): rows
            // 52 tall, 16 in from the edge, and the large continuous corner iOS 26 cards wear.
            .profileSurface(plain: card, radius: 26)
        }
    }

    private var quickRowList: [AnyView] {
        var rows: [AnyView] = []
        if makesAdmin {
            // Asked first (owner 2026-10-20): it hands them power over the group.
            rows.append(AnyView(iconRow("checkmark.shield", "Make Group Admin") { confirmPromote = true }))
        }
        // No Member Tag or Mute rows on the card (owner 2026-10-19).
        if mayEditRights && member.isAdmin {
            rows.append(AnyView(iconRow("slider.horizontal.3", "Edit Admin Rights") { showEdit = true }))
        }
        // ⛔ A TAG FOR A MEMBER WHO IS NOT AN ADMIN (owner 2026-10-27): the owner, and an admin with
        // Change group info, give it from the member's card (an admin's tag is on Edit Admin
        // Rights). The member never sets their own. Same page, tag part only (`adminSelected` is
        // false for a member, so nothing about admin rights is shown or written).
        if member.id != me && !member.isAdmin && canEditRole {
            rows.append(AnyView(iconRow("tag", role == nil ? "Add Tag" : "Edit Tag") { showEdit = true }))
        }
        // My own card: my own tag (owner 2026-10-20). The rules let the owner, and admins with
        // change info, tag themselves.
        if member.id == me && canEditRole {
            rows.append(AnyView(iconRow("tag", role == nil ? "Add My Tag" : "Edit My Tag") { showEdit = true }))
        }
        // My own rights, read only (owner 2026-10-25), for the owner and for an admin.
        if member.id == me && (iAmOwner || member.isAdmin) {
            rows.append(AnyView(iconRow("checkmark.shield", "My Admin Rights") { showMyRights = true }))
        }
        if canTransfer {
            rows.append(AnyView(iconRow("crown", "Transfer Ownership") { startTransfer() }))
        }
        if member.id != me {
            rows.append(AnyView(iconRow("person.crop.circle", "Open Profile") { openProfile() }))
        }
        // Lift Restrictions for a restricted member (owner 2026-10-30: once restricted, nothing on
        // the page could undo it). Only the lift: the 2026-10-19 "no Mute row" still holds, so an
        // unrestricted member gets no row here.
        if canMuteRow && isMuted {
            rows.append(AnyView(muteRow))
        }
        if showsRemoveAdmin {
            rows.append(AnyView(iconRow("person.badge.minus", "Dismiss Admin", tint: .red) { confirmDismissAdmin = true }))
        }
        if canRemove {
            rows.append(AnyView(iconRow("nosign", Conversation.Right.isChannel(cid) ? "Ban from Channel" : "Ban from Group",
                                        tint: .red) { confirmRemove = true }))
        }
        return rows
    }

    private func iconRow(_ icon: String, _ title: String, tint: Color = .primary,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) { iconLabel(icon, title, tint: tint) }
            .buttonStyle(.plain)
            .disabled(busy)
    }

    private func iconLabel(_ icon: String, _ title: String, tint: Color) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 17, weight: .regular)).frame(width: 28)
            Text(title).font(.body)
            Spacer(minLength: 0)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var muteRow: some View {
        if isMuted {
            Button {
                run { try await ChatService.unmuteMember(cid: cid, uid: member.id, name: member.name) }
            } label: { iconLabel("speaker.wave.2", "Lift Restrictions", tint: .primary) }
            .buttonStyle(.plain)
            .disabled(busy)
        } else {
            Menu {
                Button("1 hour")  { mute(3600) }
                Button("1 day")   { mute(86400) }
                Button("1 week")  { mute(604800) }
                Button("Until I lift it") { mute(0) }
            } label: { iconLabel("speaker.slash", ChannelWords.forChat(cid, "Mute in This Group"), tint: .primary) }
            .disabled(busy)
        }
    }

    private func openChat() {
        AppRouter.shared.pendingChatName = member.name
        AppRouter.shared.pendingChatPhoto = profile?.photoUrl
        AppRouter.shared.pendingChatId = ChatService.convId(me, member.id)
        // 2026-09-24 audit: create the chat the way every other entry point does.
        let other = member.id
        Task { await ChatService.openConversation(uid: other) }
        dismiss()
    }

    /// On the group page's stack when it handed us `onInfo` (Back returns to the group), else here.
    private func openProfile() {
        if let onInfo {
            let uid = member.id
            dismiss()
            onInfo(uid)
        } else {
            showProfileHere = true   // its own sheet over the card (see `body`)
        }
    }
}

/// The text handed to Share Group's sheet, as an `Identifiable` for `.sheet(item:)`.
struct ShareText: Identifiable { let id: String }

// MARK: - Members sheet (search / See All)

/// ⛔ THE MEMBERS SHEET — owner 2026-10-18, with the reference app's own: X, "Members", a sort
/// button; the members under A–Z headers with the letter index down the side; one card with Add
/// Members and Invite Via Group Link; the search bar at the bottom with the keys already up.
/// Opened by the members search button and by See All on the group page.
struct GroupMembersSheet: View {
    let cid: String
    init(cid: String) { self.cid = cid }
    @Environment(\.dismiss) private var dismiss
    private var repo = ConversationsRepository.shared
    private var me: String { AuthService.shared.uid ?? "" }
    @State private var query = ""
    /// Off at open: the keyboard comes up only when the field is tapped (owner 2026-10-19).
    @State private var searching = false
    @State private var adminsFirst = false
    @State private var opened: OpenedMember?
    @State private var showAdd = false
    @State private var showInvite = false

    private struct OpenedMember: Identifiable { let id: String }
    // The group itself, live (2026-10-20): roles and rights show the moment they change.
    @State private var live = LiveGroupDoc()
    private var conv: Conversation? { live.start(cid); return live.conv ?? repo.conversations.first { $0.id == cid } }
    // A member an admin kept from adding sees no Add (audit 2026-10-20; the rules refuse it).
    private var canAdd: Bool {
        guard let c = conv, c.groupMod.state != "ended", !c.fariinLocked else { return false }
        return c.adminCan(me, .inviteUsers)
            || (c.membersCanAdd && !c.isRestricted(me, .addMembers, now: Date().timeIntervalSince1970 * 1000))
    }
    private var canInvite: Bool {
        guard let c = conv, c.groupMod.state != "ended", !c.fariinLocked else { return false }
        return c.adminCan(me, .inviteUsers)
    }

    private func name(_ uid: String) -> String { uid == me ? "You" : (conv?.names[uid] ?? "User") }

    /// Members matching the search, sorted by name (or admins first, then by name). Each member's
    /// name and rank worked out once, not on every comparison (2026-10-19 fix round).
    private func members(_ c: Conversation?) -> [String] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        // "@ali" finds the member whose @username starts so (audit 2026-10-26 item 17).
        let handleQ = q.hasPrefix("@") ? String(q.dropFirst()) : q
        let admins = Set(c?.admins ?? [])
        let owner = c?.createdBy
        let rows = (c?.users ?? []).compactMap { uid -> (uid: String, name: String, rank: Int)? in
            let n = uid == me ? "You" : (c?.names[uid] ?? "User")
            guard q.isEmpty || n.lowercased().contains(q)
                    || (!handleQ.isEmpty && (handles[uid]?.lowercased().contains(handleQ) ?? false))
                    || (c?.roles[uid]?.display.lowercased().contains(q) ?? false) else { return nil }
            let rank = owner == uid ? 0 : (admins.contains(uid) ? 1 : 2)
            return (uid: uid, name: n, rank: rank)
        }
        let byRank = adminsFirst
        return rows.sorted { a, b in
            if byRank && a.rank != b.rank { return a.rank < b.rank }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }.map(\.uid)
    }

    /// What the list depends on: the sections are built again only when one of these changes.
    private struct ListKey: Equatable {
        let users: [String]
        let admins: [String]
        let names: [String: String]
        let roles: [String: GroupRole]
        let owner: String
        let query: String
        let adminsFirst: Bool
        let handles: Int
    }
    private var listKey: ListKey {
        let c = conv
        return ListKey(users: c?.users ?? [], admins: c?.admins ?? [], names: c?.names ?? [:],
                       roles: c?.roles ?? [:], owner: c?.createdBy ?? "", query: query, adminsFirst: adminsFirst,
                       handles: handles.count)
    }
    /// The members' @usernames, read once the first search starts (`ProfileStore.handles`).
    @State private var handles: [String: String] = [:]
    @State private var handlesAsked = false
    @State private var cachedSections: [(String, [String])] = []
    @State private var sectionsBuilt = false
    /// The letter a name files under: A–Z, everything else "#".
    private func letter(_ uid: String) -> String {
        guard let c = name(uid).folding(options: .diacriticInsensitive, locale: .current).first,
              c.isLetter, c.isASCII else { return "#" }
        return String(c).uppercased()
    }
    private func buildSections() -> [(String, [String])] {
        let list = members(conv)
        if adminsFirst { return [("", list)] }
        var out: [(String, [String])] = []
        for uid in list {
            let l = letter(uid)
            if let i = out.firstIndex(where: { $0.0 == l }) { out[i].1.append(uid) } else { out.append((l, [uid])) }
        }
        return out.sorted { a, b in a.0 == "#" ? false : (b.0 == "#" ? true : a.0 < b.0) }
    }

    var body: some View {
        let c = conv
        // The cache once it is built; built here only for the very first frame.
        let sections = sectionsBuilt ? cachedSections : buildSections()
        return NavigationStack {
            List {
                // ⛔ HIDE MEMBERS AT THE TOP OF THE MEMBER LIST (owner 2026-10-27), not on the group
                // page. Fariin staff only.
                if AdminStore.shared.isAdmin, query.isEmpty { HideMembersSection(cid: cid, on: c?.hideMembers == true) }
                ForEach(sections, id: \.0) { sec in
                    Section {
                        ForEach(sec.1, id: \.self) { uid in
                            GroupMemberRow(conv: c, uid: uid, me: me) { opened = OpenedMember(id: uid) }
                                .equatable()
                                .listRowInsets(EdgeInsets())
                        }
                    } header: {
                        if !sec.0.isEmpty { Text(sec.0) }
                    }
                    .sectionIndexLabel(sec.0.isEmpty ? nil : Text(sec.0))
                }
                if query.isEmpty && (canAdd || canInvite) {
                    Section {
                        if canAdd {
                            Button { showAdd = true } label: { actionRow("plus", "Add Members") }
                        }
                        if canInvite {
                            Button { showInvite = true } label: { actionRow("link", "Invite Via Group Link") }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .listSectionIndexVisibility(.visible)
            .searchable(text: $query, isPresented: $searching, prompt: "Search")
            .navigationTitle("Members")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $adminsFirst) {
                            Text("By Name").tag(false)
                            Text("Admins First").tag(true)
                        }
                    } label: { Image(systemName: "line.3.horizontal.decrease") }
                    .accessibilityLabel("Sort")
                }
            }
            .sheet(item: $opened) { o in
                GroupMemberSheet.make(cid: cid, conv: conv, me: me, uid: o.id,
                                      onRemoved: { ToastNotice.show("\($0) was removed from the group.") })
            }
            .sheet(isPresented: $showAdd) { AddMembersSheet(cid: cid, existing: Set(conv?.users ?? [])) }
            .navigationDestination(isPresented: $showInvite) {
                InviteLinkSheet(cid: cid, groupTitle: conv?.title ?? "Group", groupPhoto: conv?.avatarUrl,
                                initialCode: conv?.inviteCode ?? "", embedded: true)
            }
        }
        .onChange(of: listKey, initial: true) { _, _ in
            cachedSections = buildSections()
            sectionsBuilt = true
        }
        .onChange(of: query) { _, q in
            guard !q.isEmpty, !handlesAsked else { return }
            handlesAsked = true
            let uids = conv?.users ?? []
            Task { handles = await ProfileStore.shared.handles(for: uids) }
        }
    }

    private func actionRow(_ icon: String, _ title: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .medium)).foregroundStyle(.primary)
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color(.systemGray5)))
            Text(title).foregroundStyle(.primary)
            Spacer()
        }
    }
}

/// The member card's last measured height (audit 2026-10-20: each open started at 420 and jumped).
@MainActor enum MemberCardMemo { static var height: CGFloat = 420 }

/// The tag field with its OWN focus (owner 2026-10-20: the keyboard did not come up). The edit page
/// is a sheet over the member card, and focus held by the card does not reach a field in the sheet,
/// so the field keeps it here and asks for the keyboard once the sheet has risen.
struct TagTextField: View {
    @Binding var text: String
    let autoFocus: Bool
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Add a tag", text: $text)
            .submitLabel(.done)
            .focused($focused)
            .task {
                guard autoFocus else { return }
                try? await Task.sleep(nanoseconds: 550_000_000)
                focused = true
            }
    }
}

/// The tag's colour (owner 2026-10-20): eight dots, the chosen one ringed. nil = grey. Shared by the
/// member card's edit page and Add Admin (owner 2026-10-25: one design for both).
struct TagColourRow: View {
    @Binding var color: String?

    var body: some View {
        HStack(spacing: 0) {
            ForEach(GroupRole.colors, id: \.name) { c in
                let on = (color ?? "grey") == c.name
                Button { color = c.name == "grey" ? nil : c.name } label: {
                    Circle().fill(Color(hex: c.rgb))
                        .frame(width: 26, height: 26)
                        .padding(3)
                        .overlay(Circle().stroke(on ? Color(hex: c.rgb) : .clear, lineWidth: 2))
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(c.name.capitalized)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

/// The owner's "Choose Another Owner" from the Leave alert (owner 2026-10-25, the reference app's
/// "Appoint Another Owner"): pick a member, the server checks the transfer can happen, the password
/// page hands the group over, then `onTransferred` leaves.
struct ChooseNewOwnerSheet: View {
    let cid: String
    let members: [(id: String, name: String, photo: String?)]
    var onTransferred: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var picked: (id: String, name: String)?
    @State private var showPassword = false
    @State private var checking: String?
    @State private var failure: String?
    @State private var search = ""

    private var shown: [(id: String, name: String, photo: String?)] {
        let q = search.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? members : members.filter { $0.name.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List {
            if let failure {
                Section { Text(failure).foregroundStyle(.red) }
            }
            Section {
                ForEach(shown, id: \.id) { m in
                    Button { check(m.id, m.name) } label: {
                        HStack(spacing: 12) {
                            AvatarView(name: m.name, photoUrl: m.photo, size: 40)
                            Text(m.name).foregroundStyle(.primary).lineLimit(1)
                            Spacer(minLength: 0)
                            if checking == m.id { ProgressView() }
                        }
                    }
                    .disabled(checking != nil)
                }
            } footer: {
                Text(ChannelWords.forChat(cid, "The person you choose becomes the owner, then you leave the group."))
            }
        }
        .searchable(text: $search)
        .navigationTitle("Choose New Owner")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            CloseXToolbarItem(placement: .cancellationAction) { dismiss() }
        }
        .modifier(TransferPasswordAlert(isPresented: $showPassword, cid: cid, heir: picked?.id ?? "",
                                        name: picked?.name ?? "", leaving: true) { onTransferred() })
    }

    private func check(_ id: String, _ name: String) {
        guard checking == nil else { return }
        checking = id
        failure = nil
        Task {
            do {
                try await ChatService.checkOwnershipTransfer(cid: cid, to: id)
                await MainActor.run { checking = nil; picked = (id, name); showPassword = true }
            } catch let refusal as ChatService.OwnershipRefusal where refusal.needsPassword {
                await MainActor.run {
                    checking = nil
                    failure = "Create a password in Settings first, then try again."
                }
            } catch {
                let msg = error.localizedDescription
                await MainActor.run { checking = nil; failure = msg }
            }
        }
    }
}

/// The password for Transfer Ownership, in a centred dialog (owner 2026-10-25, his picture: "Enter
/// Password", a field, Cancel and Confirm). Firebase Auth checks it (it never reaches our server and
/// is never stored or logged here), then the server makes the hand-off and says why when it refuses.
struct TransferPasswordAlert: ViewModifier {
    @Binding var isPresented: Bool
    let cid: String
    let heir: String
    let name: String
    var leaving = false
    var onDone: () -> Void
    @State private var password = ""
    @State private var busy = false
    @State private var failure: String?

    private var message: String {
        leaving ? ChannelWords.forChat(cid, "Enter your password to finish this. \(name) will become the owner, then you leave the group.")
            : ChannelWords.forChat(cid, "Enter your password to finish this. \(name) will have full control of this group, including over you.")
    }

    func body(content: Content) -> some View {
        content
            .alert("Enter Password", isPresented: $isPresented) {
                SecureField("Password", text: $password)
                    .textContentType(.password)
                Button("Cancel", role: .cancel) { password = "" }
                Button("Confirm") { transfer() }
                    .disabled(password.isEmpty)
            } message: {
                Text(message)
            }
            .alert("Couldn't Transfer", isPresented: Binding(get: { failure != nil },
                                                              set: { if !$0 { failure = nil } })) {
                Button("Try Again") { isPresented = true }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(failure ?? "")
            }
            .overlay {
                if busy {
                    ProgressView()
                        .controlSize(.large)
                        .padding(24)
                        .liquidGlass(RoundedRectangle(cornerRadius: 20, style: .continuous), interactive: false)
                }
            }
            .allowsHitTesting(!busy)
    }

    private func transfer() {
        guard !busy, !password.isEmpty, !heir.isEmpty else { return }
        busy = true
        let typed = password
        password = ""
        let cid = cid, heir = heir, name = name
        Task {
            // The password proves it is me now: the fresh sign-in the server asks for.
            do {
                try await AuthService.shared.reauthPassword(typed)
            } catch {
                let words = AuthService.plainMessage(error, credentialHint: "That password is not right.")
                    ?? "Could not verify that. Try again."
                await MainActor.run { busy = false; failure = words }
                return
            }
            do {
                try await ChatService.transferGroupOwnership(cid: cid, to: heir)
                await MainActor.run {
                    busy = false
                    onDone()
                    ToastNotice.show("\(name) is now the owner")
                }
            } catch {
                let words = error.localizedDescription
                await MainActor.run { busy = false; failure = words }
            }
        }
    }
}

/// Fariin staff's Hide Members switch (2026-10-27). Saved by functions-groups setGroupHideMembers,
/// which refuses anyone who is not staff; the list follows the group document when it lands.
private struct HideMembersSection: View {
    let cid: String
    let on: Bool
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { on }, set: { want in
                guard !busy else { return }
                busy = true
                Task { @MainActor in
                    do {
                        _ = try await Functions.functions(region: "me-central1")
                            .httpsCallable("setGroupHideMembers").call(["cid": cid, "on": want])
                    } catch {
                        self.error = error.localizedDescription
                    }
                    busy = false
                }
            })) {
                Text("Hide Members")
            }
            .tint(.green)
            .disabled(busy)
        } footer: {
            // The count stays on the page (owner 2026-10-28), so the footer no longer says it goes
            // (owner 2026-10-30).
            Text("Fariin staff only. Members, admins and the owner won't see the member list. Messages don't change.")
        }
        .alert("Couldn't change that", isPresented: Binding(get: { error != nil },
                                                           set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(error ?? "") }
    }
}

/// The profile page's photo viewer in a window of its own, above any sheet (a member card is a
/// sheet, and an overlay inside it cannot reach the whole screen).
@MainActor enum PhotoViewerDoor {
    private static var window: UIWindow?

    private static var onClosed: (() -> Void)?

    static func show(name: String, photoUrl: String, from: CGRect, onClosed: (() -> Void)? = nil) {
        guard window == nil, let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) else { return }
        let w = UIWindow(windowScene: scene)
        w.windowLevel = .alert
        w.backgroundColor = .clear
        let host = UIHostingController(rootView: PhotoViewerHost(name: name, photoUrl: photoUrl, from: from))
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.isHidden = false
        window = w
        self.onClosed = onClosed
    }

    static func close() {
        // The real avatar comes back FIRST; the flying copy goes two frames later, so for that moment
        // both are on screen and never neither (owner 2026-11-13: a one-frame blink on landing).
        onClosed?(); onClosed = nil
        let w = window
        window = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.034) { w?.isHidden = true }
    }
}

private struct PhotoViewerHost: View {
    let name: String
    let photoUrl: String
    let from: CGRect
    @State private var shown = true

    var body: some View {
        // The whole photo, square corners, back into the round avatar (owner 2026-11-13, like Settings).
        ProfilePhotoViewer(name: name, photoUrl: photoUrl, sourceFrame: from, landsSquare: true, isPresented: $shown)
            .ignoresSafeArea()
            .onChange(of: shown) { _, now in if !now { PhotoViewerDoor.close() } }
    }
}
