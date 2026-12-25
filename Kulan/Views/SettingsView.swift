import SwiftUI
import PhotosUI
import UIKit
import AVFoundation   // CMTimeRange: the avatar video editor hands back its time window
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions
import AuthenticationServices   // Sign in with Apple button (connect Apple in Account settings)

// Custom-SVG row label (template asset tinted like an SF Symbol, sized to a list row).
// ONE row style for every settings row (the owner's the reference app side-by-side: ours read cramped and
// mixed — some rows had asset icons, some plain SF labels, all at the 44pt List default).
// the reference app's rhythm: ~54pt rows, a steady 26pt icon column, 17pt text.
// Not private: the settings SEARCH results draw their rows with this too. They used to build
// their own Labels from SF Symbols, so searching "Devices" produced a row that looked nothing like
// the Devices row one tap away (owner screenshot). One row style, one icon set, one place to change
// them.
struct SettingsRowLabel: View {
    let title: String
    let image: String
    var system = false
    init(_ title: String, _ image: String) { self.title = title; self.image = image }
    init(_ title: String, system: String) { self.title = title; self.image = system; self.system = true }
    /// ⛔ THE REFERENCE APP'S NUMBERS, READ FROM ITS SOURCE — owner, 2026-09-25, "cards, line spacing and
    /// icon sizes 100% like the reference". `OWSTableItem`: icon 24pt, 16pt from icon to text, body font;
    /// `OWSTableViewController2`: 13pt above and below the content (`cellVInnerMargin`), system
    /// inset-grouped cards, 20pt between sections. The separator starts under the text, as theirs.
    var body: some View {
        HStack(spacing: 16) {
            Group {
                if system {
                    Image(systemName: image).font(.system(size: 20))
                } else {
                    Image(image).renderingMode(.template).resizable().scaledToFit()
                }
            }
            .frame(width: 24, height: 24)
            Text(title).font(.body)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            if let key = NewBadges.key(forTitle: title), let until = NewBadges.until(key) {
                NewBadgePill(until: Date(timeIntervalSince1970: until / 1000))
            }
        }
        .padding(.vertical, 2)   // system row inset 11 + 2 = their 13
    }
}

/// The latest profile visitors on the Settings button (owner 2026-11-20), the way the reference app
/// stacks a short video's viewers: small round faces, each ringed in the page colour, overlapping,
/// the newest (first) in front.
struct VisitorFacesStack: View {
    let faces: [PlusVisitors.Face]
    private let size: CGFloat = 22
    private let overlap: CGFloat = 8
    private let ring: CGFloat = 1.5

    var body: some View {
        HStack(spacing: -overlap) {
            ForEach(Array(faces.prefix(3).enumerated()), id: \.element.id) { i, f in
                AvatarView(name: f.name, photoUrl: f.photoUrl, size: size)
                    .padding(ring)
                    .background(Circle().fill(Color(.systemBackground)))
                    .zIndex(Double(faces.count - i))
            }
        }
        .accessibilityHidden(true)
    }
}

/// What the Settings visitors button shows (owner 2026-11-20): his closed eye with lashes; with
/// visitors, the latest faces instead (the glass capsule widens to fit them), and the small blue
/// number for new ones. Shared with the Fariin Plus preview of the button.
struct SettingsVisitorsButtonLabel: View {
    let faces: [PlusVisitors.Face]
    let newCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let n = newCount
        Group {
            if faces.isEmpty {
                Image("ic_eye_closed_lashes").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 24, height: 24)
            } else {
                VisitorFacesStack(faces: faces)
            }
        }
            .overlay(alignment: .topTrailing) {
                if n > 0 {
                    Text(n > 99 ? "99+" : "\(n)")
                        .font(.system(size: 11, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(PlusBadgeStyle.color))
                        .fixedSize()
                        // The number rolls when it changes; the badge itself grows in (fades in
                        // with Reduce Motion). Both only play in the animated update from
                        // PlusVisitors, never on the first frame.
                        .contentTransition(.numericText())
                        .transition(reduceMotion ? AnyTransition.opacity : AnyTransition.scale.combined(with: .opacity))
                        .offset(x: 10, y: -8)
                }
            }
    }
}

/// The Fariin Plus row: the Settings row's measures. Owner 2026-11-19: named "Subscription", the
/// shooting star drawn in the text colour like the other row icons (white in dark mode).
struct SettingsPlusRowLabel: View {
    var body: some View {
        HStack(spacing: 16) {
            Image("ic_plus_badge").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 24, height: 24)
                // The star's art is wide and short, so at 24pt it read smaller than the other row
                // icons (owner 2026-11-20 "looks small"). Drawn larger in the same 24pt slot, so
                // the title and separator stay where every other row has them.
                .scaleEffect(1.35)
                .foregroundStyle(.primary)
            Text("Subscription").font(.body)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.vertical, 2)
    }
}

/// The "New" pill beside a Settings row's title (owner 2026-11-06, set in the admin panel; see
/// `NewBadges`). The timeline wakes once, at the end time, so an open screen loses it on time.
struct NewBadgePill: View {
    let until: Date
    /// The corner version for icon tiles (`newBadgeCorner`).
    var small = false
    var body: some View {
        TimelineView(.explicit([until])) { _ in
            if Date() < until {
                Text("New")
                    .font(.system(size: small ? 9 : 13, weight: .semibold))
                    .foregroundStyle(Color.green)
                    .padding(.horizontal, small ? 5 : 8)
                    .padding(.vertical, small ? 2 : 3)
                    .background(Color.green.opacity(0.16), in: Capsule())
                    .accessibilityLabel("New")
            }
        }
    }
}

// Parent settings — profile cell on top, then grouped rows that push to dedicated
// sub-screens (the standard settings structure), built our way with native List.
struct SettingsView: View {
    /// FARIIN NEWS OPENS AT ONCE (owner 2026-11-19: "it shows loading every time; the reference app
    /// opens the channel straight away"). The row went by the @fariin NAME, so every tap asked the
    /// server who that is and drew the visitor page's grey bars meanwhile. The channel is looked up
    /// on this phone first (my chat list, the channels I follow) and its chat opens like any chat;
    /// its id is kept, so even a phone that does not follow it skips the name lookup next time.
    @MainActor static func openFariinNews() {
        switch fariinNewsDoor() {
        case .chat(let t): GroupDirectory.openChat(t.id, title: t.name, photo: t.photo, push: true)
        case .page(let p): GroupDirectory.open(cid: p.cid, name: p.name, push: true)
        }
    }

    /// Where Fariin News leads: its chat (followed, or a member per the warmed preview) or its
    /// public page. Only looks things up on this phone; nothing is opened here.
    enum FariinNewsDoor: Hashable, Identifiable {
        case chat(ChatTarget), page(PublicGroupTarget)
        var id: String {
            switch self { case .chat(let t): return "c|" + t.id; case .page(let p): return "p|" + p.id }
        }
    }
    @MainActor static func fariinNewsDoor() -> FariinNewsDoor {
        let key = "settings.fariinNews.cid"
        let lists = ConversationsRepository.shared.conversations + ChannelFollows.shared.conversations
        if let c = lists.first(where: { $0.isChannel && $0.publicName.lowercased() == OfficialChannel.handle }) {
            UserDefaults.standard.set(c.id, forKey: key)
            return .chat(ChatTarget(id: c.id, name: c.title, photo: c.avatarUrl))
        }
        let cid = UserDefaults.standard.string(forKey: key)
            ?? GroupDirectory.cachedPreview(name: OfficialChannel.handle, cid: nil)?.cid
        if let cid { UserDefaults.standard.set(cid, forKey: key) }
        if let cid, let p = GroupDirectory.cachedPreview(name: OfficialChannel.handle, cid: cid), p.isMember {
            return .chat(ChatTarget(id: cid, name: p.title, photo: p.photoUrl))
        }
        return .page(PublicGroupTarget(cid: cid, name: OfficialChannel.handle))
    }

    /// ⛔ FARIIN NEWS SLIDES IN OVER SETTINGS (owner 2026-11-19: "it opens the chat list first, then
    /// the channel; open the channel directly"). The router door hands the chat to the Chats tab,
    /// which switches tabs and shows the chat list before the push. In the Settings tab on a phone
    /// the channel is pushed on Settings' own stack instead, Back returns to Settings, as the
    /// reference app does. The sheet and the two-column layout keep the router door.
    /// One destination for both, so Follow on the public page swaps it for the chat in place
    /// (Back still returns to Settings) instead of the router sending the chat to the Chats tab.
    @State private var newsDoor: FariinNewsDoor?
    /// The channel the Fariin News door has open, when known.
    private var newsDoorCid: String? {
        switch newsDoor {
        case .some(.chat(let t)): return t.id
        case .some(.page(let p)): return p.cid
        case .none: return nil
        }
    }
    @MainActor private func tapFariinNews() {
        guard asTab, !wide, Flags.groupsEnabled else { Self.openFariinNews(); return }
        newsDoor = Self.fariinNewsDoor()
    }

    var onSignOut: () -> Void
    var asTab = false   // true when shown as a bottom tab (no "Done" — nothing to dismiss)
    init(onSignOut: @escaping () -> Void, asTab: Bool = false) {
        self.onSignOut = onSignOut
        self.asTab = asTab
    }

    @Environment(\.dismiss) private var dismiss
    private var profile = ProfileStore.shared
    private var admin = AdminStore.shared   // @Observable: the Official Announcements section appears only for admins
    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue
    /// Six local chats for taking the website screenshots. Read back into `DemoMode.chatsInjected`
    /// at launch, so the switch survives a restart the way every other setting does. The row that
    /// shows it is gated on `DemoMode.isAvailable` — debug or TestFlight, never the App Store.
    @AppStorage("demoChats") private var demoChats = false
    /// Settings > Group Call Demo (owner, 2026-10-07): the simulated group call, isolated from the
    /// real call system (Views/GroupCallDemo).
    @State private var showGroupCallDemo = false
    @State private var showScreenShareDemo = false
    @State private var showEdit = false
    @State private var showQR = false
    @State private var showSearch = false
    @State private var showPhoto = false          // tap the avatar → full-screen photo morph
    /// The bar's buttons while the photo is up (X instead of visitors, no search / Done). Split from
    /// `showPhoto` the way ContactInfoView does it: they fade out on open and back in as the close
    /// BEGINS, with the same 0.28 s ease-out, while `showPhoto` keeps the viewer up until it lands.
    @State private var chromeHiddenForPhoto = false
    /// Whether a REAL photograph is on the avatar, as reported by the avatar itself rather than
    /// inferred from the url. See the `onPhotoResolved` note on `profileHeader`.
    @State private var meHasPhoto = false
    @State private var photoCloseTick = 0         // toolbar X → viewer close (see ProfilePhotoViewer.closeSignal)
    @State private var avatarFrame: CGRect = .zero   // the circle's global rect — the morph's start and end
    /// ⛔ TWO COLUMNS ON A WIDE WINDOW (owner 2026-11-16, iPad and the unfolded iPhone Duo): this list
    /// on the left, the page picked from it on the right. The same rule as the Chats tab
    /// (`ChatsView.wide`), and only for the tab, never the sheet. An iPhone is always compact, so on
    /// it every row is the `NavigationLink` it always was (`pageLink`).
    @Environment(\.horizontalSizeClass) private var hSizeClass
    /// The page in the right-hand column. Only ever set while `wide`.
    @State private var widePage: SettingsWidePage?
    /// Tab first, then size class, so an iPhone never even reads the switch.
    private var wide: Bool { asTab && hSizeClass == .regular && Flags.splitViewEnabled }

    /// The page a narrow row pushed and that is still open (any depth inside it), so turning the
    /// window wide can select it. Bookkeeping only: nothing on screen reads it.
    @State private var narrowPage: SettingsWidePage?
    /// The page to push again after turning narrow (the one the right-hand column showed). Nil at
    /// every other moment, so the narrow stack's extra destination below never fires.
    @State private var narrowRestore: SettingsWidePage?
    /// Could this screen ever turn wide: the tab, with the switch on. Off, the bookkeeping above is
    /// never written, so the sheet and a switched-off build do exactly what they did.
    private var canTurnWide: Bool { asTab && Flags.splitViewEnabled }

    var body: some View {
        columns
            // ⛔ THE OPEN PAGE SURVIVES A TURN (2026-11-17). Wide → narrow: the right-hand page is
            // pushed in the one column. Narrow → wide: the pushed page is selected on the right
            // (what was pushed inside it is the one loss). Typed text inside it is not kept.
            .onChange(of: wide) { _, isWide in
                var tx = Transaction()
                tx.disablesAnimations = true
                if isWide {
                    let p = narrowPage
                    withTransaction(tx) {
                        narrowPage = nil
                        narrowRestore = nil
                        if let p, rowExists(p) { widePage = p }
                    }
                } else if let p = widePage {
                    withTransaction(tx) { widePage = nil }
                    // After the narrow stack is on screen, or the push has nothing to land in.
                    // Only a page whose row still exists (Plus hidden, a role taken back: no push).
                    DispatchQueue.main.async {
                        guard rowExists(p) else { return }
                        withTransaction(tx) { narrowRestore = p }
                    }
                }
            }
            // A row that goes away (an admin role taken back, a switch turned off) takes its page
            // out of the right-hand column with it.
            .onChange(of: widePageGone) { _, gone in
                if gone { widePage = nil }
            }
    }

    @ViewBuilder private var columns: some View {
        if wide {
            NavigationSplitView {
                settingsList
                    .overlay(alignment: .bottom) { LeaveUndoBar() }
            } detail: {
                settingsDetail
            }
        } else {
            NavigationStack {
                settingsList
                    // Narrow is the root page again: nothing of ours is pushed.
                    .onAppear { if canTurnWide { narrowPage = nil } }
                    // A channel left from Fariin News shows its Undo here, where it was opened
                    // (owner 2026-11-20), the chat list's own bar over the same state.
                    .overlay(alignment: .bottom) { LeaveUndoBar() }
                    // ⛔ LEAVE GOES BACK TO SETTINGS (owner 2026-11-20: after leaving Fariin News he
                    // stayed on the channel). The chat closes its own info page first (ThreadView,
                    // 0.45 s); SwiftUI ignores a pop while that page is on top, so the door is
                    // cleared just after, the way Explore does it.
                    .onChange(of: LeaveGroupUndo.shared.hiddenIds) { old, new in
                        let gone = new.subtracting(old)
                        guard let open = newsDoorCid, gone.contains(open) else { return }
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            if newsDoorCid == open { newsDoor = nil }
                        }
                    }
                    .navigationDestination(item: $narrowRestore) { p in
                        settingsPageView(p).toolbar(.hidden, for: .tabBar)
                            .onAppear { narrowPage = p }
                    }
                    .navigationDestination(item: $newsDoor) { d in
                        Group {
                            switch d {
                            case .chat(let t):
                                // Audit round 2, A35 (2026-11-26): its in-chat opens push on this stack.
                                ThreadView(cid: t.id, title: t.name, photoUrl: t.photo).id(t.id)
                                    .environment(\.chatPushesInOwnStack, true)
                            case .page(let t):
                                PublicGroupSheet(target: t, pushed: true, openInStack: { chat in
                                    newsDoor = .chat(chat)
                                }).id(t.id)
                                    // Its visitor chat's quote cards push on this stack too (2026-11-30).
                                    .environment(\.chatPushesInOwnStack, true)
                            }
                        }
                        .toolbar(.hidden, for: .tabBar)
                    }
            }
        }
    }

    /// Is the row that opens `page` in the list right now. The same tests the list's own `if`s make.
    private func rowExists(_ page: SettingsWidePage) -> Bool {
        switch page {
        case .myProfile: return AppFeatures.myProfileCard
        case .subscriptions: return false   // replaced by Fariin Plus (owner 2026-11-19)
        case .chatBackup: return ChatBackup.enabled
        case .plus: return PlusStore.shared.visible
        case .visitors: return PlusVisitors.shared.shows
        case .announcements: return admin.isAdmin && Flags.inAppAnnouncementAdmin
        case .verification: return admin.isAdmin && Flags.verificationConsole && admin.can(.verify)
        default: return true
        }
    }

    /// The right-hand page's row has gone from the list. False when nothing is picked or narrow.
    private var widePageGone: Bool {
        guard wide, let p = widePage else { return false }
        return !rowExists(p)
    }

    /// The right-hand column: the picked page at the root of its own stack (its own rows push
    /// inside this column), remade per page. The tab bar stays: nothing here hides it.
    private var settingsDetail: some View {
        NavigationStack {
            if let p = widePage {
                settingsPageView(p)
            } else {
                Text("Select a setting")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .id(widePage)
    }

    /// ⛔ ONE DOOR FOR EVERY ROW THAT OPENS A PAGE. Narrow (every iPhone): exactly the row it was,
    /// `NavigationLink { <page>.toolbar(.hidden, for: .tabBar) } label: { <label> }`. Wide: a row
    /// that puts the page in the right-hand column and stays lit while it is there.
    @ViewBuilder
    private func pageLink<L: View>(_ page: SettingsWidePage, @ViewBuilder label: () -> L) -> some View {
        let row = label()
        if wide {
            let bg: Color? = widePage == page ? Color(uiColor: .systemFill) : nil
            Button { widePage = page } label: { row }
                .tint(.primary)
                .listRowBackground(bg)
        } else {
            NavigationLink {
                settingsPageView(page).toolbar(.hidden, for: .tabBar)
                    .onAppear { if canTurnWide { narrowPage = page } }   // bookkeeping for a turn to wide only
            } label: { row }
        }
    }

    /// The pages the rows open, each built exactly as its row built it before.
    @ViewBuilder
    private func settingsPageView(_ page: SettingsWidePage) -> some View {
        switch page {
        case .myProfile:
            GlowProfileView(uid: AuthService.shared.uid ?? "",
                            initialName: profile.me?.name ?? "",
                            initialPhoto: profile.me?.photoUrl)
        case .subscriptions: SubscriptionsView()
        case .account: AccountSettingsView(onSignOut: onSignOut)
        case .tabs: ChatFoldersPage()
        case .devices: DevicesView()
        case .notifications: NotificationsSettingsView()
        case .appearance: AppearanceSettingsView()
        case .chats: ChatsSettingsView()
        case .chatBackup: ChatBackupPage()
        case .stories: StorySettingsView()
        case .privacy: PrivacySettingsView()
        case .storage: StorageDataView()
        case .announcements: AnnouncementAdminView()
        case .verification: VerificationAdminView()
        case .about: AboutView()
        case .plus: PlusView()
        case .visitors: PlusVisitorsView()
        }
    }

    /// ⛔ FARIIN PLUS PROFILE VISITORS (owner 2026-11-19, the approved placement): a round glass
    /// button with an eye at the top left, the twin of the search button on the right, with a small
    /// blue number for new visitors. Only while Plus is visible to this account (`PlusVisitors.shows`).
    /// Narrow it pushes the page like a row would; wide it fills the right-hand column.
    private var visitorsButton: some View {
        let n = PlusVisitors.shared.newCount
        let faces = PlusVisitors.shared.faces
        return Button {
            if wide { widePage = .visitors } else { narrowRestore = .visitors }
        } label: {
            SettingsVisitorsButtonLabel(faces: faces, newCount: n)
        }
        .tint(.primary)
        .accessibilityLabel(n > 0 ? "Profile visitors, \(n) new" : "Profile visitors")
    }

    /// The list itself, unchanged; `body` puts it in a stack (narrow) or the left column (wide).
    private var settingsList: some View {
            List {
                // ⛔ THE HEADER IS BACK OUT OF THE CARD — his ask, 2026-09-11, with a screenshot of
                // the card he does not want: "remove the gray rounded background from the profile
                // avatar, name, and username area… do not combine the profile information and My
                // Profile into one section."
                //
                // ⚠️ THIS REVERSES HIS OWN 2026-09-05 item 16, which put them in one card. That ask
                // was about his identity being in two DISTANT places — the header up here and a
                // "My Profile" row a whole section down between Account and Devices. What he wanted
                // was them together, and they still are: header first, My Profile immediately under
                // it. Only the grey card around the header is gone. Do not merge them again.
                //
                // A Section with a clear row background rather than no Section at all: the spacing
                // above and below a grouped section is what keeps the header off the card under it,
                // and a bare row in the first section would take that card's background.
                Section {
                    // THE CIRCLE, restored on the owner's word after seeing the poster here.
                    //
                    // It read badly for a reason worth keeping: a List row cannot bleed, so the
                    // poster arrived as a rounded CARD rather than as the top of the page, and it is
                    // the only place in the app where you look at your own header directly above your
                    // own name — so the name appeared twice, once in the photo's caption and once
                    // under it. A profile page earns the poster because the photo IS the top of the
                    // screen there. Settings does not.
                    //
                    // TWO taps, not one (owner order: "when click profile picture go and open
                    // picture, don't go edit page"): the PICTURE opens the photo full screen, the
                    // way every other avatar in the app does; the name under it still opens Edit,
                    // and the Edit button is always there. No photo = nothing to view, so the
                    // circle falls back to Edit, which is where a photo gets added.
                    // ⛔ EDIT PROFILE / SHARE PROFILE under the name — owner 2026-10-13, with a picture of
                    // the two grey Liquid Glass capsules. ONLY these were added: the page is otherwise the
                    // design it had before the same day's redesign, which he asked to have back.
                    //
                    // ⛔ IN THE HEADER'S OWN ROW, not a second row — owner 2026-10-15 on build 942: a grey
                    // tray "like UI" under both buttons, there at rest, not after a tap. As the LAST row
                    // of the section, the buttons' row got the card-shaped (bottom-rounded) grey the
                    // header row above it never showed, despite the same clear row background. The
                    // borderless style (33c516c0) did not remove it. One row = the header row, which
                    // has always drawn clean.
                    VStack(spacing: 14) {
                        profileHeader
                        HStack(spacing: 12) {
                            profileButton("Edit profile") { showEdit = true }
                            profileButton("Share profile") { showQR = true }
                        }
                        // ⛔ ROOM FOR THE PRESS — owner 2026-10-13: a cut, border-like edge on the buttons
                        // when tapped. Interactive glass grows under the finger and the list row clips at
                        // its own edges. The margin keeps the growth inside the row.
                        .padding(.horizontal, 8)
                        .padding(.bottom, 5)
                    }
                    // Zero side insets, as the buttons' own row had: they keep their width. The header
                    // is centred, so the circle and name do not move.
                    .listRowInsets(EdgeInsets(top: 10, leading: 0, bottom: 0, trailing: 0))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }

                if AppFeatures.myProfileCard { Section {
                    // MY PROFILE, its own card directly under the header (2026-09-11, above).
                    // Destination is unchanged: `GlowProfileView` on his OWN uid, the page that
                    // already exists for photo, name, handle, bio, the Glow stats card and Posted
                    // stories. A second "my profile" screen would be a second place for those to
                    // drift.
                    pageLink(.myProfile) {
                        SettingsRowLabel("My Profile", "ic_account")
                    }
                } }   // hidden 2026-10-11 — see `AppFeatures.myProfileCard`

                Section {
                    // FARIIN PLUS, first in this card (owner 2026-11-19: one row, in the old
                    // Subscriptions place; the 10-27 Subscriptions preview row is gone). Only for an
                    // account the server lets see it (`PlusStore.visible`); for everyone else this row
                    // does not exist.
                    if PlusStore.shared.visible {
                        pageLink(.plus) {
                            SettingsPlusRowLabel()
                        }
                    }
                    // Account is data + session actions only — no profile fields here, they all
                    // live above now (see AccountSettingsView's own note, user direction 2026-07-22).
                    pageLink(.account) {
                        SettingsRowLabel("Account", "ic_account")
                    }
                    // Tabs (the chat folders page) has its own row here, between Account and
                    // Devices (owner 2026-11-29); it used to sit inside Settings > Chats.
                    pageLink(.tabs) {
                        SettingsRowLabel("Tabs", "ic_tabs")
                    }
                    pageLink(.devices) {
                        SettingsRowLabel("Devices", "ic_linked_devices")
                    }
                }

                Section {
                    pageLink(.notifications) {
                        SettingsRowLabel("Notifications", "ic_notifications")
                    }
                    pageLink(.appearance) {
                        SettingsRowLabel("Appearance", "ic_appearance")
                    }
                    // NO App Icon row here: it lives inside Appearance, and one door is enough (user
                    // 2026-07-29, after seeing both). Two rows leading to the same page reads as a
                    // duplicate, which is what it was.
                    pageLink(.chats) {
                        // ITS OWN OUTLINED DRAWING, not the tab bar's. `ic_chat` is a SOLID bubble
                        // because a tab bar icon has to read at 24pt against a selected pill; dropped
                        // into this list it was a black blob beside Account, Devices, Notifications
                        // and Privacy, which are all outlines. Same family, different weight — and a
                        // settings row wants the outline.
                        SettingsRowLabel("Chats", "ic_settings_chats")
                    }
                    // Owner 2026-11-12: Chat Backup is its own row here, not inside Chats.
                    if ChatBackup.enabled {
                        pageLink(.chatBackup) {
                            SettingsRowLabel("Chat Backup", system: "icloud")
                        }
                    }
                    pageLink(.stories) {
                        // ⛔ HIS NEW MARK, OUTLINE WEIGHT — owner, 2026-09-11, with the SVG. It is
                        // the same drawing the tab bar now fills, and the pair is the app's usual
                        // rule: a settings row is a place you go, so it takes the outline; the tab
                        // you are standing on takes the fill.
                        SettingsRowLabel("Stories", "ic_stories_stack")
                    }
                    pageLink(.privacy) {
                        SettingsRowLabel("Privacy & Security", "ic_privacy")
                    }
                    pageLink(.storage) {
                        SettingsRowLabel("Storage and Data", system: "externaldrive")
                    }
                }

                // THE OFFICIAL CHANNEL'S SENDING SIDE. The whole section is absent unless this
                // account has a row in `admins`, and that is not cosmetic: the Firestore rules refuse
                // every write behind it independently, so a person who found the screen would still
                // be unable to send anything. Hidden here so a normal user never sees a door they
                // cannot open.
                if admin.isAdmin {
                    // Off for now: the admin panel moves to a fariin.com subdomain (owner,
                    // 2026-09-25). See `Flags.inAppAnnouncementAdmin`.
                    if Flags.inAppAnnouncementAdmin {
                        Section {
                            pageLink(.announcements) {
                                SettingsRowLabel("Official Announcements", system: "megaphone")
                            }
                        } footer: {
                            Text(admin.isOwner ? "You are the owner of the Fariin channel."
                                               : "You can send announcements from the Fariin channel.")
                        }
                    }

                    // VERIFICATION, on its own capability. An admin who can send announcements is not
                    // thereby somebody who can put the app's name behind a stranger's identity, so
                    // this section appears only for `.verify` and the rules check the same thing
                    // again before any write lands.
                    if Flags.verificationConsole, admin.can(.verify) {
                        Section {
                            pageLink(.verification) {
                                SettingsRowLabel("Verification", system: "checkmark.seal")
                            }
                        } footer: {
                            Text("Give, change or withdraw a verified badge. Every decision is recorded permanently.")
                        }
                    }
                }

                Section {
                    // My QR Code lives in the top-left toolbar button — no duplicate row here.
                    // The system share sheet (see `InviteShare.present`): ShareLink's preview broke
                    // sharing into Messages and other messengers.
                    Button { InviteShare.present() } label: { SettingsRowLabel("Invite Friends", "ic_invite_friends") }
                        .tint(.primary)
                    // FARIIN NEWS, owner 2026-11-19: the Safety row here gave way to the official
                    // @fariin channel (Safety Tips still lives in Privacy & Security). The same door
                    // as an @fariin link: the channel's chat when followed, else its public page.
                    Button { tapFariinNews() } label: {
                        SettingsRowLabel("Fariin News", system: "newspaper")
                    }
                    .tint(.primary)
                    pageLink(.about) {
                        SettingsRowLabel("Help & About", system: "questionmark.circle")
                    }
                }

                // TESTFLIGHT AND DEBUG, NEVER THE APP STORE. This is the only demo switch left in
                // Settings: the "Demo story people" one in Story settings, which was gated the same
                // way and for the same reason, was removed on 2026-09-05.
                //
                // Six chats that live only in this phone's memory, added to the list above your
                // real ones so the website screenshots can be taken without signing out of your own
                // account. Nothing is written, nothing is uploaded, and nobody else can see them.
                // They are gone the moment the switch goes off or the app restarts.
                //
                // This is here rather than behind a demo LOGIN because that screen only appears
                // after a real sign-in succeeds, so reaching it meant making a second Apple or
                // Google account first. A switch in your own settings is one tap.
                if DemoMode.isAvailable {
                    Section {
                        Toggle("Demo chats", isOn: $demoChats).tint(.orange)
                            .onChange(of: demoChats) { _, on in
                                DemoMode.setChats(on)
                                ConversationsRepository.shared.refreshForDemo()
                                // The story row is built by its own repository and would not have
                                // noticed until the next launch, so the switch would have looked
                                // half-broken: chats appear at once, stories only tomorrow.
                                StoriesRepository.shared.refreshForDemo()
                            }
                        Button { showGroupCallDemo = true } label: {
                            Label("Group Call Demo", systemImage: "person.3.fill")
                        }
                        .tint(.orange)
                        Button { showScreenShareDemo = true } label: {
                            Label("Screen Share Demo", systemImage: "rectangle.on.rectangle")
                        }
                        .tint(.orange)
                    } footer: {
                        Text("Testers only. Adds seven local chats to your list and two people to the story row, for taking screenshots. They are made on this device, never uploaded, and nobody else can see them. Your own chats and your own story are not touched.")
                    }
                }
            }
            .voiceNoteBarSlot(showing: !showPhoto)   // under the header (owner, 2026-09-29); never over the photo
            // The Group Call Demo cover lives on the LIST, not on its row (owner, 2026-10-07: opening
            // the demo's Scenarios or People sheet closed the whole call). A cover attached to a List
            // row is torn down when the row is rebuilt, and presenting a sheet over it redraws the row.
            .fullScreenCover(isPresented: $showGroupCallDemo) { DemoGroupCallView() }
            // Same rule for the Screen Share Demo: its cover lives on the list too.
            .fullScreenCover(isPresented: $showScreenShareDemo) { ScreenShareDemoView() }
            // The bar titles what you are looking at: the page while it is the page, the picture
            // while the picture is open over it.
            .navigationTitle(showPhoto ? "Profile photo" : "Settings")
            .navigationBarTitleDisplayMode(.inline)
            // Nothing floats over the photo, top or bottom. The tab bar is a safe-area inset on the
            // list, not on the overlay, so hiding it moves no part of the header the morph flies out
            // of — and it comes back only after the close animation has landed.
            .toolbar(showPhoto ? .hidden : .automatic, for: .tabBar)
            .listSectionSpacing(20)   // the reference app's steady card rhythm — .compact left the gaps uneven
            .contentMargins(.top, 4, for: .scrollContent)   // remove the big gap above the avatar
            .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme ?? nil)
            .toolbar {
                // While the photo viewer is open, the leading slot holds its X — the top strip
                // belongs to the navigation bar, which eats overlay touches (same rule as
                // ContactInfoView) — and QR/Edit/Done step aside so nothing floats over the photo.
                ToolbarItem(placement: .topBarLeading) {
                    if chromeHiddenForPhoto {
                        Button { photoCloseTick &+= 1 } label: {
                            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
                        }
                        .tint(.primary)
                    } else if PlusVisitors.shared.shows {
                        visitorsButton
                    }
                }
                // ⛔ SEARCH, WHERE QR AND EDIT WERE — owner 2026-10-13: both are on the page now (Share
                // profile, Edit profile), so the bar keeps one button, and it opens Settings search.
                ToolbarItem(placement: .topBarTrailing) {
                    if !chromeHiddenForPhoto {
                        Button { showSearch = true } label: { Image(systemName: "magnifyingglass") }
                            .tint(.primary)
                            .accessibilityLabel("Search settings")
                    }
                }
                if !asTab {
                    ToolbarItem(placement: .topBarTrailing) {
                        if !chromeHiddenForPhoto { Button("Done") { dismiss() } }
                    }
                }
            }
            // Owner 2026-11-20: "Connecting" / "Waiting for network" shows on the Chats header ONLY
            // (reverses 2026-09-24 fix-all #173 here). Settings keeps its own title.
            // The same in-place morph a contact's photo uses: grows out of the circle, drag melts
            // the page away, closes back into it. It LANDS SQUARE (owner order) — a circle is how
            // the avatar is framed in a list, not how you look at your own picture, and the round
            // crop was cutting the photo off on all four sides.
            .overlay {
                if showPhoto {
                    ProfilePhotoViewer(name: profile.me?.name ?? "",
                                       photoUrl: profile.me?.photoUrl ?? "",
                                       sourceFrame: avatarFrame,
                                       landsSquare: true,
                                       closeSignal: photoCloseTick,
                                       onClosingBegan: {
                                           withAnimation(.easeOut(duration: 0.28)) {
                                               chromeHiddenForPhoto = false
                                           }
                                       },
                                       isPresented: $showPhoto)
                        .ignoresSafeArea()
                }
            }
            .sheet(isPresented: $showEdit) { EditProfileView() }
            .sheet(isPresented: $showQR) { MyQRView() }
            // Wide too, for now: a result is a row deep inside any page, not one of the right-hand
            // column's pages, so it cannot simply be selected there. It stays the full-screen cover.
            .fullScreenCover(isPresented: $showSearch) { SettingsSearchPage(onSignOut: onSignOut) }
            // The eye button's number: asked when Settings shows and when Plus appears for this account.
            .task(id: PlusVisitors.shared.shows) {
                PlusVisitors.shared.refreshCount()
                PlusVisitors.shared.refreshFaces()
            }
            .onAppear { PlusVisitors.shared.refreshCount(); PlusVisitors.shared.refreshFaces() }
            // ⚠️ THE HONEST HALF OF AN OPTIMISTIC PHOTO, and it belongs on THIS screen rather than in
            // the sheet: the sheet has already closed by the time an upload can fail. The old picture
            // is back before this appears, which is why it says what happened rather than asking for
            // anything.
            .alert(profile.photoError != nil ? "Photo wasn't changed" : "Profile wasn't saved",
                   isPresented: Binding(get: { profile.photoError != nil || profile.profileSaveError != nil },
                                        set: { if !$0 { profile.photoError = nil; profile.profileSaveError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(profile.photoError ?? profile.profileSaveError ?? "") }
    }

    // Centered profile header (mockup style): big avatar, name, @handle. Tap to edit.
    private var profileHeader: some View {
        VStack(spacing: 8) {
            // 120, up from 96 on his 2026-08-08 report that it reads small. This is the first thing
            // on the screen and the only picture on it, and at 96 it was smaller than the app icon
            // in the tab bar below it. The reference app's own settings avatar is 100; the extra goes to the
            // same place his screenshot points, which is the gap between the circle and the name.
            AvatarView(name: profile.me?.name ?? "", photoUrl: profile.me?.photoUrl, size: 120,
                       // ⛔ ASK THE AVATAR WHAT IT ACTUALLY DREW — owner, 2026-09-23, with the empty
                       // circle ringed: "when I don't have any profile pics I still can click to
                       // open empty image".
                       //
                       // ⚠️ THIS CALL SITE IS THE ONE `AvatarView.onPhotoResolved` WAS WRITTEN FOR,
                       // and its own comment names this bug in the past tense: "a caller that
                       // trusted the string made the avatar openable into an empty circle". The tap
                       // below trusted `photoUrl` being non-empty, which is not the same question —
                       // a url whose file is gone, or has not loaded, is a non-empty string and a
                       // silhouette on screen. The viewer then opened on nothing.
                       onPhotoResolved: { meHasPhoto = $0 })
                // Fariin Plus animatedAvatar: my own video, where I see my own big picture.
                .overlay {
                    if let me = profile.me, let video = AvatarVideoIndex.shared.playable(me.id) {
                        AvatarVideoLayer(uid: me.id, video: video)
                            .frame(width: 120, height: 120)
                            .clipShape(Circle())
                            .allowsHitTesting(false)
                    }
                }
                // The morph's source rect, and the hidden-while-open swap, same as ContactInfoView's
                // hero: the viewer flies out of this circle and back into it.
                .background(GeometryReader { g in
                    Color.clear.onChange(of: g.frame(in: .global), initial: true) { _, f in avatarFrame = f }
                })
                .opacity(showPhoto ? 0 : 1)
                .contentShape(Circle())
                .onTapGesture {
                    // No picture is not a dead tap: it opens the editor, which is where you go to
                    // put one there. That half was already right and is unchanged.
                    if meHasPhoto {
                        // The viewer runs its own morph; only the bar buttons fade (see
                        // `chromeHiddenForPhoto`), matching the close.
                        showPhoto = true
                        withAnimation(.easeOut(duration: 0.28)) { chromeHiddenForPhoto = true }
                    } else { showEdit = true }
                }
            VStack(spacing: 8) {
                // ⚠️ THE BADGE WAS NEVER DRAWN ON MY OWN NAME (owner 2026-08-11: "iam not seeing
                // verify mark in my profile setting"). His account really is verified — active and
                // official in the data, read back live — and every screen that draws OTHER people
                // (the chat list, contact info, calls, groups, the announcement console) has carried
                // `VerifiedMark` all along. This screen and the story header simply never asked.
                //
                // Same component as everywhere else, deliberately: a screen that draws its own tick
                // is a screen that can disagree with the app about who is verified.
                HStack(spacing: 6) {
                    Text(profile.me?.name ?? "You")
                        .font(.title2.weight(.bold)).foregroundStyle(.primary)
                    if let uid = profile.me?.id {
                        VerifiedMark(uid: uid, size: 18, explains: true)
                        // My own Plus star (owner 2026-11-20: others saw it, I did not).
                        PlusBadge(uid: uid, size: 18, opensPage: true)
                    }
                }
                if let h = profile.me?.handle, !h.isEmpty {
                    Text("@\(h)").font(.body).foregroundStyle(.secondary)   // owner 2026-10-10: one size, as My Profile
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { showEdit = true }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 4)
    }

    /// One of the two Liquid Glass buttons under the name, each half the row.
    private func profileButton(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .contentShape(Capsule())
        }
        // ⛔ BORDERLESS, NOT PLAIN — owner 2026-10-15, a picture from an iOS 26 phone: a grey shape
        // behind both buttons "like a shadow". It was the LIST ROW's own highlight: a `.plain` button
        // in a List row lights the whole row (row-shaped, card-rounded) on press, and it stayed up
        // while the page the button opened was on screen. `.borderless` keeps each button's press
        // to itself and the row never highlights, as in the app's other two-button rows.
        //
        // ⛔ NO GLASS HERE — owner 2026-10-17, third report of the grey tray on iOS 26. The tray was the
        // glass's own soft SHADOW: iOS 26 Liquid Glass casts one, the two buttons' shadows merged, and
        // the List cell clipped them at its card-rounded edges, so it read as a grey card behind both
        // buttons. Neither the row move (0846b0bf) nor `.borderless` could touch it. A solid capsule
        // in the cards' own colour has no shadow; the press dims it instead.
        .buttonStyle(ProfileCapsuleButtonStyle())
    }
}

/// The pages Settings' own rows open, so a wide window can show one in the right-hand column
/// (`SettingsView.pageLink`).
enum SettingsWidePage: Hashable {
    case myProfile, subscriptions, account, tabs, devices, notifications, appearance, chats, chatBackup
    case stories, privacy, storage, announcements, verification, about, plus
    /// Fariin Plus profile visitors: opened from the eye button at the top left, not from a row.
    case visitors
}

/// Edit profile / Share profile: a solid capsule in the grouped cards' colour, dimmed while pressed.
/// A ButtonStyle (not a `.background` on the label) so the press is the button's own and the List
/// row never highlights.
private struct ProfileCapsuleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - My Profile

// Your own profile, shown the way other people see it (hero avatar, name, @handle, bio),
// with your own Stories section below. Edit lives in the top-right (opens EditProfileView).
struct MyProfileView: View {
    private var profile = ProfileStore.shared
    @State private var stories = StoriesRepository.shared
    @State private var showEdit = false
    @Environment(\.colorScheme) private var scheme

    private var dark: Bool { scheme == .dark }
    private var cardColor: Color { dark ? Color(hex: 0x1C1C1E) : Color(hex: 0xF2F2F7) }
    private var title: String {
        if let h = profile.me?.handle, !h.isEmpty { return "@\(h)" }
        return profile.me?.name ?? "My Profile"
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                hero
                // Tidied here too, and for the same reason as `ContactInfoView.gatedAbout`: my own
                // bio written before the rule is still stored with its blank lines until the day I
                // next press Save, and this page should not be waiting on that to look right.
                // Trimmed as well, so a bio that is nothing but blanks draws no card at all.
                if let raw = profile.me?.about {
                    let about = Limits.oneParagraph(raw, max: Limits.bioChars)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !about.isEmpty { bioCard(about) }
                }
                storiesSection
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { Button("Edit") { showEdit = true }.tint(.primary) }
        }
        .sheet(isPresented: $showEdit) { EditProfileView() }
        .task { await stories.load() }
        // (No story cover here any more. This screen ran `ownSwipeDismiss: true`, which handed the
        // close to the story library's own pan — a different gesture with different physics from
        // the one the chat list uses, on the same app. It opens through `StoryDoor` now.)
    }

    private var hero: some View {
        VStack(spacing: 6) {
            AvatarView(name: profile.me?.name ?? "", photoUrl: profile.me?.photoUrl, size: 96)
            Text(profile.me?.name ?? "You").font(.title.weight(.bold))
            if let h = profile.me?.handle, !h.isEmpty {
                Text("@\(h)").font(.body).foregroundStyle(.secondary)   // owner 2026-10-10: one size, as My Profile
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 8)
    }

    private func bioCard(_ about: String) -> some View {
        Text(about).font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(cardColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }

    @ViewBuilder private var storiesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("My Stories").font(.headline)
            if let mine = stories.mine, !mine.stories.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(mine.stories) { s in
                            AsyncImage(url: URL(string: s.previewUrl)) { p in
                                if let img = p.image { img.resizable().scaledToFill() }
                                else { Color.secondary.opacity(0.2) }
                            }
                            .frame(width: 92, height: 150)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            // The flight's source, at the radius this tile is actually drawn with —
                            // 16, not the row's 24, so the story lands on the shape that is there.
                            // Keyed per STORY: each tile is its own rectangle and the close has to
                            // fly back to the one that was tapped.
                            .modifier(MediaRectReporter(id: "mine-\(s.id)", scope: .storyRow,
                                                        cornerRadius: 16))
                            .contentShape(Rectangle())
                            .onTapGesture {
                                StoryDoor.open(mine, from: "mine-\(s.id)",
                                               onClosed: { Task { await stories.load(force: true) } })
                            }
                        }
                    }
                }
            } else {
                Text("You have no active stories.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
                    .background(cardColor, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Sub-pages

struct AccountSettingsView: View {
    var onSignOut: () -> Void
    init(onSignOut: @escaping () -> Void) { self.onSignOut = onSignOut }

    @Environment(\.dismiss) private var dismiss
    private var profile = ProfileStore.shared
    @State private var showDelete = false
    @State private var showSignOut = false
    @State private var working = false
    @State private var deleteError: String?
    @State private var exporting = false
    @State private var exportFile: ExportFile?
    @State private var exportError: String?
    // Sign-in methods (connect another door to this same account).
    @State private var connecting: AuthService.SignInMethod?
    @State private var connectError: String?
    @State private var connectedTick = 0        // bump to re-read providerData after a link
    @State private var disconnecting: AuthService.SignInMethod?   // → the verify-then-remove screen
    /// This account already has two-step on (the `twoStep.required` claim). Keeps the row reachable
    /// while `Flags.twoStepEnabled` is off, so it can be turned off again.
    @State private var hasTwoStep = false
    @State private var showConnectEmail = false
    /// Setting a FIRST password on the address the account already has. Distinct from
    /// `showConnectEmail`, which asks for an address as well — see `reallyConnect`.
    @State private var showSetPassword = false

    /// The address a password on this account would sign you in with, or nil when it cannot have one.
    ///
    /// ⚠️ `passwordAddress` IS THE PROVEN ONE and is nil for an account whose only address is
    /// Apple's private relay — a password there is real and unusable, because the sign-in screen
    /// asks for an address the person has never seen. That test lives in `AuthService`; this row
    /// just respects it, and hides rather than offering a screen that can only end badly.
    private var passwordRowAddress: String? {
        if let proven = AuthService.shared.passwordAddress { return proven }
        return AuthService.shared.hasTypableAddress ? Auth.auth().currentUser?.email : nil
    }

    var body: some View {
        List {
            // ⛔ HIS THREE CARDS — owner, 2026-09-16, written out row by row: Email address and
            // Password together, then the security pages, then the account's own data with Log out,
            // and "Delete account put inside the Right side button".
            //
            // No avatar header and no profile fields here (username/name/bio/photo all live in Edit
            // Profile, reached from the Settings header). Account is data + session actions only — a
            // settings page, not profile management (user direction 2026-07-22).

            Section {
                // Both of these change how you get INTO the account, which is why his card puts them
                // together and why each is a page rather than a row with a value: neither can be
                // shown here without printing the thing it protects.
                NavigationLink { ChangeEmailView() } label: { Text("Email address").newBadge("account.email") }

                // ⚠️ THE ROW IS THE SAME PAGE EITHER WAY. `PasswordView` decides its own shape from
                // `isFirstPassword` — no Current row and no Forgot for an account that has none — so
                // this is one destination and not two rows pretending to be different features, which
                // is the confusion his 2026-08-10 screenshot circled.
                if let address = passwordRowAddress {
                    NavigationLink {
                        PasswordView(address: address,
                                     isFirstPassword: !AuthService.shared.isConnected(.email)
                                        || AuthService.shared.passwordIsOnRelay)
                    } label: { Text("Password").newBadge("account.password") }
                }
            } header: {
                Text("Sign-in").textCase(nil)
            }

            Section {
                // ⛔ PASSKEYS IS HERE NOW — 2026-09-16. I left this row out and told him it was
                // blocked on the Apple entitlement. That was WRONG: Associated Domains is already
                // enabled on the App ID (it is what makes the `applinks:` entries work today), and
                // `webcredentials` is a second service under the same capability. Nothing had to be
                // switched on in the portal. The entitlement line and the association file's
                // `webcredentials` block are in place, and `passkeys.js` is the server.
                // ⛔ USERNAME FIRST, THEN PASSKEYS, THEN SECURITY NOTIFICATIONS — owner, 2026-09-25
                // night, his order. The page: the username, who can reach you by it, and the Chat Key.
                NavigationLink { MessagesPrivacyPage(usernameMode: true) } label: {
                    HStack {
                        Text("Username").newBadge("account.username")
                        Spacer()
                        // A bare "@" for an account with no username yet (bug hunt 2026-09-25).
                        Text(profile.me.map { $0.handle.isEmpty ? "Not set" : "@\($0.handle)" } ?? "")
                            .foregroundStyle(.secondary)
                    }
                }
                NavigationLink { PasskeysView() } label: { Text("Passkeys").newBadge("account.passkeys") }
                // Hidden while the feature is off (owner, 2026-09-25), except for an account that
                // already turned it on. See `Flags.twoStepEnabled`.
                if Flags.twoStepEnabled || hasTwoStep {
                    NavigationLink { TwoStepVerificationView() } label: { Text("Two-step verification").newBadge("account.twoStep") }
                }
                NavigationLink { SecurityNotificationsView() } label: { Text("Security notifications").newBadge("account.securityNotifications") }
            } header: {
                Text("Security").textCase(nil)
            } footer: {
                // ⛔ PASSKEYS IS NOT HERE YET AND IS NOT FAKED. His card asks for it, and it cannot
                // work until the app carries Apple's Associated Domains entitlement and fariin.com
                // serves an `apple-app-site-association` file — without both, the system refuses to
                // create or offer a passkey at all. A row that opened a page saying so would be a
                // dead end in his settings, so the row arrives with the capability. Told to him
                // plainly rather than quietly dropped.
                // It described two-step verification, which is hidden (Flags.twoStepEnabled).
                Text("Passkeys sign you in with Face ID. Security notifications email you about new sign-ins.")
            }

            // ⛔ SIGN-IN METHODS IS OFF THIS PAGE — owner, 2026-09-16: "make it like that", with his
            // three cards drawn out and no such card among them.
            //
            // ⚠️ `signInMethodsSection` STILL EXISTS AND STILL WORKS; only its placement here is
            // gone, which is one line to undo. It was the only door to connecting or disconnecting
            // Apple and Google, so removing it from this page removes that from the app until it is
            // put somewhere. He has been told; it is not a silent deletion.

            Section {
                Button { Task { await exportData() } } label: {
                    HStack {
                        Text("Your Account Data").foregroundStyle(.primary).newBadge("account.accountData")
                        Spacer()
                        if exporting { ProgressView() }
                    }
                }
                .disabled(exporting)
            } header: {
                Text("Account").textCase(nil)
            } footer: {
                // Under the row it describes (owner 2026-11-07: it sat under Log out instead).
                Text("Saves your profile, devices and privacy settings to a text file you can share or keep. Messages are not included.")
            }

            // Log out alone in its own group at the bottom, no footer, as big settings apps lay it out.
            Section {
                // ⚠️ SIGN OUT IS NOT DESTRUCTIVE AND MUST NOT BE PAINTED AS THOUGH IT WERE. It is
                // completely reversible — you sign back in and everything is there. Red is the app
                // promising something cannot be undone, and spending it on a routine action teaches
                // people to stop reading red, which is the last habit anyone should have around the
                // button that ends an account. It shares his third card with the data export because
                // that is where he put it; it does NOT share a colour with Delete.
                // ⛔ RED, ON HIS DRAWING, TWICE — 2026-09-16. I painted this plain on 2026-08-02
                // reasoning and argued for it again today: signing out is completely reversible, and
                // spending red on a routine action teaches people to stop reading red directly above
                // the button that ends an account. He has now drawn it red in two separate mock-ups
                // and said "make it like that". It is his app and his call; the reasoning is left
                // here rather than deleted, because it is still the argument if it ever comes up.
                Button(role: .destructive) { showSignOut = true } label: {
                    Text("Log out").newBadge("account.logOut")
                }
            }
        }
        .listStyle(.insetGrouped)
        // ⛔ DELETE LIVES IN THE "…" BUTTON NOW — his instruction. It was a red row at the bottom
        // of the page, one tap from everything else; behind the menu it takes a deliberate second
        // move, which is the right amount of friction for the only action here that cannot be undone.
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(role: .destructive) { showDelete = true } label: {
                        Label("Delete Account", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard !Flags.twoStepEnabled,
                  let r = try? await Auth.auth().currentUser?.getIDTokenResult(forcingRefresh: false),
                  let c = r.claims["twoStep"] as? [String: Any] else { return }
            hasTwoStep = (c["required"] as? Bool) == true
        }
        .sheet(isPresented: $showConnectEmail) {
            ConnectEmailView { email, password in
                try await AuthService.shared.connectEmail(email: email, password: password)
                connectedTick += 1
            }
        }
        // Adding a FIRST password to the address the account already has. The same screen the old
        // "Set a Password" row pushed, reached from the one place a password now lives.
        //
        // In its own NavigationStack because `PasswordView` sets a `navigationTitle`, and pushed from
        // a NavigationLink it inherited the settings stack's bar to draw it in. Presented bare in a
        // sheet there is no bar, so the screen would arrive untitled.
        //
        // `onDismiss` bumps the tick because the Sign-in Methods list reads the account's providers
        // directly, and nothing tells SwiftUI they changed while a sheet was up. Without it you would
        // set a password and the row would still say Connect until something else redrew the page.
        .sheet(isPresented: $showSetPassword, onDismiss: { connectedTick += 1 }) {
            NavigationStack {
                PasswordView(address: AuthService.shared.passwordAddress ?? "", isFirstPassword: true)
            }
        }
        .alert("Couldn't connect", isPresented: Binding(get: { connectError != nil },
                                                        set: { if !$0 { connectError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(connectError ?? "") }
        .disabled(working)
        // Sign-out is one-way and has network work behind it, so it gets the treatment every other
        // messenger gives it: the page stops answering and says why. Same idiom as
        // DisconnectSignInView, with the scrim and the word added because this one ends the session
        // and a bare spinner over a still-bright list does not read as "stop tapping".
        .overlay {
            // owner 2026-10-18: the big turning arc over a washed-out page (`BusyOverlay`), not the
            // small spinner in a card.
            if working { BusyOverlay(text: "Signing Out…") }
        }
        // The report holds personal details, so it is deleted the moment the sheet closes.
        .sheet(item: $exportFile, onDismiss: { DataExport.cleanup() }) { f in ActivityView(items: [f.url]) }
        .alert("Could not create the file", isPresented: Binding(
            get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
        // "Log out", not "Sign out" (owner 2026-10-19: the word Somali users know), as on the row.
        // A bottom sheet with the account's photo and name (owner 2026-11-07), not a centred alert.
        .sheet(isPresented: $showSignOut) {
            LogOutSheet(name: profile.me?.name ?? "",
                        handle: profile.me?.handle ?? "",
                        photoUrl: profile.me?.photoUrl,
                        unsent: SessionWipe.unsentSummary()) { deleteMessages in
                await signOutNow(deleteMessages: deleteMessages)
            }
        }
        // Deletion is a PAGE, not a one-tap alert: it names the account, spells out what's lost,
        // and re-verifies you first (an alert can't do the provider re-auth, and skipping it is
        // what used to leave accounts half-deleted).
        // owner 2026-11-07: a short sheet now. On success the root goes straight to the log in
        // screen; the sheet is put away without animation in the same moment, so neither it nor
        // any settings page slides past on the way out.
        .sheet(isPresented: $showDelete) {
            DeleteAccountView {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { showDelete = false }
                onSignOut()
            }
        }
        // Removing a login is a page, not an alert, for the same reason deleting the account is:
        // an alert cannot run a provider's re-authentication sheet, and skipping that step is what
        // would turn this feature into a bigger hole than the one it closes.
        .navigationDestination(item: $disconnecting) { method in
            DisconnectSignInView(method: method) { connectedTick += 1 }
        }
    }

    // Gather profile + all chats (decrypted) into a text file, then present the share sheet.
    // MARK: - Sign-in methods

    // Which logins open this account, and a way to add another. Linking keeps the SAME uid, so
    // every chat, key and story survives — and it's how a legacy anonymous session becomes a real
    // account (sign in with Apple/Google later on a new phone instead of losing everything).
    @ViewBuilder private var signInMethodsSection: some View {
        let _ = connectedTick   // re-reads providerData after a successful link
        Section {
            ForEach(AuthService.SignInMethod.allCases) { method in
                // A PASSWORD IS NOT OFFERED WHEN THERE IS NO ADDRESS TO TYPE IT AGAINST.
                //
                // Apple's Hide My Email leaves the account on an unguessable relay address, and a
                // password there is a credential that cannot be used at the sign-in screen. Offering
                // it would hand somebody a backup that fails on the day they need it. Connecting
                // Google gives the account a real address and the row appears by itself.
                //
                // Still shown when it is already SET, or an account that set one before this rule
                // would have no way to see it or take it off.
                if method != .email
                    || AuthService.shared.isConnected(.email)
                    || AuthService.shared.hasTypableAddress {
                    signInRow(method)
                }
            }
        } header: {
            Text("Sign-in Methods")
        } footer: {
            Text(AuthService.shared.isAnonymousSession
                 ? "You're signed in as a guest. Connect a login to keep this account on a new phone."
                 : "Add more than one so you can always get back in. Each opens this same account.")
        }
    }

    @ViewBuilder private func signInRow(_ method: AuthService.SignInMethod) -> some View {
        let identifier = AuthService.shared.connectedIdentifier(method)
        HStack(spacing: 12) {
            signInIcon(method)
                .frame(width: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(method.title).foregroundStyle(.primary)
                // THE ADDRESS BELONGS TO THE DOOR THAT IDENTIFIES AN ACCOUNT, and the password row
                // is not one. Its address is always the account's own, so printing it here repeated
                // the line above and made one account look like two. The other two rows keep it:
                // "Google · you@gmail.com" answers WHICH Google account opens this.
                if method != .email, let identifier, !identifier.isEmpty {
                    Text(identifier).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if connecting == method {
                ProgressView()
            } else if identifier != nil {
                // CONNECTED. This used to be a checkmark and nothing else, on the reasoning that
                // Firebase needs at least one method and unlinking the last one would lock the
                // account out. That reasoning was wrong: the answer to "removing the last one is
                // dangerous" is to refuse the LAST one, not to refuse all of them. Leaving it out
                // meant somebody who attached their own Google to your account could never be
                // removed by anybody.
                //
                // So: Remove appears only when another door is connected, and it goes through a
                // verification screen. The checkmark stays when this is the only way in, because
                // then there is genuinely nothing to offer.
                // ⚠️ NOT a count. Removing this must leave a door the person can actually open —
                // an Apple-with-Hide-My-Email account that also set a password has two methods and
                // only one of them can be used. See AuthService.removalLeavesAWayIn.
                if AuthService.shared.removalLeavesAWayIn(method) {
                    // The other half of the takeover, gated for the same reason. The removal screen
                    // already re-verifies with a provider, and that step is exactly what the attack
                    // walks through: the credential it accepts can be one added a minute earlier on
                    // the same unlocked phone. The device lock is the part that cannot be
                    // manufactured on the spot.
                    Button("Remove") {
                        Task {
                            switch await DeviceLock.prove(reason: "Remove a way to sign in to Fariin") {
                            case .refused:
                                connectError = "Not verified. Unlock with Face ID, Touch ID or your passcode to remove a way in."
                            case .noLock:
                                connectError = DeviceLock.noLockAdvice
                            case .proved:
                                connectError = nil
                                disconnecting = method
                            }
                        }
                    }
                        .font(.subheadline.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.red)
                } else {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else {
                connectButton(method)
            }
        }
    }

    @ViewBuilder private func connectButton(_ method: AuthService.SignInMethod) -> some View {
        Button("Connect") { startConnect(method) }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(Color.fariinAction)
            .disabled(connecting != nil)
            // Apple must be triggered by its own button to get the authorization sheet; it's
            // overlaid transparently so the row still reads as a plain "Connect".
            .overlay {
                if method == .apple {
                    SignInWithAppleButton(.continue) { request in
                        AuthService.shared.prepareAppleRequest(request)
                    } onCompletion: { result in
                        switch result {
                        case .success(let auth):
                            // GATED HERE, NOT BEFORE, and the order is forced rather than chosen.
                            // Apple's sheet only appears if its own button receives the tap
                            // directly, so there is nowhere earlier to stand. The sheet therefore
                            // runs first and the device lock second, which looks back to front and
                            // is not: nothing is linked until both have passed, and the link is the
                            // only thing that matters. Same takeover as startConnect, same defence.
                            connecting = .apple
                            Task {
                                switch await DeviceLock.prove(reason: "Add a way to sign in to Fariin") {
                                case .refused:
                                    connectError = "Not verified. Unlock with Face ID, Touch ID or your passcode to add a way in."
                                    connecting = nil
                                    return
                                case .noLock:
                                    connectError = DeviceLock.noLockAdvice
                                    connecting = nil
                                    return
                                case .proved:
                                    break
                                }
                                do { try await AuthService.shared.connectApple(authorization: auth); connectedTick += 1 }
                                catch { connectError = AuthService.plainMessage(error) }
                                connecting = nil
                            }
                        case .failure:
                            break   // cancelled the sheet — not an error worth showing
                        }
                    }
                    .blendMode(.destinationOver)   // invisible, still tappable
                }
            }
    }

    @ViewBuilder private func signInIcon(_ method: AuthService.SignInMethod) -> some View {
        switch method {
        case .apple:  Image(systemName: "apple.logo").font(.system(size: 19)).foregroundStyle(.primary)
        case .google: GoogleGIcon(size: 20)   // the real multi-colour mark, not a letter G
        case .email:  Image(systemName: "envelope.fill").font(.system(size: 16)).foregroundStyle(.primary)
        }
    }

    /// ⚠️ THE DEVICE LOCK GATE HERE IS A FIX FOR A CONFIRMED ACCOUNT TAKEOVER. Do not remove it,
    /// and do not "simplify" it away because connecting a login feels harmless.
    ///
    /// The attack, sixty seconds with an unlocked phone, no jailbreak, stock build:
    ///   1. Settings › Sign-in Methods › Email › Connect. This used to open the sheet with nothing
    ///      asked. Type any address and any password. Firebase links it and MOVES `user.email` to
    ///      the attacker's address.
    ///   2. Tap Remove on the victim's Google. That screen asks you to prove yourself with "any of
    ///      your sign-in methods" — and `reauthEmail` builds its credential from
    ///      `currentUser.email`, which is now the attacker's. So they prove themselves with the
    ///      password they set twenty seconds earlier.
    ///   3. The account now has exactly one door and they hold the key. The victim's own Forgot
    ///      Password finds nothing, because their address is no longer on the account.
    ///
    /// AuthService's own comment claimed the reauth requirement closed this. It did not: a
    /// credential added a moment ago is still an accepted proof of ownership, so step 2 proves
    /// itself with step 1.
    ///
    /// The removal alert does not save them either. It is addressed from post-change state, and by
    /// then the victim's address is off the account, so the "a login was removed" mail goes to the
    /// attacker.
    ///
    /// An emailed code cannot fix this — the attacker chooses the address, and the victim's inbox is
    /// on the phone in their hand anyway. Only the device lock stops somebody standing there,
    /// because their face is not yours. See DeviceLock for the two-attacker reasoning in full.
    private func startConnect(_ method: AuthService.SignInMethod) {
        Task {
            switch await DeviceLock.prove(reason: "Add a way to sign in to Fariin") {
            case .refused:
                connectError = "Not verified. Unlock with Face ID, Touch ID or your passcode to add a way in."
                return
            case .noLock:
                connectError = DeviceLock.noLockAdvice
                return
            case .proved:
                break
            }
            await MainActor.run { connectError = nil; reallyConnect(method) }
        }
    }

    private func reallyConnect(_ method: AuthService.SignInMethod) {
        switch method {
        case .apple:
            break                       // handled by the overlaid SignInWithAppleButton
        case .email:
            // ⚠️ ONLY ASK FOR AN ADDRESS WHEN WE DO NOT ALREADY HAVE ONE.
            //
            // His 2026-08-10 screenshot circled "Set a Password" and the Password row together and
            // asked why they are the same thing. They were not even the same thing, which was worse:
            // this Connect opened `ConnectEmailView`, which asks for an email AND a password, on an
            // account whose address was already sitting two rows above it under Google. It asked him
            // to type an address the app had.
            //
            // An account with a typable address needs a PASSWORD, not an identity — that is the whole
            // point of the rename from "Email" to "Password". Only an account with no usable address
            // has to supply one.
            if AuthService.shared.passwordAddress != nil, AuthService.shared.hasTypableAddress {
                showSetPassword = true
            } else {
                showConnectEmail = true     // no address on file: needs an email + password to link
            }
        case .google:
            connecting = .google
            Task {
                do { try await AuthService.shared.connectGoogle(); connectedTick += 1 }
                catch { connectError = AuthService.plainMessage(error) }
                connecting = nil
            }
        }
    }

    /// The account report (2026-09-25). Details in `DataExport`: no message content, a failure is
    /// shown rather than written as an empty section, and the file is deleted when the sheet closes.
    private func exportData() async {
        exporting = true
        defer { exporting = false }
        do {
            exportFile = ExportFile(url: try await DataExport.accountReport())
        } catch {
            exportError = error.localizedDescription
        }
    }

    /// Logs out THIS account only (the same steps the old alert ran).
    ///
    /// `working` is set before the first await so the page under the sheet locks at once. The two
    /// cleanups are network writes: on a weak connection they took seconds, and the page sat there fully
    /// live, so Log out could be tapped again and Delete Account was reachable mid sign-out.
    ///
    /// No `dismiss()` at the end: popping this page first showed Settings for a moment before the
    /// root swapped to the login screen (owner 2026-11-07). The root's route replaces the whole tab
    /// shell, page and sheet included, so the next thing on screen is the login / account picker.
    private func signOutNow(deleteMessages: Bool) async {
        LiveLocationSharer.shared.stop(cid: nil)   // live location ends everywhere (2026-11-13)
        working = true
        await SessionWipe.cleanUpBeforeSignOut()
        // Captured before signOut clears it: whose received media stays on this phone for their
        // return (it is the only copy, see `SessionWipe.claimKeptMedia`).
        let leaving = Auth.auth().currentUser?.uid
        try? Auth.auth().signOut()
        SessionWipe.wipeAccountData(keepingMediaFor: leaving)   // this account's on-device state must not leak into the next sign-up
        // ⛔ The phone's message database stays for the account's return (owner 2026-11-12, phase 1),
        // unless the sheet's "Delete messages from this phone" was switched on.
        if deleteMessages, let leaving { LocalMessageDB.shared.wipe(uid: leaving) }
        onSignOut()
    }
}

/// The log-out confirmation: a bottom sheet as tall as its content, with the account's photo and
/// name on top so it is clear which account is leaving this phone.
private struct LogOutSheet: View {
    let name: String
    let handle: String
    let photoUrl: String?
    /// Queued messages and drafts on this phone that the log-out wipes, if any.
    let unsent: String?
    /// Runs the log-out; true = the phone's message database goes too.
    let onConfirm: (Bool) async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var signingOut = false
    /// "Delete messages from this phone" (owner 2026-11-12): off, the history waits for the return.
    @State private var deleteMessages = false
    /// The switch above is hidden (owner 2026-11-14). See the note where it is drawn.
    static let showDeleteSwitch = false
    /// First value is a close estimate so the sheet does not open at one height and move.
    @State private var contentHeight: CGFloat = 400

    private var title: String { handle.isEmpty ? "Log out?" : "Log out of @\(handle)?" }

    var body: some View {
        VStack(spacing: 0) {
            AvatarView(name: name, photoUrl: photoUrl, size: 56)
                .clipShape(Circle())
                .padding(.top, 28)

            if !name.isEmpty {
                Text(name)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.top, 8)
            }

            Text(title)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
                .padding(.top, 14)

            Text("You can log back in any time.")
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 6)

            // Queued messages and drafts are wiped with the account: say so before the tap.
            if let unsent {
                Text("\(unsent) on this phone will be lost.")
                    .font(.footnote).foregroundStyle(.red)
                    .multilineTextAlignment(.center)
                    .padding(.top, 6)
            }

            // ⛔ PHASE 1 (owner 2026-11-12): messages live on the phone and stay after a log-out;
            // the switch below takes them off it as part of this log-out.
            Text("Your messages stay on this phone after you log out.")
                .font(.footnote).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.top, 10)

            // HIDDEN, not deleted (owner 2026-11-14 "remove that"): deleteMessages stays false, so a
            // log-out always keeps the history. Flip `showDeleteSwitch` to bring it back.
            if Self.showDeleteSwitch {
                Toggle("Delete messages from this phone", isOn: $deleteMessages)
                    .font(.subheadline)
                    .tint(.red)
                    .disabled(signingOut)
                    .padding(.top, 14)
            }

            Button {
                guard !signingOut else { return }
                signingOut = true
                // ⛔ THE SHEET GOES FIRST (owner 2026-11-09): tapping Log Out closes this sheet, and
                // only then does the logging-out screen take over, instead of a spinner in the sheet
                // with the next screen loading underneath it.
                dismiss()
                Task {
                    try? await Task.sleep(nanoseconds: 350_000_000)   // the sheet's slide down
                    await onConfirm(deleteMessages)
                }
            } label: {
                ZStack {
                    Text("Log Out").opacity(signingOut ? 0 : 1)
                    if signingOut { ProgressView().tint(.white) }
                }
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                // ⛔ APPLE'S LARGE BUTTON IN RED LIQUID GLASS (owner 2026-11-08, his mockup): a
                // 50pt capsule, full width, not a flat 14pt-corner slab.
                .frame(maxWidth: .infinity).frame(height: 50)
                .liquidGlass(Capsule(), interactive: true, tint: .red)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(signingOut)
            .padding(.top, 24)
            // No Cancel under it (owner 2026-11-08): the X at the top and the grabber close it.
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 16)
        // ⛔ AN X AT THE TOP RIGHT (owner 2026-11-08, his mockup), glass, like the app's other X.
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 44, height: 44)
                    .liquidGlass(Circle(), interactive: true)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(signingOut)
            .accessibilityLabel("Close")
            .padding(.top, 16).padding(.trailing, 16)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .frame(maxHeight: .infinity, alignment: .top)
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(signingOut)
    }
}

// Wraps a file URL so it can drive a .sheet(item:).
struct ExportFile: Identifiable { let id = UUID(); let url: URL }

// Native share sheet.
struct ActivityView: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}

// Appearance root (user's reference): live preview, quick chat-theme cards, and four
// doors — Chat Wallpaper / Chat Color / App Icon / Night Mode — each its own page
// (AppearancePages.swift). Theme cards and the doors apply to ALL chats.
// The pill lives behind the entire row. Its position and width can interpolate even
// when the old and new labels belong to different buttons in a List cell.
private struct StyleLabelBounds: PreferenceKey {
    static let defaultValue: [MessageStyle: Anchor<CGRect>] = [:]
    static func reduce(value: inout [MessageStyle: Anchor<CGRect>], nextValue: () -> [MessageStyle: Anchor<CGRect>]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct MessageStylePicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selected: MessageStyle
    let choose: (MessageStyle) -> Void

    private static let styles: [MessageStyle] = [.auto, .plain, .bubbles]
    private static let motion = Animation.spring(duration: 0.32, bounce: 0.08)
    private static let gap: CGFloat = 12
    private static let pictureHeight: CGFloat = 96

    // The preview's reveal begins above the selected card, including in RTL.
    static func indicatorFrame(for style: MessageStyle, width: CGFloat, rtl: Bool) -> CGRect {
        let count = styles.count
        let position = styles.firstIndex(of: style) ?? 0
        let index = rtl ? count - 1 - position : position
        let side = max(0, (width - gap * CGFloat(count - 1)) / CGFloat(count))
        return CGRect(x: CGFloat(index) * (side + gap), y: 0, width: side, height: pictureHeight)
    }

    var body: some View {
        HStack(alignment: .top, spacing: Self.gap) {
            ForEach(Self.styles, id: \.self) { style in
                let on = style == selected
                Button { if !on { choose(style) } } label: {
                    VStack(spacing: 8) {
                        picture(style, selected: on)
                            .frame(height: Self.pictureHeight)
                            .frame(minWidth: 0, maxWidth: .infinity)
                            .background(Color(.systemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(on ? Color.fariinAction : Color(.separator), lineWidth: on ? 2 : 1))
                            .scaleEffect(on ? 1.035 : 0.975)
                            .animation(reduceMotion ? nil : Self.motion, value: on)
                        Text(style.label)
                            .font(.subheadline.weight(on ? .semibold : .regular))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(on ? Color.onFariinAction : Color.primary)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .anchorPreference(key: StyleLabelBounds.self, value: .bounds) { [style: $0] }
                            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: on)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(style.label)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .backgroundPreferenceValue(StyleLabelBounds.self) { bounds in
            GeometryReader { proxy in
                if let anchor = bounds[selected] {
                    let rect = proxy[anchor]
                    Capsule().fill(Color.fariinAction)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .animation(reduceMotion ? nil : Self.motion, value: selected)
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .padding(16)
    }

    @ViewBuilder private func picture(_ style: MessageStyle, selected: Bool) -> some View {
        switch style {
        case .plain: plainLines(selected)
        case .bubbles: bubbleShapes(selected)
        case .auto:
            // Half of each, cut down the middle.
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    bubbleShapes(selected).frame(width: g.size.width, height: g.size.height)
                    plainLines(selected)
                        .frame(width: g.size.width, height: g.size.height)
                        .background(Color(.systemBackground))
                        .mask(alignment: .leading) { Rectangle().frame(width: g.size.width / 2) }
                    Rectangle().fill(Color(.separator)).frame(width: 1).offset(x: g.size.width / 2)
                }
            }
        }
    }

    private func plainLines(_ selected: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            plainRow(.orange, 34, 52)
                .modifier(StyleSampleMotion(selected: selected, index: 0))
            plainRow(.purple, 26, 44)
                .modifier(StyleSampleMotion(selected: selected, index: 1))
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func plainRow(_ tint: Color, _ name: CGFloat, _ words: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Circle().fill(tint.opacity(0.8)).frame(width: 14, height: 14)
            VStack(alignment: .leading, spacing: 4) {
                Capsule().fill(tint.opacity(0.8)).frame(width: name, height: 5)
                Capsule().fill(Color(.systemGray3)).frame(width: words, height: 5)
                Capsule().fill(Color(.systemGray3)).frame(width: words * 0.7, height: 5)
            }
        }
    }

    private func bubbleShapes(_ selected: Bool) -> some View {
        VStack(spacing: 7) {
            bubble(Color(.systemGray5), 50, .leading)
                .modifier(StyleSampleMotion(selected: selected, index: 0))
            bubble(Color.fariinAction, 44, .trailing)
                .modifier(StyleSampleMotion(selected: selected, index: 1))
            bubble(Color(.systemGray5), 36, .leading)
                .modifier(StyleSampleMotion(selected: selected, index: 2))
        }
        .padding(10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func bubble(_ fill: Color, _ width: CGFloat, _ side: Alignment) -> some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous).fill(fill)
            .frame(width: width, height: 18)
            .frame(maxWidth: .infinity, alignment: side)
    }
}

private struct StyleSampleMotion: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let selected: Bool
    let index: Int

    func body(content: Content) -> some View {
        content
            .opacity(selected ? 1 : 0.55)
            .scaleEffect(x: selected ? 1 : 0.88, y: 1, anchor: .leading)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2)
                .delay(selected ? 0.08 + Double(index) * 0.055 : 0), value: selected)
    }
}

// Measured from the Appearance recording. The sweep starts just below the preview.
// Its soft edge must travel beyond the farthest corner before the mask is removed.
struct StyleSweep {
    // On a quick reversal, retrace the existing circle. Swapping its origin or
    // inverting the mask halfway through would flash the opposite half of the page.
    struct Run {
        let id = UUID()
        let origin: MessageStyle
        let revealsPlain: Bool
        let targetPlain: Bool

        init(style: MessageStyle, plain: Bool, continuing previous: Run?) {
            origin = previous?.origin ?? style
            revealsPlain = previous?.revealsPlain ?? plain
            targetPlain = plain
        }
    }

    let center: UnitPoint
    let feather: CGFloat
    let distance: CGFloat

    init(size: CGSize, card: CGRect) {
        let x = min(max(card.midX, 0), size.width)
        center = UnitPoint(x: x / max(1, size.width), y: 1.12)
        feather = min(64, size.width * 0.15)
        distance = hypot(max(x, size.width - x), size.height * 1.12) + feather
    }

    func radii(at progress: CGFloat) -> (inner: CGFloat, outer: CGFloat) {
        let outer = max(0.01, min(1, progress) * distance)
        return (max(0, outer - feather), outer)
    }
}

// All the visible theme cards use the strip's coordinates, so the same soft edge
// crosses the row even when the carousel is scrolled to the middle.
private struct StyleWallpaperReveal: ViewModifier, Animatable {
    @Environment(\.layoutDirection) private var direction
    let run: StyleSweep.Run?
    var bubbleAmount: CGFloat
    var inStrip = false

    var animatableData: CGFloat {
        get { bubbleAmount }
        set { bubbleAmount = newValue }
    }

    func body(content: Content) -> some View {
        if bubbleAmount > 0 {
            content.mask {
                if let run, bubbleAmount < 1 {
                    GeometryReader { proxy in
                        let local = CGRect(origin: .zero, size: proxy.size)
                        let bounds = inStrip ? (proxy.bounds(of: .scrollView(axis: .horizontal)) ?? local) : local
                        let card = MessageStylePicker.indicatorFrame(for: run.origin,
                            width: max(0, bounds.width - 32), rtl: direction == .rightToLeft)
                        let sweep = StyleSweep(size: bounds.size, card: card.offsetBy(dx: 16, dy: 0))
                        let r = sweep.radii(at: run.revealsPlain ? 1 - bubbleAmount : bubbleAmount)
                        RadialGradient(colors: run.revealsPlain ? [.clear, .black] : [.black, .clear],
                                       center: sweep.center, startRadius: r.inner, endRadius: r.outer)
                            .frame(width: bounds.width, height: bounds.height)
                            .position(x: bounds.midX, y: bounds.midY)
                    }
                    .environment(\.layoutDirection, .leftToRight)
                } else {
                    Rectangle()
                }
            }
            .transition(.identity)
        }
    }
}

// Keep the messages separate from the sweep so the edge never cuts a word in half.
// Both samples size the same List row.
private struct MessageStylePreview<Plain: View, Bubbles: View>: View, Animatable {
    @Environment(\.layoutDirection) private var direction
    let isPlain: Bool
    var bubbleAmount: CGFloat
    let plain: Plain
    let bubbles: Bubbles

    var animatableData: CGFloat {
        get { bubbleAmount }
        set { bubbleAmount = newValue }
    }

    var body: some View {
        let fraction = min(1, max(0, (bubbleAmount - 0.20) / 0.65))
        let sign: CGFloat = direction == .rightToLeft ? -1 : 1
        ZStack {
            plain
                .opacity(1 - Double(fraction))
                .offset(x: -sign * 12 * fraction)
                .accessibilityHidden(!isPlain)
            bubbles
                .opacity(Double(fraction))
                .offset(x: sign * 12 * (1 - fraction))
                .accessibilityHidden(isPlain)
        }
        .clipped()
    }
}

struct AppearanceSettingsView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceStyleMotion
    @State private var displayedPlain: Bool?
    @State private var activeSweep: StyleSweep.Run?

    @AppStorage("appearance") private var appearanceRaw = AppAppearance.system.rawValue
    @AppStorage(BubbleStyles.key) private var bubbleStyleId = ""   // the row's label follows a Save
    @Environment(\.colorScheme) private var scheme
    private var dark: Bool { scheme == .dark }
    private var wallStore: WallpaperStore { .shared }
    private var colorStore: ChatColorStore { .shared }

    private var defaultWallpaper: ChatWallpaper {
        ChatWallpaper(stored: UserDefaults.standard.string(forKey: WallpaperStore.defaultKey))
    }
    /// What a chat with no colour of its own draws: the Settings colour, else Auto's (the Settings
    /// wallpaper's paired colour). nil = the default blue. 2026-09-27, see `ChatColorStore.autoColor`.
    private var defaultColor: ChatColorSpec? { colorStore.globalColor }

    var body: some View {
        let _ = wallStore.version
        let _ = colorStore.version
        // ⛔ A REAL INSET-GROUPED LIST, LIKE EVERY OTHER SETTINGS PAGE — owner, 2026-09-25: "the
        // appearance cards look a different size from my other cards; use Apple's size, spacing and
        // padding". It was a hand-built ScrollView of rounded stacks (16pt margins, 24pt corners,
        // 14pt gaps, 14pt row padding), so it could never match the system list the rest of
        // Settings uses. The preview and the theme strip stay as they were, inside the first card.
        List {
            Section {
                VStack(spacing: 0) {
                    MessageStylePreview(isPlain: previewPlain, bubbleAmount: previewBubbleAmount,
                                        plain: plainPreview, bubbles: preview)
                        .background {
                            PreviewWallpaper(wallpaper: defaultWallpaper, dark: dark)
                                .modifier(StyleWallpaperReveal(run: activeSweep, bubbleAmount: previewBubbleAmount))
                        }
                        .background(Color(hex: PlainMetrics.page(dark: dark)))
                        .onChange(of: previewPlain, initial: true) { _, plain in
                            updatePreview(plain: plain)
                        }
                    themeCards
                }
                .listRowInsets(EdgeInsets())
            } header: {
                Text("Chat Theme")
            }

            // Message Style (owner 2026-12-25): read through the store, so a tap redraws this page
            // and every open chat at once.
            Section {
                MessageStylePicker(selected: wallStore.messageStyle, choose: wallStore.setMessageStyle)
                    .listRowInsets(EdgeInsets())
            } header: {
                Text("Message Style")
            } footer: {
                Text(wallStore.messageStyle.note)
                    .contentTransition(reduceStyleMotion ? .identity : .opacity)
                    .animation(reduceStyleMotion ? nil : .easeInOut(duration: 0.2), value: wallStore.messageStyle)
            }

            Section {
                doorRow("Chat Wallpaper", badge: "appearance.chatWallpaper") { ChatWallpaperPage() }
                // No Bubble Color row (owner 2026-11-07): colours live in Bubble Styles and the wallpaper sheet.
                if BubbleStyles.shown {
                    doorRow("Bubble Styles", badge: "appearance.bubbleStyles",
                            accessory: AnyView(Text(BubbleStyles.find(bubbleStyleId)?.name ?? "Default")
                                .foregroundStyle(.secondary))) { BubbleStylesPage() }
                }
                // Fariin Plus bubble styles (owner 2026-11-19): only while Plus is visible for this
                // account and the feature is not "off"; everyone else never sees the row.
                if PlusStore.shared.visible, PlusStore.shared.state("bubbleStyles") != .off {
                    NavigationLink { PlusBubbleStylePage() } label: {
                        HStack(spacing: 6) {
                            Text("Plus Bubble Style").foregroundStyle(.primary)
                            PlusBadgeImage(size: 15)
                            Spacer()
                            Text(PlusBubbles.name(PlusBubbleStore.shared.mine?.active == true ? PlusBubbleStore.shared.mine?.style : nil))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                doorRow("App Icon", badge: "appearance.appIcon") { AppIconPage() }
                doorRow("Quick Reaction", badge: "appearance.quickReaction", accessory: AnyView(Text(QuickReaction.current))) { QuickReactionPage() }
            }

            Section {
                doorRow("Night Mode", badge: "appearance.nightMode",
                        accessory: AnyView(Text(AppAppearance(rawValue: appearanceRaw)?.label ?? "System")
                            .foregroundStyle(.secondary))) { NightModePage() }
            }

        }
        .listStyle(.insetGrouped)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .preferredColorScheme(AppAppearance(rawValue: appearanceRaw)?.colorScheme ?? nil)
    }

    private var previewBubbleAmount: CGFloat { (displayedPlain ?? previewPlain) ? 0 : 1 }

    private var previewPlain: Bool {
        let style = wallStore.messageStyle
        return style == .plain || (style == .auto && defaultWallpaper == .none)
    }

    // Run in the preview cell after the List has processed the store update. Letting
    // that update replace the sample directly used to skip its transition entirely.
    private func updatePreview(plain: Bool) {
        guard let current = displayedPlain, current != plain, !reduceStyleMotion else {
            displayedPlain = plain
            activeSweep = nil
            return
        }
        let run = StyleSweep.Run(style: wallStore.messageStyle, plain: plain, continuing: activeSweep)
        let delay = activeSweep == nil ? 0.12 : 0.0
        activeSweep = run
        withAnimation(.easeInOut(duration: 0.40).delay(delay), completionCriteria: .removed) {
            displayedPlain = run.targetPlain
        } completion: {
            if activeSweep?.id == run.id { activeSweep = nil }
        }
    }

    /// The same three lines as `preview`, as a plain chat draws them (2026-12-25).
    private var plainPreview: some View {
        let hex = defaultColor?.colors.first ?? (dark ? 0x0A84FF : 0x007AFF)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Today").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity)
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(Color.orange.gradient)
                    .frame(width: PlainMetrics.avatarSize, height: PlainMetrics.avatarSize)
                    .overlay { Text("A").font(.system(size: 15, weight: .semibold)).foregroundStyle(.white) }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("Amina").font(.system(size: 14, weight: .semibold)).foregroundStyle(.orange)
                        Text("9:41").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                    Text("Here's a preview of the chat color.").font(.system(size: 14))
                }
            }
            HStack {
                Spacer(minLength: 36)
                Text("The color is visible to only you.")
                    .font(.system(size: 14))
                    .padding(.horizontal, 13).padding(.vertical, 8)
                    .background(Color(hex: SoftTint.fill(hex, dark: dark)),
                                in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
    }

    // Live preview drawn on the CURRENT all-chats wallpaper with the CURRENT bubble color.
    private var preview: some View {
        VStack(spacing: 8) {
            Text("Today").font(.caption2.weight(.semibold))
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
            HStack { previewBubble("Here's a preview of the chat color.", mine: false); Spacer(minLength: 36) }
            HStack { Spacer(minLength: 36); previewBubble("The color is visible to only you.", mine: true) }
        }
        .padding(16)
        .frame(maxWidth: .infinity)
    }

    // Keep image decoding and animated wallpaper setup out of the settled Plain preview.
    private struct PreviewWallpaper: View {
        let wallpaper: ChatWallpaper
        let dark: Bool

        var body: some View {
            switch wallpaper {
            case .none:
                Color(.secondarySystemGroupedBackground)
            case .gradient(let id):
                if let g = ChatWallpapers.gradient(id) {
                    GradientWallpaperView(g: g, dark: dark)
                } else { Color(.secondarySystemGroupedBackground) }
            case .photo(let id):
                if let img = WallpaperStore.shared.libraryImage(id) {
                    Color.clear.overlay { Image(uiImage: img).resizable().scaledToFill() }.clipped()
                } else { Color(.secondarySystemGroupedBackground) }
            case .color(let hex):
                Color(hex: hex)
            case .animated(let id):
                if let a = AnimatedWallpapers.find(id) {
                    AnimatedWallpaperView(wallpaper: a, dark: dark, preview: true)
                } else { Color(.secondarySystemGroupedBackground) }
            case .preset(let id):
                if let g = WallpaperPreset(id: id).theme {
                    GradientWallpaperView(g: g, dark: dark)
                } else { Color(.secondarySystemGroupedBackground) }
            }
        }
    }

    private func previewBubble(_ text: String, mine: Bool) -> some View {
        Text(text)
            .font(.system(size: 14))
            .foregroundStyle(mine ? Color.white : Color.primary)
            .padding(.horizontal, 13).padding(.vertical, 8)
            .background(mine ? (defaultColor.map { AnyShapeStyle($0.fill) } ?? AnyShapeStyle(Theme.defaultBubble(dark)))
                             : AnyShapeStyle(Color(.systemGray5)),
                        in: RoundedRectangle(cornerRadius: 17, style: .continuous))
    }

    // Quick theme cards. A THEME = wallpaper + paired bubble colour (user request): one tap
    // applies BOTH to all chats, and the card previews both so what you see is what you get.
    private var themeCards: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(ChatWallpapers.listed) { g in
                    let themeColor = g.autoColor   // the reference's pairing (see `WallpaperGradient.paired`)
                    // Selected only when BOTH halves of the theme are the active ones: this wallpaper,
                    // and its colour showing (Auto, or the same colour chosen outright).
                    let isSel = defaultWallpaper == .gradient(g.id)
                        && defaultColor?.stored == themeColor.stored
                    Button {
                        // ⛔ THE WALLPAPER, AND THE COLOUR ON AUTO — owner, 2026-09-27, the reference's
                        // Auto system. The card still shows its paired colour, because Auto on this
                        // wallpaper IS that colour; storing it as a fixed pick instead would stop it
                        // following the next wallpaper change.
                        wallStore.applyToAllChats(.gradient(g.id), clearingChatPicks: true)
                        colorStore.applyToAllChats(nil)
                    } label: {
                        VStack(spacing: 6) {
                            Capsule().fill(.white.opacity(0.9)).frame(width: 44, height: 12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Capsule().fill(themeColor.fill).frame(width: 44, height: 12)   // a pairing may be a gradient
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .padding(10)
                        // 150 tall (was 118) — owner, 2026-09-27: "these wallpaper preview cards look
                        // small in height". A phone-shaped card reads as a wallpaper, not a swatch.
                        .frame(width: 92, height: 150)
                        .background {
                            GradientWallpaperView(g: g, dark: dark)
                                .modifier(StyleWallpaperReveal(run: activeSweep, bubbleAmount: previewBubbleAmount,
                                                               inStrip: true))
                        }
                        .background(themeColor.solid.opacity(0.14))
                        .background(Color(hex: PlainMetrics.page(dark: dark)))
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(isSel ? Color.fariinAction : .clear, lineWidth: 2.5)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    // CAROUSEL, WITH APPLE'S OWN API. The row was flat: every card the same size
                    // right up to the edge, so it read as a list that happens to scroll sideways
                    // rather than something you turn through. `scrollTransition` hands each card
                    // its position in the container as a number running -1 (leading edge) → 0
                    // (settled in view) → 1 (trailing edge), and the card scales, fades and tilts
                    // off that. No package: this has been in SwiftUI since iOS 17 and we ship 26.
                    .scrollTransition(axis: .horizontal) { content, phase in
                        content
                            .scaleEffect(1 - abs(phase.value) * 0.14)
                            .opacity(1 - abs(phase.value) * 0.45)
                            // Around Y, so a card on its way out turns its face away and the ones
                            // in the middle face you square. Negative because `phase.value` is
                            // already negative on the leading side, and the tilt has to follow the
                            // direction of travel or the whole row looks bent the wrong way.
                            .rotation3DEffect(.degrees(phase.value * -14), axis: (x: 0, y: 1, z: 0))
                    }
                }
            }
            .scrollTargetLayout()
        }
        // Come to rest ON a card, never between two. Without this the scroll stops wherever the
        // finger left it and the tilt settles at some random angle, which reads as broken rather
        // than as a carousel.
        .scrollTargetBehavior(.viewAligned)
        // `contentMargins`, not `.padding` on the HStack: padding inside a viewAligned scroll view
        // is measured as part of the first and last targets, so the row snaps 12pt off.
        .contentMargins(12, for: .scrollContent)
    }

    private var colorDot: some View {
        Circle()
            .fill(defaultColor.map { AnyShapeStyle($0.fill) } ?? AnyShapeStyle(Theme.defaultBubble(dark)))
            .frame(width: 22, height: 22)
    }

    private func doorRow<D: View>(_ title: String,
                                  badge: String? = nil,
                                  accessory: AnyView? = nil,
                                  @ViewBuilder destination: @escaping () -> D) -> some View {
        // A system row: its own height, insets and chevron, like every other Settings page.
        NavigationLink { destination() } label: {
            HStack(spacing: 12) {
                Text(title).foregroundStyle(.primary).newBadge(badge)
                Spacer()
                if let accessory { accessory }
            }
        }
    }
}

// Privacy & Security, the user's reference structure. Two-Step Verification and
// Passkeys are DELIBERATELY absent: they protect a login, and anonymous accounts have
// none — they arrive with account linking. Everything below is real today.
struct PrivacySettingsView: View {
    private var repo = ConversationsRepository.shared
    private var me: String { AuthService.shared.uid ?? "" }
    /// 2026-09-26 block rebuild: my account list, plus any chat still carrying an old, unmoved copy.
    private var blockedCount: Int {
        let list = BlockList.shared.entries
        let legacy = repo.conversations.filter {
            !$0.isGroup && $0.blockedBy[me] == true && list[$0.otherUid(me)] == nil
        }
        return list.count + legacy.count
    }
    @AppStorage("defaultDisappearSeconds") private var defaultDisappear = 0
    @AppStorage("priv.lastSeen") private var privLastSeen = "everyone"
    @AppStorage("priv.photo") private var privPhoto = "everyone"
    @AppStorage("priv.bio") private var privBio = "everyone"
    // Calls default to My Friends — see PrivacyPrefs.defaultAudience. The @AppStorage default
    // has to match it or this row shows "Everyone" while the gate behaves as "My Friends".
    @AppStorage("priv.calls") private var privCalls = "contacts"
    @AppStorage("priv.messages") private var privMessages = "everyone"
    @AppStorage("calls.alwaysRelay") private var alwaysRelayCalls = false     // 1:1 audit r2 G3, 2026-10-08
    @AppStorage("calls.showInRecents") private var showCallsInRecents = true  // 1:1 audit r2 G4, 2026-10-08
    @AppStorage("priv.groups") private var privGroups = "everyone"
    // Default "modern", and any value this build does not recognise falls back to modern too — the
    // new header is the app's layout, the circle is the opt-out.
    @AppStorage(ProfileLayoutStyle.storageKey) private var profileLayout = ProfileLayoutStyle.modern.rawValue
    // The adaptive profile background used to be a switch here (2026-08-08). It is not a setting any
    // more: a profile takes its colour from that person's photograph for everyone, always, and there
    // is no second design left to choose between (owner, 2026-08-19).
    @State private var showDefaultDisappear = false
    /// Read only, for the Stories row's trailing value — the same shared store the Stories page edits,
    /// so the row follows a change made over there without this page knowing anything about it.
    @State private var storyAudiences = StoryAudienceStore.shared

    private var profileLayoutStyle: ProfileLayoutStyle {
        ProfileLayoutStyle.resolved(profileLayout)
    }

    private func label(_ raw: String) -> String {
        (Audience(rawValue: raw) ?? .everyone).label
    }

    var body: some View {
        List {
            // ⛔ THE AUDIENCE CARD IS FIRST — owner, 2026-09-16, with the page drawn out: who can see
            // what comes above the three single-row cards, not under them. His order inside it is his
            // too, and it is not the order the rows were written in: Groups sits between Bio and
            // Messages, and Calls comes after Messages rather than before it.
            Section {
                // NO PHONE NUMBER ROW. Fariin does not use phone numbers — accounts are Apple/Google/
                // email and people are found by @handle — so a privacy control for who can see a
                // number nobody has was answering a question the app never asks.
                //
                // ⚠️ TWO TITLES ARE HIS SPELLING, NOT OURS: "Last seen & online" and "Profile photo"
                // (we said "Last Seen & Online" and "Profile Picture"). The storage keys are
                // untouched — `lastSeen` and `photo` — so nobody's setting moves.
                // 2026-09-24 fix-all #145: every audience page now explains each of its choices, in
                // the pattern the Calls and Messages footers set ("Who can… Everyone: … Nobody: …").
                // Only these three-choice rows lacked it; the shared tail is `Self.threeChoiceFooter`.
                audienceRow("Last seen & online", key: "lastSeen", value: privLastSeen,
                            footerText: Self.audienceFooter("lastSeen"))
                audienceRow("Profile photo", key: "photo", value: privPhoto,
                            footerText: Self.audienceFooter("photo"))
                audienceRow("Bio", key: "bio", value: privBio,
                            footerText: Self.audienceFooter("bio"))
                if Flags.groupsEnabled {
                    // One setting for both (owner 2026-10-30): the server reads it for a channel's
                    // Add Followers as for a group add.
                    audienceRow("Groups & Channels", key: "groups", value: privGroups,
                                footerText: Self.audienceFooter("groups"))
                }
                // Shows its value like every other row here. It was the one row with a bare title, so
                // it read as broken next to five rows that each state their setting (user: "messages
                // when i select everyone or same one i am not seeing").
                NavigationLink { MessagesPrivacyPage() } label: {
                    HStack {
                        Text("Messages").newBadge("privacy.messages")
                        Spacer()
                        Text((Audience(rawValue: privMessages) ?? .everyone).label(for: "messages")).foregroundStyle(.secondary)
                    }
                }
                audienceRow("Calls", key: "calls", value: privCalls,
                            // ⛔ TWO CHOICES — owner, 2026-09-11: "Everyone should mean everyone,
                            // including people who send message requests"; Nobody is nobody NEW.
                            // People in your chats can always call; a block always wins.
                            footerText: Self.audienceFooter("calls"))
                // ⛔ NO STORIES ROW — owner, 2026-09-27, the row ringed: "remove the Stories card
                // from Privacy". It was added here 2026-09-16; Settings › Stories is still the door.
            }

            Section {
                NavigationLink { BlockedUsersView() } label: {
                    HStack {
                        Text("Blocked Users").newBadge("privacy.blocked")
                        Spacer()
                        Text("\(blockedCount)").foregroundStyle(.secondary)
                    }
                }
                // The reports I sent and what came of them (report flow v2, 2026-11-08).
                NavigationLink { MyReportsView() } label: { Text("My Reports") }
            }

            // 1:1 audit r2 G3 + G4, 2026-10-08. Read by CallService (`calls.alwaysRelay`) and
            // CallKitManager (`calls.showInRecents`).
            Section {
                Toggle("Always Relay Calls", badge: "privacy.alwaysRelay", isOn: $alwaysRelayCalls).tint(.green)
            } footer: {
                Text("Send every call through Fariin's server so the people you call can't see your IP address. Call quality may be a little lower.")
            }
            Section {
                Toggle("Show Calls in Recents", badge: "privacy.callsInRecents", isOn: $showCallsInRecents).tint(.green)
            } footer: {
                Text("Show your Fariin calls in the iPhone Phone app's Recents. Calls with chats locked by a Chat PIN are never shown there.")
            }

            Section {
                Button { showDefaultDisappear = true } label: {
                    HStack {
                        Text("Disappearing Messages").foregroundStyle(.primary).newBadge("privacy.disappearing")
                        Spacer()
                        Text(ChatService.disappearLabel(defaultDisappear)).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.footnote.weight(.bold)).foregroundStyle(.tertiary)
                    }
                }
            } footer: {
                Text("Automatically delete messages for everyone after a period of time in all new chats you start.")
            }

            // Backup PIN (owner 2026-11-12, both apps): its own section, above App Lock. Switched off
            // the same day (`KeyBackup.enabled`).
            if KeyBackup.enabled {
                Section {
                    BackupPinRow()
                } footer: {
                    Text("Bring your older messages back if you delete Fariin or change phones.")
                }
            }

            Section {
                NavigationLink { AppLockPage() } label: { Text("App Lock").newBadge("privacy.appLock") }
            } footer: {
                // Face ID is not the whole answer and this page and the App Lock page disagreed
                // about it. `RootView` evaluates `.deviceOwnerAuthentication`, which accepts Face
                // ID, Touch ID OR the passcode — and on a Touch ID phone the old line named a
                // sensor that device does not have. Both pages say the same thing now.
                Text("Require Face ID, Touch ID or your passcode to unlock Fariin.")
            }

            // ⛔ SAFETY TIPS — 2026-10-15: fariin.com/safety (every safety tool on one page) was
            // reachable only from the website. This page is where people come when they are
            // worried. Last, not first: the audience card's place at the top is the owner's.
            Section {
                Button { if let u = URL(string: "https://fariin.com/safety") { WebLink.open(u) } } label: {
                    HStack {
                        Text("Safety Tips").foregroundStyle(.primary).newBadge("privacy.safetyTips")
                        Spacer()
                        Image(systemName: "arrow.up.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
                    }
                }
            } footer: {
                Text("How Fariin keeps your chats private, and what to do if something feels wrong.")
            }

            // HIDDEN, not removed (owner, 2026-08-02: "Dont delete just hide… i need Modern Header
            // defuilt user make cant change it"). The page and the classic header stay wired and
            // working; this is the only door to them, and it is off the wall. Nobody who already
            // chose Classic is left on it — ProfileLayoutStyle.resolved answers modern for everyone
            // while the flag is off, whatever their device has stored.
            if Flags.profileLayoutChoice {
                Section {
                    NavigationLink { ProfileLayoutPage() } label: {
                        HStack {
                            Text("Profile Layout").newBadge("privacy.profileLayout")
                            Spacer()
                            Text(profileLayoutStyle.label).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("How profiles are shown. The modern header fills the top of the page with the profile photo.")
                }
            }

        }
        .navigationTitle("Privacy & Security")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showDefaultDisappear) {
            DisappearingMessagesView(cid: "", current: defaultDisappear) { defaultDisappear = $0 }
        }
    }

    /// 2026-09-24 fix-all #145: the three choices `Audience` offers on every key but Calls and
    /// Messages, named with their on-screen labels ("My Chats", "No One").
    private static let threeChoiceFooter =
        "My Chats means people you have a one-to-one chat with. A shared group doesn't count."

    /// Each audience page's footer, by storage key. One place, so the settings search
    /// (`SettingsIndex`) opens the same page this list does.
    static func audienceFooter(_ key: String) -> String {
        switch key {
        case "lastSeen": return "Who can see when you're online and when you were last active. " + threeChoiceFooter
        case "photo":    return "Who can see your profile photo when they find you on Fariin. " + threeChoiceFooter
        case "bio":      return "Who can see the few words about you. " + threeChoiceFooter
        case "groups":   return "Who can add you to groups and channels. My Chats means people you have a one-to-one chat with. A shared group or channel doesn't count."
        case "calls":    return "My Chats: people you already chat with, including anyone who used your Chat Key."
        default:         return ""
        }
    }

    private func audienceRow(_ title: String, key: String, value: String, footerText: String) -> some View {
        NavigationLink { AudiencePage(title: title, key: key, footer: footerText) } label: {
            HStack {
                Text(title).newBadge("privacy." + key)
                Spacer()
                // Key-aware: Calls reads its `contacts` (and any old `nobody`) as "Nobody".
                Text(PrivacyPrefs.normalized(Audience(rawValue: value) ?? PrivacyPrefs.defaultAudience(for: key), for: key)
                        .label(for: key))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

// Help & About, reference shape: support rows on top, About block below. Storage moved to
// its own Settings page — the old Clear Cache button here also wiped AudioCache, and voice
// notes are ONLY-copies (mailman model), so that button was silent data loss. Gone.
struct AboutView: View {
    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0"
    }
    /// A row that LEAVES THE APP, and says so.
    ///
    /// Every one of these was a bare `Link`, which draws nothing at all: four rows that hand you to
    /// Safari or to Mail looked exactly like the Version row, which does nothing. A chevron would be
    /// the wrong fix — that promises another screen inside the app and this is a door out of it.
    /// Owner, 2026-10-13: through `WebLink`, so the page opens in Kulan's browser, not in Safari.
    private func outLink(_ title: String, _ url: URL, badge: String? = nil) -> some View {
        Button { WebLink.open(url) } label: {
            HStack {
                Text(title).foregroundStyle(.primary).newBadge(badge)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .contentShape(Rectangle())
        }
    }

    var body: some View {
        List {
            Section {
                // ⛔ /help, NOT /support — owner, 2026-09-23, the day the Help Centre went up.
                //
                // /support is one page: a short list of answers and an address to write to. /help is
                // the Help Centre — 24 articles across seven topics, searchable, each one its own
                // link. This is the item somebody taps when they are already stuck, so it should
                // land on the place that can actually answer them rather than on the place that
                // asks them to send an email.
                //
                // ⚠️ NOT the site root, which is the older note here and still true: the root was a
                // holding page reading "Working on it." for a while, and this link pointed at it.
                // /support still exists and is still linked from inside /help.
                outLink("Help Center", URL(string: "https://fariin.com/help")!, badge: "help.helpCenter")
                // "Report a Problem" (a mailto to support) went on 2026-09-25, owner: a real
                // in-app reporter comes later. Reporting a PERSON stays on every profile.
            } header: {
                Text("Help")
            } footer: {
                Text("Fariin has zero tolerance for objectionable content or abusive behavior. Reports are reviewed within 24 hours.")
            }
            Section {
                // Selectable so it can be copied into a support mail. It is the one value on this
                // screen somebody else will ask them to read out.
                LabeledContent("Version", value: appVersion)
                    .textSelection(.enabled)
                outLink("Privacy Policy", URL(string: "https://fariin.com/privacy")!, badge: "help.privacyPolicy")
                outLink("Terms & Conditions", URL(string: "https://fariin.com/terms")!, badge: "help.terms")
                // The licence credit for the story sticker's moving emoji (2026-12-02).
                outLink("Animated emoji: Noto Emoji Animation by Google, CC BY 4.0",
                        URL(string: "https://creativecommons.org/licenses/by/4.0/")!)
            } header: {
                Text("About")
            } footer: {
                // THE SAME OVERCLAIM THE WEBSITE ALREADY HAD CORRECTED. Messages and calls are end
                // to end encrypted; stories are NOT yet (see the 2026-08-05 privacy sweep — removing
                // the public audience unblocked it, but it is not built). fariin.com's meta
                // description was fixed for exactly this on `fariin-web 6101adf`, and this line was
                // left saying the broader thing. It should not outrun the app twice.
                // 2026-10-19 groups v2: and groups no longer are, so the line names the chats it covers.
                Text("One-to-one messages and calls are end-to-end encrypted. Made for Somalia.")
            }
        }
        .navigationTitle("Help & About")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Story Settings

// Stories settings: the audience list with its "+ New" button, then View Receipts. The red opt-out
// that used to sit under them was removed on 2026-09-05 — see the deletion note in the properties.
struct StorySettingsView: View {
    @AppStorage("storyViewReceipts") private var viewReceipts = true
    /// Read here and no longer written here: the two sections below still hang on it, but the
    /// buttons that set it are gone. See the second deletion note underneath.
    @AppStorage("storiesOptedOut") private var optedOut = false
    // DELETED HERE: the "3D Cube Transition" toggle and the `story.personTransition` defaults key it
    // wrote. Both transitions were kept switchable on his 2026-08-11 instruction so he could compare
    // them; on 2026-08-12 he compared them and ruled — the cube is the only one, and the flat slide
    // "should no longer exist anywhere in the person-to-person story transition". A setting whose
    // off position no longer exists is not a setting.
    //
    // DELETED HERE TOO, on his 2026-09-05 word ("remove 2 things in settings stories, remove
    // completely"): the "Demo story people" switch with its `demoStoryUsers` binding and its
    // testers-only footer, and the red "Turn Off Stories" button with its confirmation alert, its
    // "Turn On Stories" partner and their shared footer.
    //
    // Neither defaults key was deleted, because neither belongs to this screen alone.
    // `demoStoryUsers` was read by `StoriesRepository.injectDemoStories` (deleted, release audit L3), and `storiesOptedOut`
    // is still read by the stories tab, the chat list's story row and the contact page. Only the way
    // in from here is gone, so nothing on this screen writes either key any more.
    @State private var audiences = StoryAudienceStore.shared
    @State private var contacts: [StoryContact] = []
    @State private var creating = false

    var body: some View {
        List {
            // THE SAME LIST THE SHARE SHEET SHOWS, and deliberately the same rows: an audience you
            // made while posting has to be findable afterwards, and one you make here has to be
            // there the next time you post. One store, two doors.
            if !optedOut {
                Section {
                    ForEach(audiences.all) { a in
                        Group {
                            if a.kind == .everyone {
                                // ⚠️ IT OPENS NOW. The audience is still fixed — "Everyone cannot be
                                // edited" was his own rule and stands — but the page behind it edits
                                // the SEPARATE hidden list, which is not a property of any audience
                                // and applies to all of them. See `EveryonePrivacyView`.
                                // 2026-09-25: a push again. The page is a list with a back chevron
                                // now (his custom-story screenshot), not a ✕/Save sheet.
                                NavigationLink { EveryonePrivacyView() } label: {
                                    StoryAudienceRow(audience: a, contacts: StoryContact.ids(contacts)) { EmptyView() }
                                }
                            } else if a.kind == .myFriends {
                                NavigationLink { MyFriendsPrivacyView() } label: {
                                    StoryAudienceRow(audience: a, contacts: StoryContact.ids(contacts)) { EmptyView() }
                                }
                            } else if a.kind == .glowers {
                                // ⛔ THE PICKER FIRST — owner, 2026-09-02: "only
                                // show, when the user clicks Glowers, the glowers list and select to
                                // hide", with the members editor as his reference. It was a pushed
                                // page of radio rows with the picker one tap behind them; Glowers
                                // has one question and that wrapped it in a screen.
                                // 2026-09-25: a push again, same as Everyone above.
                                NavigationLink { GlowersPrivacyView() } label: {
                                    StoryAudienceRow(audience: a, contacts: StoryContact.ids(contacts)) { EmptyView() }
                                }
                            } else {
                                NavigationLink { CustomStoryDetailView(audienceId: a.id) } label: {
                                    StoryAudienceRow(audience: a, contacts: StoryContact.ids(contacts)) { EmptyView() }
                                }
                            }
                        }
                        // The share sheet's row height, from the row itself so the two lists cannot
                        // drift — see `StoryAudienceRow.insets`.
                        .listRowInsets(StoryAudienceRow<EmptyView>.insets)
                    }
                } header: {
                    HStack {
                        Text("Stories")
                        Spacer()
                        // owner 2026-10-27: no New Group Story here (dimmed like One-Time Story);
                        // this page manages audiences, a group story is posted from + New / the group.
                        NewAudienceButton(onCustom: { creating = true }, canAddCustom: audiences.canAddCustom)
                    }
                    .textCase(nil)
                } footer: {
                    Text("Stories disappear after 24 hours. Choose who can see them.")
                }
            }
            if !optedOut {
                Section {
                    // 2026-10-17: through StoryReceiptPrefs, which also saves it on the account.
                    Toggle("View Receipts", badge: "stories.viewReceipts", isOn: Binding(get: { viewReceipts },
                                                          set: { StoryReceiptPrefs.set($0) }))
                        .tint(.green)
                } footer: {
                    Text("See and share when stories are viewed. If disabled, you won't see when others view your stories.")
                }
            }
        }
        .navigationTitle("Stories")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { contacts = StoryContact.all() }   // recomputed, so a fresh block counts
        .sheet(isPresented: $creating) {
            CreateCustomStoryFlow(onCreated: { _ in creating = false },
                                  onCancel: { creating = false })
        }
    }
}

// MARK: - Edit Profile

// A picked image awaiting the circular profile cropper (Identifiable for fullScreenCover).
private struct CropItem: Identifiable { let id = UUID(); let image: UIImage }

struct EditProfileView: View {
    @Environment(\.dismiss) private var dismiss
    private var profile = ProfileStore.shared
    @State private var firstName = ""
    @State private var lastName = ""
    /// The username editor, presented from the bottom rather than pushed — see the row below.
    @State private var editingUsername = false
    @State private var handle = ""
    @State private var about = ""
    @State private var photoItem: PhotosPickerItem?
    /// TWO framings of the picked photo, waiting for Save, plus a request to remove. NOTHING is
    /// written to the server until Save — pressing X must genuinely undo (owner: "dont Update profile
    /// image without save").
    ///
    /// Two, not one: the circle people see in every list and the tall one on the profile header are
    /// framed separately, because a face centred for a full-width header is not centred for a 40pt
    /// circle.
    @State private var pendingPhoto: UIImage?     // the circle — every avatar in the app
    @State private var pendingPoster: UIImage?    // the tall one — the profile header
    @State private var pendingRemove = false
    @State private var cropCandidate: CropItem?   // picked image awaiting the circular cropper
    @State private var confirmRemovePhoto = false   // Remove asks first (user request)
    @State private var showEditPhoto = false        // the Edit Photo sheet
    /// What that sheet was asked for. Read and cleared in its onDismiss, never acted on inline.
    @State private var photoAction: ProfilePhotoAction?
    @State private var showPhotoPicker = false       // programmatic PhotosPicker present
    @State private var showCamera = false            // Apple's camera, for Take photo
    // ── Fariin Plus animatedAvatar (owner 2026-11-19) ──
    /// The finished clip (square, at most 10 s, no sound) held for Save like a picked photo. Its first
    /// frame is `pendingPhoto`/`pendingPoster`, so the still goes the ordinary photo way.
    @State private var pendingVideo: URL?
    @State private var showVideoPicker = false
    @State private var videoItem: PhotosPickerItem?
    /// A picked video waiting for the avatar editor (framing + time window).
    @State private var trimCandidate: TrimItem?
    @State private var makingVideo = false
    @State private var showPlusPage = false
    /// Is there a picture to remove: one you just picked, or a saved one you have not already asked
    /// to drop. Without the second half the X kept offering to remove a photo that was already gone.
    private var hasPictureToRemove: Bool {
        pendingPhoto != nil || (!pendingRemove && profile.me?.photoUrl?.isEmpty == false)
    }
    @State private var saving = false
    @State private var error: String?
    // What the fields held when the sheet opened — closing with UNSAVED text edits asks
    // before discarding (silent loss was the gap; photo changes apply instantly and are
    // never part of Save). Captured in onAppear.
    @State private var origFirst = ""
    @State private var origLast = ""
    @State private var origHandle = ""
    @State private var origAbout = ""
    @State private var confirmDiscard = false
    @State private var fieldsLoaded = false
    @FocusState private var bioFocused: Bool
    private static let bioAnchor = "bio.field"   // the row the scroller pulls above the keyboard
    /// The gap the bio card keeps above the keys (owner 2026-08-22: "there's no space between card
    /// and keyboard"). `scrollTo(anchor: .bottom)` lands the card's bottom edge on the bottom of the
    /// visible area, so the only way to buy a gap is to make the visible area end higher — which is
    /// what the matching `safeAreaInset` on the Form does, and only while the bio is being edited.
    private static let bioKeyboardGap: CGFloat = 14
    /// What the Links row says on its trailing edge: "Add" when there are none, otherwise how many.
    /// Read straight from the store rather than mirrored into `@State`, because the links page
    /// writes as you go and this row has to be right the moment you come back from it.
    private var linkCountLabel: String {
        let n = profile.me?.links.count ?? 0
        return n == 0 ? "Add" : "\(n)"
    }
    /// Same rule as the username counter: show it only once this many characters remain.
    private static let bioCounterAppearsAt = 20
    private var bioRemaining: Int { max(0, Limits.bioChars - about.count) }
    private var hasUnsavedText: Bool {
        // The handle against the live profile: the Username page claims the name at once, so a claimed
        // one is not an unsaved change and the discard prompt must not promise to undo it.
        firstName != origFirst || lastName != origLast || handle != (profile.me?.handle ?? origHandle) || about != origAbout
    }

    /// A BIO IS ONE PARAGRAPH — the rule and the whole reason for it live in `Limits.oneParagraph`,
    /// which a contact's private Note shares. This is the bio's ceiling applied to it.
    static func tidyBio(_ raw: String) -> String {
        Limits.oneParagraph(raw, max: Limits.bioChars)
    }

    /// ⚠️ THE WHOLE NAME, BECAUSE THE LETTER AVATAR'S COLOUR IS HASHED FROM IT. The two pictures of
    /// the same account disagreed: the page behind this sheet draws `me.name` ("adnan abdi") and this
    /// sheet drew `firstName` alone ("adnan"), so `AvatarPalette.gradient(for:)` was hashing two
    /// different strings and answering two different colours — teal on the page, blue in the sheet,
    /// same person, same letter. This is the SAME composition `save` writes, so it follows the
    /// fields while they are edited and equals `me.name` the moment it lands.
    private var editingName: String {
        "\(firstName) \(lastName)".trimmingCharacters(in: .whitespaces)
    }
    /// Anything Save would write. The photo counts now that it is no longer applied the instant it
    /// is cropped, which is what makes X a real cancel rather than a late goodbye.
    private var hasUnsavedChanges: Bool { hasUnsavedText || pendingPhoto != nil || pendingRemove }

    var body: some View {
        NavigationStack {
            // ONE SCREEN, and only ever the form. A Circle/Preview segmented control used to sit in
            // the top bar with a card-deck rendering of the big profile header behind it (owner
            // 2026-08-03). Owner 2026-08-19, looking at it: "it doesn't make sense, remove it" — you
            // edit your profile here and you look at it on the profile page, so a second drawing of
            // the same thing inside the editor was a tab that needed explaining rather than using.
            editForm
            .navigationTitle("Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Hide the toolbar's own glass so CloseXButton's circle isn't double-wrapped (iOS 26).
                if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseXButton { if hasUnsavedChanges { confirmDiscard = true } else { dismiss() } }
                    }
                    .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .cancellationAction) {
                        CloseXButton { if hasUnsavedChanges { confirmDiscard = true } else { dismiss() } }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .fontWeight(.semibold)
                        .disabled(saving || !hasUnsavedChanges)
                }
            }
            // On the SCREEN, with the X that raises it, so it works from either tab.
            .interactiveDismissDisabled(hasUnsavedChanges)
            // ALERT, for the reason ChatsSettingsView spells out over "Delete Everything": on iOS 26
            // a confirmationDialog attached to a plain view renders as an anchored popover and drops
            // its cancel button. Here that would leave "Discard Changes" as the only thing on
            // screen, on the one prompt whose entire purpose is offering the way back. The rest of
            // the guard is already right — interactiveDismissDisabled stops the swipe — so losing
            // "Keep Editing" would be the only hole left in it.
            .alert("Discard changes?", isPresented: $confirmDiscard) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("Your changes are not saved yet.")
            }
        }
    }

    private var editForm: some View {
        Group {
            // A ScrollViewReader so the BIO can pull itself back above the keyboard as it grows
            // (owner 2026-08-04: the second line disappears behind the keys). A Form scrolls a field
            // into view when it FIRST gains focus and then considers the job done — but this field
            // grows downward as you type, so every new line pushed the cursor further under the
            // keyboard while the scroll position stayed where it was.
            ScrollViewReader { scroller in
            Form {
                // Avatar header on the plain grouped background (Contacts / Settings edit style).
                Section {
                    // One "Edit Photo" pill (reference look). Avatar or button opens a menu:
                    // Choose Photo / Remove Photo. Each control is .plain + own contentShape so a
                    // Form-default button can't stretch its tap zone across the whole row.
                    VStack(spacing: 12) {
                        Button { showEditPhoto = true } label: {
                            ZStack {
                                // `pendingRemove` blanks the url so you see the letter you are about
                                // to end up with, rather than the photo you just asked to delete.
                                AvatarView(name: editingName,
                                           photoUrl: pendingRemove ? nil : profile.me?.photoUrl,
                                           // 120, matching the Settings header's own circle. At 100
                                           // it was the smallest picture on a page whose entire
                                           // subject is that picture, with the pill under it nearly
                                           // as wide as the photo itself (owner, 2026-08-20).
                                           size: 120)
                                if let pendingPhoto {
                                    Image(uiImage: pendingPhoto).resizable().scaledToFill()
                                        .frame(width: 120, height: 120).clipShape(Circle())
                                }
                                // Fariin Plus animatedAvatar: the picked clip moving over its own
                                // first frame, so you see what you are about to save.
                                if let pendingVideo {
                                    AvatarVideoLayer(file: pendingVideo)
                                        .frame(width: 120, height: 120).clipShape(Circle())
                                        .allowsHitTesting(false)
                                }
                                if makingVideo {
                                    Circle().fill(.black.opacity(0.35)).frame(width: 120, height: 120)
                                    ProgressView().tint(.white)
                                }
                            }
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        HStack(spacing: 10) {
                            Button { showEditPhoto = true } label: {
                                Text("Edit Photo").font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                                    .padding(.horizontal, 20).frame(height: 36)
                                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            // ⛔ DELETED HERE: the preview button — owner, 2026-09-02: "in edit
                            // profile the preview button, remove it, I don't need it".
                            //
                            // It was added 2026-08-20 on the reasoning that everything on this
                            // screen is a field and none of it shows the result. That reasoning is
                            // weaker now than it was: the profile has its own Edit button in the top
                            // right, so the page you are editing is one tap behind this sheet rather
                            // than somewhere you have to go and find. Preview from a preview is a
                            // second door to the room you just left.
                        }
                        // Was `.disabled(uploading)`, guarding an upload that started the moment you
                        // cropped. Nothing uploads here any more, so there is nothing to guard: you
                        // can pick a different photo as many times as you like before pressing Save.
                        .disabled(saving)
                        // Fariin Plus animatedAvatar. On this row, not on the section that already
                        // carries the photo picker, so the two pickers never share one view.
                        .photosPicker(isPresented: $showVideoPicker, selection: $videoItem, matching: .videos)
                        .sheet(isPresented: $showPlusPage) {
                            NavigationStack { PlusView(asSheet: true) }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                    // Attached HERE, on the avatar section, NOT on the outer view: that chain
                    // already carries a confirmationDialog (discard changes) and an alert (remove
                    // photo), and stacking a second confirmationDialog on the same view made this
                    // one silently never present — tapping "Edit Photo" did nothing.
                    // Bottom sheet, not confirmationDialog (iOS 26 anchors that to the button as a
                    // callout). The picked action runs in the sheet's onDismiss, which is also what
                    // lets the camera / photo picker / remove alert present at all from here.
                    //
                    // The three words it used to list are now the owner's drawing: the picture
                    // itself, an X on it for remove, Take photo and Choose photo underneath.
                    .sheet(isPresented: $showEditPhoto, onDismiss: {
                        guard let a = photoAction else { return }
                        photoAction = nil
                        switch a {
                        case .camera:  showCamera = true
                        case .library: showPhotoPicker = true
                        case .remove:  confirmRemovePhoto = true
                        // A Recents pick goes to the SAME cropper a chosen photo does — one framing
                        // path, so only one of them can be wrong.
                        case .image(let img): cropCandidate = CropItem(image: img)
                        // An emoji disc is already square and already centred. Held for Save like
                        // every other change on this screen, and the poster is the same square:
                        // there is no second framing of a circle.
                        case .emoji(let img):
                            pendingPhoto = img
                            pendingPoster = img
                            pendingRemove = false
                            pendingVideo = nil
                        // Fariin Plus animatedAvatar: on = the video picker, locked = the Plus page.
                        // The server checks again when the clip is sent.
                        case .video:
                            if PlusStore.shared.state("animatedAvatar") == .on { showVideoPicker = true }
                            else if PlusStore.shared.state("animatedAvatar") == .locked {
                                PlusStore.presentLocked(feature: "animatedAvatar", after: 0.35)
                            }
                        }
                    }) {
                        ProfilePhotoSheet(name: editingName,
                                          photoUrl: pendingRemove ? nil : profile.me?.photoUrl,
                                          pendingImage: pendingPhoto,
                                          canRemove: hasPictureToRemove,
                                          videoState: PlusStore.shared.state("animatedAvatar"),
                                          action: $photoAction)
                    }
                    .photosPicker(isPresented: $showPhotoPicker, selection: $photoItem, matching: .images)
                    // ⛔ DELETED HERE with its button: the profile PREVIEW sheet, on his word,
                    // 2026-09-02. It presented `ContactInfoView` in preview mode — the real screen a
                    // stranger gets, not a mock-up, driven by `previewUid`. That mode still exists
                    // and still works; nothing on this page opens it any more.
                    //
                    // Recorded rather than silently dropped because it took two goes to get right
                    // (full page, then back to a sheet on his word, then `presentationBackground`
                    // for the white corners), and none of that history is worth rediscovering if it
                    // is ever wanted again.
                    // Its own stack, because it carries a title and a Done and is no longer inside
                    // this screen's navigation.
                    .sheet(isPresented: $editingUsername) {
                        NavigationStack { UsernameEditView(handle: $handle) }
                    }
                }

                Section {
                    TextField("First name", text: $firstName)
                        .textInputAutocapitalization(.words)
                        .onChange(of: firstName) { _, v in if v.count > 40 { firstName = String(v.prefix(40)) } }
                    TextField("Last name", text: $lastName)
                        .textInputAutocapitalization(.words)
                        .onChange(of: lastName) { _, v in if v.count > 40 { lastName = String(v.prefix(40)) } }
                }

                // ⛔ USERNAME HAS MOVED DOWN, INTO THE LINKS CARD — owner, 2026-09-16: "username and
                // link make it one group card like this image". It used to be its own card between
                // the name and the bio. Both rows push a screen of their own and neither belongs to
                // this sheet's Save, so one card holding the two is also the honest grouping.

                Section {
                    // ⛔ THE COUNTER LIVES IN THE CARD (owner 2026-08-22: "count characters bio put
                    // inside the card"). It was the Section's FOOTER, which draws below the white
                    // shape, so the number floated on the grey with nothing to belong to. Inside the
                    // row it is part of the field it is counting.
                    VStack(alignment: .trailing, spacing: 4) {
                        // ⛔ TIDIED IN THE SETTER, NOT IN `onChange`, AND THAT IS THE WHOLE OF HIS
                        // "click the arrow, page is doing scroll down then scroll up".
                        //
                        // `onChange` runs AFTER the binding has been written and the view laid out.
                        // So Return really did insert a newline: the field grew a line, the form
                        // scrolled to keep the caret above the keyboard, and only then did the tidy
                        // replace the newline with a space, shrinking the field and scrolling back.
                        // Down, then up, every time — and the 0.2s animation on the scroll made sure
                        // both halves were visible.
                        //
                        // A filtering binding closes the gap: the newline is gone before `about` ever
                        // holds it, so there is no taller layout to lay out and nothing to undo.
                        TextField("A few words about you",
                                  text: Binding(get: { about },
                                                set: { about = Self.tidyBio($0) }),
                                  axis: .vertical)
                            .lineLimit(1...5)
                            .focused($bioFocused)
                            .onChange(of: about) { _, _ in
                                // Follow the cursor DOWN: anchor .bottom keeps the newest line just
                                // above the keyboard rather than centring the whole field.
                                if bioFocused { withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo(Self.bioAnchor, anchor: .bottom) } }
                            }
                            .onChange(of: bioFocused) { _, focused in
                                // On focus too: the field can already be several lines tall when you
                                // come back to edit it, and that lands under the keyboard immediately.
                                guard focused else { return }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                    withAnimation(.easeOut(duration: 0.2)) { scroller.scrollTo(Self.bioAnchor, anchor: .bottom) }
                                }
                            }
                        // The same counter rule the username field already uses: nothing at all until
                        // you are near the ceiling, then a number counting DOWN. A counter that is
                        // always on screen is a number that means nothing for the hundred characters
                        // nobody is near the limit.
                        if bioRemaining <= Self.bioCounterAppearsAt {
                            Text("\(bioRemaining)")
                                .font(.footnote)
                                .monospacedDigit()      // so the row does not jog as 10 becomes 9
                                .foregroundStyle(bioRemaining == 0 ? .red : .secondary)
                                .transition(.opacity)
                                .accessibilityLabel("\(bioRemaining) characters left")
                        }
                    }
                    // ⚠️ THE ANCHOR MOVED OUT TO THE WHOLE ROW. It was on the field alone, and the
                    // counter now sits under it inside the same card — scrolling the field to the
                    // bottom of the visible area would have parked the counter behind the keyboard.
                    .id(Self.bioAnchor)
                } header: {
                    Text("Bio")
                }
                .animation(.smooth(duration: 0.22), value: bioRemaining <= Self.bioCounterAppearsAt)

                // ⛔ LINKS, UNDER THE BIO — owner, 2026-09-11, with the empty space below the bio
                // card ringed in red: "add new card section called add link, users can add link
                // profile under bio; when I click add link, open new page like username".
                //
                // ⚠️ A PUSH, NOT A SHEET, AND THAT IS NOT AN OVERSIGHT — the Username row above is a
                // sheet for a reason written on it (a push carries the keyboard in from the right,
                // because the field takes focus as the page arrives). This page opens with no field
                // focused at all: it is a LIST, and the keyboard only appears a level deeper. So the
                // reason that made Username a sheet does not apply, and his screenshot shows a back
                // chevron rather than a Done.
                //
                // ⚠️ IT SAVES ITSELF. Nothing here is part of this sheet's Save — see
                // `ProfileLinksView` — so closing Edit Profile with X does not undo a link, and the
                // unsaved-changes prompt below deliberately does not count them.
                Section {
                    // ⛔ A SHEET, NOT A PUSH (owner, 2026-08-20: "that page and keyboard is coming
                    // right side… it must come bottom"). A push arrives from the trailing edge, and
                    // because the field takes focus as it arrives, iOS carries the KEYBOARD in on
                    // that same horizontal transition — so the keys slid in from the right corner
                    // instead of rising. Presenting from the bottom makes both move the one way.
                    //
                    // ⚠️ THAT REASONING IS ABOUT USERNAME ONLY and does not spread to its new
                    // neighbour: Links opens a LIST with nothing focused, so it stays a push. Two
                    // rows in one card, two different presentations, each for its own reason.
                    //
                    // The row keeps its own chevron: it is a `Button` now, and `NavigationLink` was
                    // what used to draw that for free.
                    Button { editingUsername = true } label: {
                        HStack {
                            Text("Username").foregroundStyle(.primary)
                            Spacer()
                            Text(handle.isEmpty ? "Set" : "@\(handle)").foregroundStyle(.secondary)
                            Image(systemName: "chevron.right")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    if Flags.profileLinksEnabled {
                        NavigationLink {
                            ProfileLinksView()
                        } label: {
                            HStack {
                                Text("Links").foregroundStyle(.primary)
                                Spacer()
                                Text(linkCountLabel).foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                        .transition(.opacity)
                }
            }
            // A failed Save's message fades in and the rows above settle, instead of jumping.
            .animation(.smooth(duration: 0.2), value: error)
            // THE GAP ABOVE THE KEYS. Raising the bottom of the scrollable area is the only lever
            // that works here: the scroller lands the bio card's bottom edge on that boundary, so
            // with no inset the card sits flush against the keyboard. Zero when the bio is not being
            // edited, so nothing else on the form gains a mystery margin.
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: bioFocused ? Self.bioKeyboardGap : 0)
                    // Grows with the keyboard rather than a frame ahead of it.
                    .animation(.easeOut(duration: 0.25), value: bioFocused)
            }
            }
            // X and Save moved OUT to the screen (see `body`). They belong to the whole screen, not
            // to the form: attached here they vanished the moment you switched to the Large tab,
            // leaving a preview with no way to save it and no way out.
            .onAppear {
                // ONCE. Audit 2026-09-24: `onAppear` fires again on the way back from the Links page
                // (a push inside this sheet), and it re-read every field from the saved profile — so
                // a name or bio typed before opening Links was silently put back.
                loadFieldsOnce()
            }
            // Opened before the profile existed: fill in when it arrives, not with blanks for good.
            .onChange(of: profile.me?.id) { _, _ in loadFieldsOnce() }
            // The discard prompt moved OUT to the screen with the X that raises it — left here it
            // did not exist on the Large tab, so X would set the flag and nothing would appear.
            .onChange(of: photoItem) { _, item in
                guard let item else { return }   // ignore our own reset in upload() — don't cancel a live upload
                // Picking a photo now opens a CIRCULAR move-and-scale cropper first, so you
                // control exactly how it's framed before it's set (user request).
                Task {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let img = UIImage(data: data) else { photoItem = nil; return }
                    await MainActor.run { cropCandidate = CropItem(image: img); photoItem = nil }
                }
            }
            // Apple's camera, for Take photo. A captured picture goes to the SAME two-stage cropper
            // a chosen one does, so both are framed the same way and only one path can be wrong.
            //
            // Deliberately a sibling of the cropper's own cover on THIS chain, which is ThreadView's
            // proven camera-to-editor shape (ThreadView.swift:686). Left on the avatar row it would
            // have been one presentation asking a different view to start another while it closes,
            // which is the shape of every "nothing happens" bug this screen has had.
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { data in
                    if let ui = UIImage(data: data) { cropCandidate = CropItem(image: ui) }
                }
                .ignoresSafeArea()
            }
            .fullScreenCover(item: $cropCandidate) { c in
                // Our own move-and-scale rather than the general-purpose cropper: a profile photo is
                // now shown as TWO shapes (the round avatar and the poster header), and the one
                // thing this screen has to do is let you check both before you commit. The library
                // cropper can only show one, and its rotation dial and ratio presets are noise here.
                ProfilePhotoCropper(image: c.image,
                                    onDone: { avatar, poster in
                                        cropCandidate = nil
                                        // HELD, NOT UPLOADED. Nothing reaches the server until Save,
                                        // so X genuinely cancels. The avatar below updates straight
                                        // away, so it still feels immediate.
                                        pendingPhoto = avatar
                                        pendingPoster = poster
                                        pendingRemove = false
                                        pendingVideo = nil
                                    },
                                    onCancel: { cropCandidate = nil })
                    .ignoresSafeArea()
            }
            // Fariin Plus animatedAvatar: a picked video always opens the avatar editor (owner
            // 2026-11-20): the person moves and zooms it inside the circle and picks up to 10 seconds.
            // The clip is cut on the phone from exactly that.
            .onChange(of: videoItem) { _, item in
                guard let item else { return }
                makingVideo = true
                Task {
                    let movie = try? await item.loadTransferable(type: PickedMovie.self)
                    await MainActor.run {
                        videoItem = nil
                        makingVideo = false
                        if let movie { trimCandidate = TrimItem(url: movie.url) }
                    }
                }
            }
            .fullScreenCover(item: $trimCandidate) { t in
                AvatarVideoEditor(url: t.url,
                                  onDone: { range, crop in
                                      trimCandidate = nil
                                      makingVideo = true
                                      // `makeVideoClip` deletes the picked file when it is done.
                                      Task { await makeVideoClip(from: t.url, range: range, crop: crop) }
                                  },
                                  onCancel: {
                                      trimCandidate = nil
                                      try? FileManager.default.removeItem(at: t.url)
                                  })
            }
            .alert("Remove profile photo?", isPresented: $confirmRemovePhoto) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) {
                    // Also held for Save, for the same reason a picked photo is.
                    pendingRemove = true
                    pendingPhoto = nil
                    pendingPoster = nil
                    pendingVideo = nil
                }
            } message: {
                Text("Your initials will show instead. Nothing changes until you press Save.")
            }
        }
    }

    /// Writes the held photo change. Called ONLY from `save()` — the whole point is that nothing
    /// reaches the server before then. Returns false if it failed, so Save can stop and leave the
    /// screen open with the error rather than closing over a photo that never landed.
    /// ⛔ THE PHOTO NO LONGER HOLDS THE SHEET OPEN, and that is the whole of "make it fast".
    ///
    /// This used to await the two uploads, the download-url round trips and the user-document write
    /// before Save would close — several seconds on a phone connection, watching a spinner. The
    /// reference app does not wait for any of that: the picture you cropped is on screen at once and
    /// the upload runs behind you.
    ///
    /// `setPhotoLocallyThenUpload` publishes the new picture under a local url seeded into the image
    /// cache, so every avatar in the app has it on the next frame, and swaps to the real url when it
    /// lands. Nothing here can fail any more, so nothing here returns false: a failed upload puts the
    /// old picture back and reports itself through `profile.photoError`, which this screen watches.
    private func loadFieldsOnce() {
        guard !fieldsLoaded, let me = profile.me else { return }
        fieldsLoaded = true
        let parts = me.name.split(separator: " ", maxSplits: 1).map(String.init)
        firstName = parts.first ?? ""
        lastName = parts.count > 1 ? parts[1] : ""
        handle = me.handle
        about = me.about
        origFirst = firstName; origLast = lastName
        origHandle = handle; origAbout = about
    }

    private func applyPendingPhoto() {
        // Fariin Plus animatedAvatar: a video I have now belongs to the photo it was made with. A
        // new photo or no photo takes it down (no Plus needed for that); a new clip replaces it.
        let hadVideo = AvatarVideoIndex.shared.mine() != nil || profile.me?.avatarVideo != nil
        if pendingRemove {
            profile.removePhotoLocallyThenSync()
            pendingRemove = false
            if hadVideo { AvatarVideoService.removeInBackground() }
            return
        }
        guard let img = pendingPhoto else { return }
        profile.setPhotoLocallyThenUpload(circle: img, poster: pendingPoster)
        pendingPhoto = nil
        pendingPoster = nil
        if let clip = pendingVideo {
            pendingVideo = nil
            AvatarVideoService.publishInBackground(clip)
        } else if hadVideo {
            AvatarVideoService.removeInBackground()
        }
    }

    /// Fariin Plus animatedAvatar: the picked video cut to the editor's square and time window, held
    /// for Save. Its first frame is the still, used for the circle and the header alike (square).
    private func makeVideoClip(from url: URL, range: CMTimeRange, crop: CGRect) async {
        do {
            let clip = try await AvatarVideoMaker.make(from: url, range: range, crop: crop)
            await MainActor.run {
                pendingPhoto = clip.still
                pendingPoster = clip.still
                pendingRemove = false
                if let old = pendingVideo { try? FileManager.default.removeItem(at: old) }
                pendingVideo = clip.file
                makingVideo = false
            }
        } catch {
            debugLog("avatar video make failed:", error)
            await MainActor.run {
                makingVideo = false
                self.error = "This video can\u{2019}t be used. Try another one."
            }
        }
        try? FileManager.default.removeItem(at: url)
    }

    private func save() async {
        // Validate the TEXT before writing anything at all, so a rejected username cannot leave the
        // photo already changed. Everything this screen does is now one action.
        let n = BidiControls.strip("\(firstName) \(lastName)").trimmingCharacters(in: .whitespaces)   // K-5
        let h = ChatService.sanitizeHandle(handle)
        guard !n.isEmpty else { error = "Enter your name"; return }
        // A username that has not changed is not judged again: an admin-given 4-character name
        // (owner 2026-10-15, claims are 5+) must not stop its holder saving a new photo or bio.
        let handleUnchanged = h.lowercased() == (profile.me?.handle ?? "").lowercased()
        guard handleUnchanged || ChatService.isValidHandle(h) else {
            error = "Username: letters, numbers and _ only, \(Limits.usernameMinChars)–\(Limits.usernameMaxChars) characters"; return
        }
        // Audit 2026-09-24: offline, the name write does not fail, it waits for the server, so Save
        // greyed out and the sheet just sat there with nothing said. Refuse up front with the words
        // the sign-in screens already use. A photo-only change needs no network here.
        if hasUnsavedText, !NetworkState.shared.isOnline {
            error = "No internet connection. Check your connection and try again."; return
        }
        saving = true; error = nil
        // ⛔ A NAME THAT POSES AS A COMPANY OR A VERIFIED PERSON IS REFUSED HERE, IN WORDS — 2026-10-13
        // audit ("Fariin", "Hormuud", "Meta Support" and their lookalikes, as usernames already are).
        // The server's displayNameGuard would put the old name back anyway; asking first is what turns
        // that into a sentence instead of a name that silently reverts. A failed CHECK (offline, old
        // server) does not block the save: the guard is still there behind it.
        if hasUnsavedText, n != (profile.me?.name ?? "") {
            // Capped at 5 s (loading audit 2026-11-17): a slow check counts as passed, as a failed
            // one already does, because the server guard still stands behind it.
            let check = Functions.functions(region: "me-central1").httpsCallable("checkDisplayName")
            check.timeoutInterval = 5
            if let r = try? await check.call(["name": n]),
               let d = r.data as? [String: Any], (d["ok"] as? Bool) == false {
                error = (d["message"] as? String) ?? "That name can\u{2019}t be used."
                saving = false
                return
            }
        }
        do {
            // NO PRE-CHECK. `updateProfile` claims the name in one server transaction when it has
            // changed, which is the only test that can actually settle who gets it — a query here
            // could only ever report what was true a round trip ago.
            // ⚠️ THE ORDER IS REVERSED, AND ON PURPOSE. The TEXT is what can be refused — a username
            // is claimed by one server transaction and somebody else may hold it — so it is awaited
            // first and its failure keeps the sheet open with the reason. The photo cannot fail here
            // at all any more: it is applied locally and uploaded behind, so it is started last and
            // the sheet closes on top of it.
            // Tidied again on the way out, not only as you type: a bio saved before this rule
            // existed still holds its blank lines, and this is the pass that cleans it.
            // Only the username claim is awaited; the document write and the chat-list fan-out
            // finish behind the closed sheet and report through `profile.profileSaveError`.
            if hasUnsavedText {
                try await profile.updateProfile(name: n, handle: h, about: Self.tidyBio(about),
                                                finishInBackground: true)
            }
            applyPendingPhoto()
            dismiss()
        } catch {
            let msg = error.localizedDescription
            self.error = msg.contains("username") || msg.contains("Username") ? msg : "Could not save: \(msg)"
        }
        saving = false
    }
}

// Dedicated username editor — pushed from Edit Profile (Apple pattern: a sub-screen with a back
// button + Done), one @field in a grouped section with a footer of rules.
struct UsernameEditView: View {
    @Binding var handle: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var focused: Bool

    /// What the line under the field is saying. One value, so the three states cannot overlap and the
    /// animation has something single to cross-fade between.
    private enum Status: Equatable {
        case quiet                    // too short to judge, or unchanged from what you already have
        case checking
        case available(String)
        case taken
        case problem(String)          // shape is wrong, or the server refused for its own reason
    }

    @State private var status: Status = .quiet
    /// The value the LAST check was fired for. Stops the same name being asked about twice — a
    /// re-render, a keyboard autocorrect that lands on the same text, or coming back to a name you
    /// already tried.
    @State private var lastAsked = ""
    /// Bumped on every keystroke. A reply whose token is stale is DROPPED: a slow answer for "viize"
    /// must never overwrite a fresh answer for "viizethh", which is the classic way these fields end
    /// up lying to people.
    @State private var token = 0
    @State private var claiming = false
    /// Free names offered under a taken one (owner 2026-10-31), already checked with the server.
    @State private var suggestions: [String] = []
    /// The server's answer to "may I rename now?" (owner 2026-11-14). nil = yes, or unknown.
    @State private var lock: ChatService.UsernameLock?

    private var clean: String { ChatService.sanitizeHandle(draft) }
    /// While locked, the one name that may still be saved: a given-up name tapped from the list.
    private var pickedTakeBack: Bool { lock?.takeBack.contains(clean.lowercased()) == true }
    /// Done shows unless locked; when locked, only once a take-back name is picked.
    private var showDone: Bool { lock == nil || pickedTakeBack }

    /// "You can change your username again on December 14, 2026." Within a day: today/tomorrow at a time.
    private func lockLine(_ l: ChatService.UsernameLock) -> String {
        guard let until = l.until else { return "You can't change your username right now." }
        let cal = Calendar.current
        if until.timeIntervalSinceNow < 86_400 {
            let time = until.formatted(date: .omitted, time: .shortened)
            if cal.isDateInToday(until) { return "You can change your username again today at \(time)." }
            if cal.isDateInTomorrow(until) { return "You can change your username again tomorrow at \(time)." }
        }
        let day = until.formatted(.dateTime.month(.wide).day().year())
        return "You can change your username again on \(day)."
    }

    private func refreshLock() async {
        let l = await ChatService.usernameChangeStatus()
        let newlyLocked = l != nil && lock == nil
        withAnimation(.smooth(duration: 0.2)) { lock = l }
        if newlyLocked { focused = false; status = .quiet; suggestions = [] }
    }
    /// The field wears a red edge while the name cannot be used.
    private var fieldIsWrong: Bool {
        switch status { case .taken, .problem: return true; default: return false }
    }
    /// The admin account typing its one-letter name, @v (owner, 2026-10-07; the server decides).
    private var ownerShortName: Bool { clean.lowercased() == ChatService.ownerShortHandle && ChatService.iAmOwnerAccount }
    /// Exactly the same, case included: "realwarya" to "Realwarya" is a change you can save now
    /// (2026-10-07, capitals allowed). The server keeps the name and only updates how it is written.
    private var unchanged: Bool { clean == handle }

    /// Letters still available. Never negative: `sanitizeHandle` truncates at the maximum.
    private var remaining: Int { max(0, Limits.usernameMaxChars - clean.count) }
    /// The counter stays hidden until this many or fewer are left. The reference app's threshold: theirs
    /// appears at 21 of 30, which is 9 remaining.
    private static let counterAppearsAt = 9

    var body: some View {
        Form {
            // LOCKED, SAID ON OPEN (owner 2026-11-14): the reference app does not let you type a
            // name it will refuse. The field below is disabled and Done is hidden.
            if let lock {
                Section {
                    Text(lockLine(lock))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 0, trailing: 4))
                }
            }
            Section {
                HStack(spacing: 2) {
                    Text("@").foregroundStyle(.secondary)
                    TextField("username", text: $draft)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().focused($focused)
                        .disabled(lock != nil)
                        .foregroundStyle(lock != nil ? .secondary : .primary)
                        .onChange(of: draft) { _, v in
                            let c = ChatService.sanitizeHandle(v)
                            if c != v { draft = c }
                            if lock != nil { status = .quiet; return }
                            schedule(c)
                        }
                    // HOW MANY LETTERS ARE LEFT, and only once that is a real question.
                    //
                    // The reference app's counter, from the owner's screenshot: nothing at all until you are
                    // near the ceiling, then a number that counts DOWN as you type. Theirs appears
                    // at 21 of 30, which is the same rule as "show it when 9 or fewer remain", so
                    // that is what this is — expressed as the remainder rather than the length, or
                    // it would silently stop matching if the maximum ever moved.
                    //
                    // A counter that is always on screen is worse than none: for the twenty
                    // characters nobody is anywhere near the limit it is a number that means
                    // nothing, sitting in the one place the eye goes to check the name.
                    //
                    // It cannot go negative — sanitizeHandle truncates at the maximum, so the field
                    // simply stops accepting letters and this reads 0.
                    if remaining <= Self.counterAppearsAt {
                        Text("\(remaining)")
                            .font(.subheadline)
                            .monospacedDigit()          // so the field does not jog as 10 becomes 9
                            .foregroundStyle(remaining == 0 ? .red : .secondary)
                            .transition(.opacity)
                            .accessibilityLabel("\(remaining) characters left")
                    }
                    // Clear, inside the field, only while there is something to clear.
                    if !draft.isEmpty && lock == nil {
                        Button { draft = ""; status = .quiet; lastAsked = ""; focused = true } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 17))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    }
                }
                // Drives BOTH transitions in this row: the counter appearing at nine left, and the
                // clear button appearing on the first letter. A `.transition` with nothing animating
                // the change behind it does nothing at all, so without this the counter would pop in
                // rather than fade. Keyed to the two things that actually change, not to `draft`,
                // which would re-run the animation on every keystroke.
                .animation(.smooth(duration: 0.18), value: remaining <= Self.counterAppearsAt)
                .animation(.smooth(duration: 0.18), value: draft.isEmpty)
                // A thin red edge on the field itself while the name cannot be used (owner
                // 2026-10-31): the eye is on the field, not the line under it.
                .listRowBackground(
                    RoundedRectangle(cornerRadius: 26, style: .continuous)
                        .fill(Color(.secondarySystemGroupedBackground))
                        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .strokeBorder(Color.red.opacity(fieldIsWrong ? 0.85 : 0), lineWidth: 1.5))
                        .animation(.smooth(duration: 0.2), value: fieldIsWrong)
                )
            } footer: {
                // The one line that changes. Fixed height so the form does not twitch as it swaps.
                statusLine
                    .animation(.smooth(duration: 0.22), value: status)
            }
            // Given-up names still in their hold: taking one back is allowed while locked.
            if let lock, lock.reason == .hoarding, !lock.takeBack.isEmpty {
                Section("You can still take back:") {
                    ForEach(lock.takeBack, id: \.self) { name in
                        Button { draft = name } label: {
                            HStack {
                                Text("@\(name)").foregroundStyle(.primary)
                                Spacer()
                                if clean.lowercased() == name {
                                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Username")
        .navigationBarTitleDisplayMode(.inline)
        // A tap off the field puts the keys away (owner 2026-11-01).
        .scrollDismissesKeyboard(.interactively)
        .dismissesKeyboardOnTap()
        .toolbar {
            // Owner, 2026-09-25: an ✕ to leave without saving. Always opened as a sheet (both
            // callers wrap it in their own NavigationStack), so there is no Back button to clash with.
            // `sharedBackgroundVisibility(.hidden)`: `CloseXButton` is its own glass circle, and the
            // toolbar item's glass behind it drew a circle in a circle (owner: "duplicate X").
            ToolbarItem(placement: .cancellationAction) {
                CloseXButton { dismiss() }
            }
            .sharedBackgroundVisibility(.hidden)
            if showDone {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { Task { await done() } }
                    .fontWeight(.semibold)
                    // An EMPTY (or too-short) draft was accepted here and only rejected later by
                    // Save, which then failed with a validation message for a field the user was no
                    // longer looking at — and name and bio edits could not be saved at all until a
                    // username was retyped. There is no "remove username" outcome, so block it here
                    // where the field is still on screen (audit).
                    .disabled(claiming || (clean.count < Limits.usernameMinChars && !ownerShortName) || status == .taken)
            }
            }
        }
        // ⚠️ THE FOCUS WAITS FOR THE PRESENTATION TO LAND. Asking for it in `onAppear` means asking
        // while the screen is still arriving, and iOS then animates the keyboard along whatever
        // transition is running rather than raising it from the bottom — which is exactly what the
        // owner photographed. One runloop turn after the sheet has settled, the keyboard rises the
        // ordinary way.
        .onAppear { draft = handle }
        .task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            if lock == nil { focused = true }
        }
        // Asked in parallel with the focus wait; a lock that lands later puts the keys away.
        .task { await refreshLock() }
    }

    /// THE RULES STAY PUT (owner 2026-08-04: they vanished the moment the checker answered).
    ///
    /// They used to be one of the STATES, so the first reply from the server took them off the
    /// screen — exactly while you are typing a name and most likely to need them. They are not a
    /// state, they are the caption for the field.
    ///
    /// ⚠️ THE VERDICT GOES ON TOP, THE RULES UNDER IT (owner 2026-08-22: "plz check available
    /// usernam always make first"). The rules are the same sentence on every screen and every
    /// visit, so once the checker has an answer the answer is the only new thing here — burying it
    /// on the second line makes you read a line you already know before the one you are waiting
    /// for. The rules keep their place as the field's caption; they just stop going first.
    @ViewBuilder private var statusLine: some View {
        VStack(alignment: .leading, spacing: 4) {
            switch status {
            case .quiet:
                EmptyView()
            // One ring the whole time (owner 2026-11-09: "this tool in the username change page
            // also"): it spins while the server is asked, then closes green with a tick drawing in,
            // or red with a cross, the sign-up page's and the channel link page's ring.
            case .checking:
                HStack(spacing: 7) {
                    HandleCheckRing(state: .checking)
                    Text("Checking username…")
                }
                .transition(.opacity)
            case .available(let name):
                HStack(spacing: 7) {
                    HandleCheckRing(state: .free)
                    Text("\(name) is available.")
                }
                .foregroundStyle(.green)
                .transition(.opacity)
            case .taken:
                // Plain and short, no "Sorry" (owner 2026-10-31: read like the big apps).
                HStack(spacing: 7) {
                    HandleCheckRing(state: .taken)
                    Text("This username is taken.")
                }
                .foregroundStyle(.red)
                .transition(.opacity)
                if !suggestions.isEmpty {
                    HStack(spacing: 6) {
                        Text("Free:")
                        ForEach(suggestions, id: \.self) { name in
                            Button { draft = name } label: {
                                Text("@\(name)").font(.footnote.weight(.medium))
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 9).padding(.vertical, 4)
                                    .background(Color(.tertiarySystemFill), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 2)
                    .transition(.opacity)
                }
            case .problem(let why):
                Label(why, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
            Text("Letters, numbers and _ only. \(Limits.usernameMinChars)–\(Limits.usernameMaxChars) characters.")

            // THE LINK, BUILT AS YOU TYPE. The reference app shows a similar line — "This link opens
            // a chat with you:" followed by its own address — which is the thing that makes a username feel like it is worth
            // choosing: it stops being a setting and becomes an address you can hand to somebody.
            //
            // Shown at EVERY state, including while the name is invalid or taken — the reference app does the
            // same, because the line's job is to show what the link WOULD be, not to be a second
            // verdict. The status line at the top of this block is the verdict, and two of them
            // disagreeing on one screen is worse than none.
            //
            // The format is the one the app actually opens: KulanApp routes both
            // https://fariin.com/u/<handle> and kulan://u/<handle>, and fariin.com is in the
            // entitlements. It is written here rather than hardcoded twice — if the path ever moves,
            // it moves in one place.
            //
            // Selectable, not tappable. Copying it is the whole point; opening a chat with yourself
            // is not.
            VStack(alignment: .leading, spacing: 2) {
                Text("This link opens a chat with you:")
                Text(Self.profileLink(for: clean))
                    .foregroundStyle(.tint)
                    .textSelection(.enabled)
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// The public address for a handle. Empty draft shows the bare domain, the way the reference app shows a
    /// bare address before you have typed anything — the shape of the thing you are about to
    /// own, rather than a blank.
    static func profileLink(for handle: String) -> String {
        "https://fariin.com/u/\(handle)"
    }

    /// Debounced availability check. Everything that makes this feel instant instead of chattery is
    /// here: nothing is asked until the name could actually be valid, the same name is never asked
    /// about twice, a newer keystroke cancels the wait, and a stale reply is dropped on arrival.
    private func schedule(_ value: String) {
        token += 1
        if !suggestions.isEmpty { suggestions = [] }
        let mine = token

        guard !unchanged else { status = .quiet; return }
        if let problem = ChatService.handleShapeProblem(value) {
            withAnimation { status = .problem(problem) }
            return
        }
        guard value.count >= Limits.usernameMinChars || ownerShortName else {
            withAnimation { status = .quiet }; return
        }
        guard value != lastAsked else { return }

        withAnimation { status = .checking }
        Task {
            // The pause IS the debounce: a newer keystroke bumps the token, and this reply is then
            // thrown away rather than raced against.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard mine == token else { return }
            lastAsked = value
            do {
                let r = try await ChatService.checkHandleAvailable(value)
                guard mine == token else { return }
                withAnimation {
                    if r.available { status = .available(value) }
                    else if r.reason == "taken" || r.reason == nil { status = .taken }
                    else { status = .problem(r.reason ?? "") }
                }
                if status == .taken { await suggest(for: value, mine) }
            } catch {
                guard mine == token else { return }
                // A failed CHECK is not a failed name: say nothing rather than accuse it of being
                // taken. Done still asks the server, which is the answer that counts.
                withAnimation { status = .quiet }
                lastAsked = ""
            }
        }
    }

    /// Up to three free names close to a taken one, each asked of the server first, so a tap on one
    /// is never met by "taken" again. Few checks: the server allows 40 a minute.
    private func suggest(for value: String, _ mine: Int) async {
        let base = String(value.prefix(Limits.usernameMaxChars - 4))
        var pool: [String] = []
        for _ in 0..<12 where pool.count < 4 {
            let pick = Bool.random() ? "\(base)_\(Int.random(in: 10...99))" : "\(base)\(Int.random(in: 100...999))"
            if ChatService.handleShapeProblem(pick) == nil, !pool.contains(pick) { pool.append(pick) }
        }
        var free: [String] = []
        await withTaskGroup(of: String?.self) { g in
            for n in pool {
                g.addTask { (try? await ChatService.checkHandleAvailable(n))?.available == true ? n : nil }
            }
            for await n in g { if let n { free.append(n) } }
        }
        guard mine == token else { return }
        withAnimation(.smooth(duration: 0.2)) { suggestions = Array(free.prefix(3)) }
    }

    /// Done CLAIMS it on the server. The check above is a courtesy; this is the decision, and it is
    /// the only thing that can actually make the name yours.
    private func done() async {
        let value = clean
        // @v passes too (owner, 2026-10-07: Done did nothing on @V; same fix as the ship branch).
        guard value.count >= Limits.usernameMinChars || ownerShortName else { return }
        if unchanged { dismiss(); return }
        claiming = true
        do {
            try await ChatService.claimHandle(value)
            handle = value
            // THE CLAIM CHANGED THE SERVER; NOTHING TOLD THE APP (owner 2026-08-04: "when i click
            // done save is not working… new name never appearing").
            //
            // It saved every time. `claimUsername` writes handle and handleLower on the user
            // document inside its transaction, and the logs show it returning clean. But this screen
            // claimed the name DIRECTLY and then only wrote the binding, so `ProfileStore.me` still
            // held the profile it read when the app started — and every place that shows your
            // @name reads that. Save worked; the app just went on displaying the old answer, which
            // is indistinguishable from it not having worked.
            await ProfileStore.shared.refreshMe()
            claiming = false
            dismiss()
        } catch {
            claiming = false
            let msg = (error as NSError).localizedDescription
            withAnimation { status = msg.lowercased().contains("taken") ? .taken : .problem(msg) }
            // The refusal may be the limit: ask again so the page shows the lock line instead
            // (spec step 3). A lock clears the red line; the lock line says it plainly.
            await refreshLock()
        }
    }
}

// Connect an email + password login to the CURRENT account (Account > Sign-in Methods).
// Not a sign-up: it attaches another way into the account you're already in.
struct ConnectEmailView: View {
    /// Throws on failure; the sheet shows the message and stays open so the user can fix it.
    var onConnect: (String, String) async throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    private var canSubmit: Bool {
        email.contains("@") && password.count >= 6 && !busy
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    // "Email", not "you@example.com". Unlike the two auth screens this row has no
                    // label above it, so the placeholder IS the label here and cannot just be
                    // emptied — that would leave a blank row with nothing saying what goes in it.
                    // The word does the labelling job the fake address was pretending to do.
                    TextField("Email", text: $email)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focused)
                    SecureField("At least 6 characters", text: $password)
                        .textContentType(.newPassword)
                } header: {
                    Text("Email login")
                } footer: {
                    Text("You'll be able to log into this same account with this email and password.")
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Connect Email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CloseXToolbarItem(placement: .cancellationAction) { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    if busy {
                        ProgressView()
                    } else {
                        Button("Connect") {
                            busy = true; error = nil
                            Task {
                                do {
                                    try await onConnect(email.trimmingCharacters(in: .whitespaces), password)
                                    dismiss()
                                } catch {
                                    self.error = AuthService.plainMessage(error)
                                }
                                busy = false
                            }
                        }
                        .fontWeight(.semibold)
                        .disabled(!canSubmit)
                    }
                }
            }
            .onAppear { focused = true }
        }
    }
}
