import SwiftUI
import FirebaseAuth
import FirebaseFirestore

// Modern-style profile screen: hero avatar, quick-action tiles, bio card, and a
// shared-media card. Real where the data exists (name/@handle, mute, block, clear,
// shared media, bio); honest "coming soon" for features not built yet (calls live
// on a separate branch; in-chat search isn't built). No fabricated data — the title
// is the @handle (Fariin has no phone numbers).
// Where this profile was opened from — the action row + a call-log card adapt to it.
// From a chat: you're already chatting, so offer Search (not Message). From the Calls
// tab: offer Message (jump into the chat) + show the recent call with this person.
// story: no chat underneath → no Search, no Wallpaper.
// member (owner 2026-11-11): a person opened from a group/channel (members, followers, comments).
// Everything as .calls except the last-call card, which only a call row opens, as in the reference app.
enum ProfileSource { case chat, calls, story, member }

/// Carries the header's scroll position out to the nav bar. A preference rather than a shared
/// observable: it is per-screen state that must die with the screen, and two profiles pushed on top
/// of each other must never read each other's offset.
private struct HeroOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Where the poster is on screen, kept OUTSIDE SwiftUI's change tracking (owner 2026-10-18, scroll
/// lag). A plain class held by @State: same box for the life of the page, and writing into it
/// redraws nothing. Read only when the photo viewer opens, which is a redraw of its own.
private final class PosterRectBox {
    var photo: CGRect = .zero
    var art: CGRect = .zero
}

struct ContactInfoView: View {
    let cid: String
    let name: String
    let photoUrl: String?
    /// Their TALL header crop, if they have one and this entry point knows it. nil FALLS BACK to the
    /// avatar, which the header centre-crops — so a profile opened from Calls or a story still gets a
    /// poster, and so does everyone who set their photo before two crops existed.
    var posterUrl: String? = nil
    var source: ProfileSource = .chat
    var isSelf: Bool = false   // your OWN profile (opened from your own story) → no call-yourself buttons
    /// ⛔ A BACK CHEVRON AT THE TOP LEFT — owner 2026-10-16: opened from a story this page is the
    /// root of a sheet, so the slot was empty and the only way back was the drag. The story viewer
    /// passes true; a pushed profile keeps the system's own back button.
    var showsBack: Bool = false
    /// ⛔ PREVIEW: MY OWN PROFILE, DRAWN THE WAY EVERYBODY ELSE SEES IT (owner, 2026-08-20).
    ///
    /// Deliberately NOT `isSelf`. That flag strips the page down — no settings card, no danger card,
    /// no story — because it is for looking at your own page as yourself. A preview has to keep all
    /// of it: the point is to see the layout and the colour a stranger gets, and the colour is
    /// extracted from the photograph, so a stripped page would answer the wrong question.
    ///
    /// What it changes is that nothing here can be ACTED on — see `isPreview`. Everything is the
    /// real screen, so it can never drift from what it is previewing; it simply cannot be used.
    var previewUid: String? = nil
    /// Audit 2026-11-26 (A34): this page sits on its own 1:1 chat (pushed from that ThreadView), so
    /// the gallery's Go to Chat pops back to it. False everywhere else (Calls, a story, a group
    /// member, Glow, visitors, followers): Go to Chat opens the chat inside this page instead.
    var underItsChat: Bool = false
    var onSearch: () -> Void = {}   // "search" tile → pop back to the chat and open in-chat search
    /// Non-nil only when this page is the chat's side panel on a wide window (`ThreadView`'s
    /// `.inspector`). There it is the root of the panel's own stack, so `dismiss()` would do nothing:
    /// every close below calls this instead, the leading slot gets an X, and the tab bar is left
    /// alone. Nil on every iPhone, where all of that is exactly as before.
    var onClosePanel: (() -> Void)? = nil
    private var inPanel: Bool { onClosePanel != nil }
    /// Close the page: the side panel when it is one, else the usual pop.
    private func closePage() {
        if let onClosePanel { onClosePanel() } else { dismiss() }
    }

    /// THE HEADER'S SHAPE, DECIDED ONCE, BEFORE THE FIRST FRAME, AND NEVER AGAIN.
    ///
    /// Latched in `init` on purpose. Every input that used to decide this arrived at its own moment —
    /// a download finishing, a users document landing, a privacy map filling in — and each one could
    /// rearrange the page under the reader (owner, 2026-08-03: "no flickering, switching, or delayed
    /// updates. This is one of the most important parts of my app"). A photo that changes while you
    /// are looking still updates the PICTURE, because that is just an image swapping inside a frame
    /// that stays where it is; what cannot change is which layout you are looking at. The next time
    /// this page is opened it is built again, from an index the visit itself has corrected.
    ///
    /// [ProfilePhotoIndex] holds the whole rule and the reasons behind it.
    @State private var headerFacts: ProfilePhotoIndex.Header

    /// This person's photo as the live 1:1 conversation mirror has it right now.
    private var liveMirrorPhoto: String? {
        ConversationsRepository.shared.conversations.first { $0.id == cid && !$0.isGroup }?.photos[otherUid]
    }

    init(cid: String, name: String, photoUrl: String?, posterUrl: String? = nil,
         source: ProfileSource = .chat, isSelf: Bool = false, showsBack: Bool = false,
         previewUid: String? = nil, underItsChat: Bool = false,
         onSearch: @escaping () -> Void = {}, onClosePanel: (() -> Void)? = nil) {
        self.previewUid = previewUid
        self.underItsChat = underItsChat
        self.cid = cid
        self.name = name
        self.photoUrl = photoUrl
        self.posterUrl = posterUrl
        self.source = source
        self.isSelf = isSelf
        self.showsBack = showsBack
        self.onSearch = onSearch
        self.onClosePanel = onClosePanel
        let me = AuthService.shared.uid ?? ""
        let other = previewUid ?? (cid.split(separator: "_").map(String.init).first { $0 != me } ?? "")
        // The @handle, bio and LINK PILLS on the first frame when this run already read the profile
        // (owner 2026-11-20: the link pill came in late and pushed the page). The load still
        // re-reads and corrects them.
        if let k = isSelf ? ProfileStore.shared.me : ProfileStore.shared.known(other) {
            _handle = State(initialValue: k.handle)
            _about = State(initialValue: k.about)
            _links = State(initialValue: k.links)
            // With the person's privacy too, or a bio they hide from me would show on the first frame.
            _targetPrivacy = State(initialValue: k.privacy)
        }
        // PREFER THE CONVERSATION'S OWN COPY over the url this screen was pushed with. Both are
        // mirrors, but not equally fresh: the conversation's is rewritten by the same operation that
        // writes the users document, while a call record keeps the photo somebody had at the time of
        // the call and a story group keeps the one they had when they posted. Those two are how a
        // deleted photo survives, and this is a synchronous read of a repository the app already
        // keeps live. The passed-in url still answers when there is no conversation yet.
        // When there IS a conversation its answer is used whole, including "no photo" — that is the
        // half a stale call record gets wrong.
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid && !$0.isGroup }
        _headerFacts = State(initialValue: ProfilePhotoIndex.header(
            uid: other,
            fallbackPhoto: conv.map { $0.photoUrl(for: me) } ?? photoUrl,
            fallbackPoster: conv.map { $0.posterUrl(for: me) } ?? posterUrl,
            iAmContact: PrivacyPrefs.mayViewPhotoOf(other)))
        // MUTE AND BLOCK ON FRAME ONE TOO: the live conversation and my block list already know
        // both, so the Mute tile, the Sounds row and the bottom card no longer draw "not muted, not
        // blocked" and then flip when load()'s read lands. That read still runs and corrects them.
        if !isSelf, previewUid == nil {
            if let conv, !me.isEmpty {
                let until = conv.mutedBy[me] ?? 0
                _muted = State(initialValue: until > Date().timeIntervalSince1970 * 1000)
                _mutedUntil = State(initialValue: until)
            }
            if !other.isEmpty { _blocked = State(initialValue: BlockList.snapshot.contains(other)) }
        }

        // THE STORY IS KNOWN ON FRAME ONE TOO, for exactly the reason the photo is.
        //
        // `publicStory` was plain @State starting at nil and first filled inside `.task`, which runs
        // AFTER the first frame. So the toolbar's story stack was absent on open EVERY time — even
        // when the answer was already sitting in memory — and then appeared. The owner's words:
        // "system figuer out in front of me if this user has story and how many, and then draw in
        // front of me". That is the same failure `ProfilePhotoIndex` was built to end for the photo,
        // and the same fix applies: read the fact synchronously and latch it before anything draws.
        //
        // `StoriesRepository.others` is the very list the stories row is already drawing from, so
        // this is a read of live memory, not a fetch. The `.task` below still refreshes from the
        // server, but it can only REPLACE a group now, never conjure one out of nothing while
        // somebody is looking at the bar.
        let optedOut = UserDefaults.standard.bool(forKey: "storiesOptedOut")
        // A preview reads MY OWN group: `others` is everybody but me, so it would always answer nil
        // and the preview would claim I have no story while my ring is on the row behind it.
        _publicStory = State(initialValue: {
            if isSelf || optedOut { return nil }
            if previewUid != nil {
                let mine = StoriesRepository.shared.mine
                return (mine?.stories.isEmpty == false) ? mine : nil
            }
            return StoriesRepository.shared.others.first { $0.authorUid == other && !$0.stories.isEmpty }
        }())
    }

    @State private var handle = ""
    @State private var about = ""
    /// ⛔ THEIR PROFILE LINKS — owner, 2026-09-11. Held beside `about` and filled by the same three
    /// paths (my own record, the local cache, the server fetch), because they are drawn on the same
    /// line of the hero and arriving a moment later would shove the action circles down.
    @State private var links: [ProfileLink] = []
    @State private var targetPrivacy: [String: String] = [:]   // their audience map (users doc)
    /// The glow relationship, for the Glow button and its menu entry. `@Observable`, so a plain
    /// property observes it — see the note on `GlowService`.
    private var glow = GlowService.shared
    /// The explainer that stands in front of GIVING a glow — see `glowActionButton`.
    @State private var showGlowIntro = false
    @State private var muted = false
    @State private var mutedUntil: Double = 0   // millis; drives the "Muted until <time>" menu header
    @State private var blocked = false
    @State private var loaded = false
    @State private var media: [Message] = []
    /// How much media this chat had last time we looked (disk-backed). Decides on the very first
    /// frame whether the All Media section exists at all — see ChatService.SharedMediaPresence.
    @State private var mediaHint = 0
    @State private var viewerImage: Message?
    @State private var viewerVideo: Message?   // videos get the PLAYER — the image viewer spun forever
    @State private var showClear = false
    @State private var exportingChat = false
    /// Export Chat is hidden from the profile menu (owner 2026-09-30). Flip to bring it back.
    private static let showExportChat = false
    @State private var chatExportFile: ExportFile?
    @State private var chatExportError: String?
    @State private var showBlock = false
    @State private var showReport = false
    @State private var reportTarget: ReportTarget?   // the report sheet (2026-11-08)
    /// The Delete Chat confirmation on a blocked person's page. Deleting a conversation cannot be
    /// undone from here, so it asks first, the same way the chat list's own delete does.
    @State private var showDeleteChat = false
    /// The server refused an unblock (the row has flipped back).
    @State private var unblockFailed = false
    /// The server refused a block, from any of the three block doors (the row has flipped back).
    @State private var blockFailed = false
    @State private var confirmUnblock = false
    /// CHAT PIN + REMOVE FRIEND — owner's spec, 2026-09-11. The prompt is his fourth screenshot
    /// ("doesn't follow you. If you know their X Number you can message them now", Not Now / Use);
    /// the sheet is his third; the remove confirm is §23.
    @State private var showPinPrompt = false
    @State private var showPinEntry = false
    @State private var showShare = false
    @State private var showGift = false   // Fariin Plus gift sheet (see `showsGift`)
    /// What the share sheet said it did, shown briefly after it closes. Empty = nothing to say.
    @State private var shareToast = ""
    @State private var shareToastShown = false
    /// 2026-09-24 fix-all #196: a glow give/remove the server refused. GlowService already rolls
    /// the button back; this says why it moved back instead of leaving it silent.
    @State private var glowWriteFailed = false
    @State private var openChat = false
    /// The chat's bar is being held (`ChatHeaderView.onPullDown`): the sheet may be dragged away.
    @State private var chatBarHeld = false
    @State private var showAllMedia = false
    @State private var showVerify = false
    @State private var showDisappear = false
    @State private var showRestricted = false
    /// Restricted chat on, read live from the chat list.
    private var chatRestricted: Bool {
        ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.isRestricted ?? false
    }
    @State private var disappearSeconds = 0
    @State private var showRename = false
    @State private var showSounds = false
    @State private var localName: String?       // local custom name (Edit) — device-only, never sent
    // NOTES CARD. Both flags are plain @State on a view that is rebuilt on every push, which is
    // exactly the owner's rule: leave to the chat, come back, and the note is collapsed again.
    @State private var noteExpanded = false
    @State private var noteWidth: CGFloat = 0   // real rendered width; drives the More test
    @State private var showAddGroup = false
    /// Groups in Common shows at most `groupsShown` rows here; "See All" opens the whole list in a
    /// sheet, the way the group page's Members See All does, so the profile never grows (owner
    /// 2026-10-24: 40 shared groups meant scrolling past all of them to reach Block and Report).
    @State private var showAllGroups = false
    private let groupsShown = 6
    /// A group picked in the sheet, opened once the sheet has gone.
    @State private var pendingGroup: Conversation?
    @State private var openGroup: Conversation?
    @State private var showProfilePhoto = false   // tap the hero avatar → in-place photo morph
    /// ⛔ THE CHROME'S OWN FLAG, AND IT IS NOT `showProfilePhoto`. That one has to stay true until the
    /// very last frame, because it is what hides the header photo the viewer is standing in for — a
    /// handoff, which must be instant or you see two copies or none. The chrome is a different
    /// question: Edit, the back chevron and the story badge have nothing to hand over, and gating
    /// them on the handoff meant they all reappeared in one step after the picture had already
    /// landed. This one drops as soon as a close BEGINS, so they fade in over the collapse.
    @State private var chromeHiddenForPhoto = false
    @State private var photoCloseTick = 0         // toolbar X → viewer close (see ProfilePhotoViewer.closeSignal)
    // A REAL photo is on screen (not the letter fallback). The tap gate used to be "url isn't
    // empty", which is a different thing: a removed or stale url still shows the letter, and
    // tapping it opened an empty grey circle (owner's screenshot).
    @State private var heroHasPhoto = false
    /// Live scroll position of the header, fed by HeroOffsetKey. Drives `collapse`.
    @State private var heroOffset: CGFloat = 0
    @State private var avatarFrame: CGRect = .zero   // hero avatar's global frame — the morph's start/end
    /// ⛔ NOT @State ANY MORE — owner 2026-10-18, "profile lags when scrolling". Both rects are
    /// global frames, so they change on EVERY frame of a scroll, and as @State each write re-ran this
    /// whole page's body (and the poster's, shader and all) sixty times a second. They live in a
    /// plain box now: nothing redraws when they move. The one thing the bar needs from them is a
    /// yes/no, kept in `photoUnderBarFlag` and written only when it flips.
    @State private var posterRects = PosterRectBox()
    @State private var photoUnderBarFlag = true   // `.zero` counted as "under" before; same start
    private var posterRect: CGRect { posterRects.photo }    // poster photo's global square
    /// ⚠️ WHERE THE PICTURE IS REALLY DRAWN, which is a quarter taller than that square and is the
    /// rect the full-screen viewer must fly out of. Growing out of the square meant the viewer's
    /// first frame was a DIFFERENT CROP of the same photo (`scaledToFill` shows less width in a 1:1
    /// box than in a 4:5 one), which is the small jump he has reported on opening AND on closing.
    private var posterArtRect: CGRect { posterRects.art }
    @AppStorage(ProfileLayoutStyle.storageKey) private var profileLayout = ProfileLayoutStyle.modern.rawValue
    @State private var publicStory: StoryGroup?    // their active "Everyone" story, shown as a ring here
    /// Bumped by `refreshStorySeen` (the viewer closed), so the hero ring re-reads the seen flags.
    @State private var storySeenTick = 0
    /// Their story, from whichever of this screen's two circles was tapped: the hero avatar's ring or
    /// the toolbar's story stack. Both are circles, so both land the story back as a circle.
    ///
    /// `deliveredToMe: false` — a profile story was found by looking somebody up, not by them
    /// choosing an audience I am in, so the reply bar stays off. That is the same rule the old cover
    /// followed by leaving the flag at its default; it is written down now because the door asks.
    private func openProfileStory(_ g: StoryGroup, from key: String) {
        StoryDoor.open(g, from: key, onClosed: { refreshStorySeen() })
    }

    // Same zoom hero as everywhere else: the viewer grows out of the tapped thumbnail and the
    // drag-down close shrinks back into it.
    // (`mediaNS` is gone with the zoom transition it fed. Both of this screen's story circles
    // register rects with `MediaOpenRects` now — that is what the flight reads.)
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss

    // MARK: The adaptive theme, taken off this person's photo

    /// The colour read out of their photograph, and everything the page derives from it. nil only
    /// while the very first reading is in flight.
    @State private var photoPalette: ProfilePalette?

    /// ⚠️ THE PAGE IS NEVER HALF-COLOURED. If the photo has not been read yet — still downloading,
    /// a cold launch, no signal — the header is showing the person's letter on their own two-colour
    /// gradient, so the page takes ITS colour from that gradient and the screen is one thing.
    ///
    /// This is a fix for a real report (owner, 2026-08-19): a bright orange letter avatar at the top
    /// of the page and black cards under it, because the page had nothing to read and fell back to
    /// the system colour. When the photograph does land, the palette changes and the page washes.
    ///
    /// ⚠️ THE ORDER IS THE FIX FOR "IT OPENS IN THE WRONG COLOUR". The photo's own reading comes
    /// first and it is asked for SYNCHRONOUSLY (`warm`), because the bitmap is already decoded by
    /// the time this page is built — the header seeds itself from the same cache in its own
    /// initialiser. Reaching the letter gradient before trying that is what put a pink page under a
    /// blue photograph for the whole push animation.
    /// ⛔ THE NAME'S COLOUR IS FOR SOMEBODY WITH NO PHOTOGRAPH, AND IT WAS BEING USED FOR
    /// EVERYBODY WHOSE PHOTOGRAPH HAD NOT BEEN READ YET.
    ///
    /// That is the purple page under the dark green picture in his screenshot (2026-08-20). Nothing
    /// was stale about it: `forName` is a deterministic colour per NAME, and it sat at the end of
    /// this chain with no condition on it, so a profile whose new photo had not been sampled yet
    /// wore a colour that has nothing to do with the picture on top of it.
    ///
    /// ⚠️ THE ROUND AVATAR RESCUES ALMOST EVERY CASE, and it is the same photograph. The poster is
    /// a separate, larger file, so a NEW picture misses the cache here while the small copy of it is
    /// already decoded — the chat list drew it. `warm` reads a cached image on the calling thread,
    /// so asking the avatar's url costs nothing and answers on the first frame with the true
    /// colours.
    ///
    /// With neither copy in hand there is no honest colour, so this says so. `ProfileAdaptiveBackdrop`
    /// holds the plain page colour and washes into the reading when it lands — which is what it was
    /// written for. A wash from neutral is the right kind of wrong; a confident purple is not.
    private var palette: ProfilePalette? {
        if let photoPalette { return photoPalette }
        if let warm = ProfilePalette.warm(url: gatedPosterUrl) { return warm }
        if let fromAvatar = ProfilePalette.warm(url: gatedPhotoUrl) { return fromAvatar }
        let hasPhotograph = gatedPosterUrl?.isEmpty == false || gatedPhotoUrl?.isEmpty == false
        return hasPhotograph ? nil : ProfilePalette.forName(shownName)
    }

    /// ⛔ THE LINK PILL TAKES THE PHOTO'S COLOUR ONLY — owner, 2026-09-25: with no profile picture the
    /// pill came out red. `palette` falls back to a colour picked from the NAME when there is no
    /// photograph, which is right for the page wash and wrong for a pill: it reads as an alert. No
    /// photo is plain glass, which is what the pill's own note always said it should be.
    private var linkTint: Color? {
        let hasPhotograph = gatedPosterUrl?.isEmpty == false || gatedPhotoUrl?.isEmpty == false
        return hasPhotograph ? palette.map { Color(uiColor: $0.card) } : nil
    }

    /// The adaptive page is a POSTER idea: the photograph runs off the top of the screen and the
    /// colour it dissolves into is the page. Somebody on the classic circle header has no such
    /// photograph, so they keep the ordinary background.
    private var useAdaptive: Bool { useModernHeader && palette != nil }

    /// The colour the header's photo dissolves into. It is the page's own colour, read from the same
    /// property the page reads — the only reason the join cannot show.
    private var posterFadeInto: Color {
        guard useAdaptive, let palette else { return pageBackground }
        return Color(uiColor: palette.page)
    }

    private func loadPalette() async {
        // The warm answer first and WITHOUT an await: an await here would give up the frame even on
        // a hit, and the frame is the whole complaint.
        if let warm = ProfilePalette.warm(url: gatedPosterUrl) { photoPalette = warm; return }
        photoPalette = await ProfilePalette.resolve(url: gatedPosterUrl)
    }

    // The name shown here reflects a local rename (Edit) if one exists, else the passed-in name. Read
    // the observable store DIRECTLY (not the async-loaded @State), so the nickname shows immediately —
    // no 2s flash of the old name on open.
    /// Every story in their group already watched → the ring goes grey instead of coloured, same rule
    /// as the chat list and the stories row.
    private var storyAllSeen: Bool {
        let _ = storySeenTick
        guard let g = publicStory, !g.stories.isEmpty else { return false }
        return !StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt).contains(false)
    }

    /// Re-seed from the repository after the viewer closes: markSeenLocally advanced the group's
    /// watermark there, and reassigning `publicStory` is what re-evaluates the ring.
    private func refreshStorySeen() {
        // A person not in the stories list (e.g. a chat with no messages yet) is never found
        // below, so the rings are also told directly (owner 2026-11-05).
        storySeenTick &+= 1
        if let known = StoriesRepository.shared.others.first(where: { $0.authorUid == otherUid }),
           !known.stories.isEmpty {
            publicStory = known
        }
    }

    private var shownName: String { ContactNames.shared.name(for: otherUid) ?? name }

    private var layoutStyle: ProfileLayoutStyle { ProfileLayoutStyle.resolved(profileLayout) }

    /// A poster needs a picture: somebody with no photo keeps the classic circle and its own empty
    /// state, rather than a header of flat colour pretending to be a portrait.
    ///
    /// One reader of one latched fact. No cache probe, no download report, nothing that can answer
    /// later than the first frame — see `headerFacts`.
    private var useModernHeader: Bool { layoutStyle == .modern && headerFacts.hasPhoto }

    /// Whether anything on this header sits on a PHOTOGRAPH. The round actions and the wash behind
    /// the classic circle both belong to a picture; with no picture they are a white glyph on a
    /// white page and a colour from nowhere. See `PosterActionIcon.onPhoto` and `heroBackdrop`.
    private var hasPhotoHeader: Bool { headerFacts.hasPhoto }

    /// Chrome sitting on the photo: white on a dark picture, near-black on a pale one. Reads the
    /// sampling the poster already did, so nothing is measured twice.
    private var toolbarOnPhoto: Color {
        (PosterTone.cached(for: gatedPhotoUrl)?.topPrefersDarkText ?? false) ? Color.black.opacity(0.88) : .white
    }

    /// Bottom of the navigation bar in screen coordinates. From the window, because the page's own
    /// safe-area reading is the scroll view's, not the screen's.
    private var barBottom: CGFloat {
        (UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
            .max() ?? 59) + 44
    }

    /// Is the photo still behind the bar? `.zero` counts as yes: the poster has not reported its
    /// rect on the very first frame, and it always opens with the photo at the top — reading that
    /// as "no" would flash a bar background over the photo for one frame.
    private var photoUnderBar: Bool {
        guard useModernHeader else { return false }
        return photoUnderBarFlag
    }

    /// The poster's square moved. Stored without a redraw; the bar flag is written only on a flip.
    private func notePosterRect(_ r: CGRect) {
        posterRects.photo = r
        let under = r == .zero || r.maxY > barBottom
        if under != photoUnderBarFlag { photoUnderBarFlag = under }
    }

    /// The rect the photo viewer grows out of and shrinks back into. The artwork's real frame
    /// when it has been measured, the reserved square only until then (frame one of a fresh page,
    /// where nothing is tappable yet anyway).
    private var posterFlightRect: CGRect { posterArtRect == .zero ? posterRect : posterArtRect }

    private var dark: Bool { scheme == .dark }
    // Native grouped-list card color: WHITE in light, 0x1C1C1E in dark — the exact
    // fill iOS Settings uses for its rows. It sits on `pageBackground` (grey/black) so
    // the cards pop, instead of the old flat grey-on-white look.
    private var cardColor: Color { Color(uiColor: .secondarySystemGroupedBackground) }
    // The grouped-list page behind the cards (light grey / true black), like Settings.
    private var pageBackground: Color { Color(uiColor: .systemGroupedBackground) }
    private var otherUid: String {
        // In preview there is no conversation to read a partner out of: the person being looked at
        // is me. See `previewUid`.
        if let previewUid { return previewUid }
        let me = AuthService.shared.uid ?? ""
        return cid.split(separator: "_").map(String.init).first { $0 != me } ?? ""
    }

    /// I hid this person's stories (`StoryPrefs`); the tick redraws the menu after Show Stories.
    private var storiesHidden: Bool {
        _ = StoryHiddenState.shared.tick
        return !isSelf && !isPreview && cid.contains("_") && !otherUid.isEmpty
            && otherUid != AuthService.shared.uid && StoryPrefs.isHidden(otherUid)
    }

    /// Am I looking at my own profile as somebody else would see it?
    private var isPreview: Bool { previewUid != nil }
    /// "Gift Fariin Plus" (feature `gifts`, owner 2026-11-19): the row and the ••• item. Only while
    /// Plus is visible to this account and gifts are not "off"; never on my own profile, a preview,
    /// or someone I have blocked. The server checks it all again (and whether they may get Plus).
    private var showsGift: Bool {
        !isSelf && !isPreview && !blocked && cid.contains("_") && !otherUid.isEmpty
            && otherUid != AuthService.shared.uid && PlusStore.shared.giftsShown
    }
    /// An open 1:1 with them — the app's one meaning of "friend" (spec §3).
    private var isFriend: Bool { MessageRequests.isFriend(otherUid) }

    /// THEY opened this chat with MY key — `acceptedBy` is the uid that typed it, so this is exact
    /// whether the conversation already existed or was created by the grant. See the row (audit S4).
    private var reachedMeWithMyKey: Bool {
        guard !isSelf, !isPreview,
              let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }),
              !c.isGroup else { return false }
        return c.acceptedVia == "pin" && c.acceptedBy == otherUid
    }
    /// The Message button. Friends and Everyone accounts open the chat; a My Friends account we are
    /// not friends with gets the prompt instead (his fourth screenshot), because the thread behind
    /// it could only show a locked bar — better to ask the one useful question here.
    /// ⛔ FROM A STORY, THE CHAT OPENS IN CHATS, NOT INSIDE THIS SHEET — owner, 2026-10-11: "open a
    /// story, tap the profile, tap Message, and I can't close the chat; scrolling down does nothing".
    /// Inside the sheet the chat's "read older" drag and the sheet's "drag to close" are the same
    /// gesture, so one of them always lost (2026-08-18 gave it to the list and disabled the
    /// dismiss). The way out is to not open it there: the app's own route (`AppRouter`, what a
    /// notification tap uses) takes the story viewer and this sheet away, switches to Chats and
    /// opens the chat full screen, where both scrolling and Back work normally. Every other source
    /// still pushes inside the profile, unchanged.
    /// ⛔ THE CHAT IS CREATED BEFORE IT OPENS (owner, 2026-10-12: from a reposted story's original
    /// author, Message, the first "Hi" failed, Retry sent it, and the header said "User"). This
    /// button only navigated. With no chat document yet, the first send had to create one itself,
    /// and the send's seed is `users` + the request stamp only: no `names`, no `photos`, no badge
    /// seeds, so the title fell back to "User" for good. `openConversation` is the one write that
    /// creates a 1:1 whole, and the rules are written assuming every route into a chat runs it
    /// first; `ProfileCardDoor` (a username link) already does. A chat that already exists opens
    /// at once, as before.
    /// Audit 2026-11-26 (A34): the gallery's Go to Chat with no chat underneath. The gallery goes
    /// without animation, then the chat opens inside this page (`goToChat`, so a chat that does not
    /// exist yet is made first) at that message: the new ThreadView takes `pendingMessageId` as it
    /// opens. Back returns here. An id nobody takes is cleared after 10 s, as ChannelPostLink does.
    private func openChatFromGallery(at mid: String) {
        let r = AppRouter.shared
        r.pendingMessageId = mid
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            if AppRouter.shared.pendingMessageId == mid { AppRouter.shared.pendingMessageId = nil }
        }
        var t = Transaction(); t.disablesAnimations = true
        withTransaction(t) { showAllMedia = false }
        // One destination change per update: the push waits for the pop to land.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !showAllMedia else { return }
            goToChat()
        }
    }

    private var galleryGoToChat: ((String) -> Void)? {
        guard !underItsChat, !isSelf, !isPreview else { return nil }
        return { mid in openChatFromGallery(at: mid) }
    }

    private func goToChat() {
        // ⛔ 2026-10-16, REVERSES 10-11 ON HIS WORD: from a story the chat opens INSIDE this sheet
        // again ("open a sheet like the profile, not a full page, exactly like the reference app").
        // The 10-11 reason was the drag conflict (reading older messages vs closing the sheet). It is
        // answered the reference app's way: the sheet's own drag stays off while the chat is up
        // (`interactiveDismissDisabled(openChat)`), the list scrolls freely, and the chat's HEADER
        // is the handle that pulls the whole sheet away (`chatSheetPullDown` below). Back returns
        // to this profile.
        let open: () -> Void = { openChat = true }
        guard !isSelf, !isPreview, !otherUid.isEmpty else { open(); return }
        if let existing = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }) {
            open()
            // A chat born the old way (by a send) has no name for the other person and reads
            // "User"; the same write fills it in, in the background.
            if existing.names[otherUid] == nil {
                let other = otherUid
                Task { await ChatService.openConversation(uid: other) }
            }
            return
        }
        Task { @MainActor in
            await ChatService.openConversation(uid: otherUid)
            open()
        }
    }

    private func tapMessage() {
        let audience = Audience(rawValue: targetPrivacy["messages"] ?? "") ?? .everyone
        // owner 2026-10-18: not while the admin panel has their Chat Key requirement off or the key
        // hidden (MsgPolicy); the chat then simply opens with a composer.
        if audience == .contacts && !isFriend && MsgPolicy.shared.chatKeyRequired(for: otherUid) {
            // Owner decision 2026-10-10: the Chat Key prompt only for someone who HAS a key; with
            // none, the chat opens on its "can't message" notice (no key button there either).
            if let known = ChatPin.cachedKeyExists(uid: otherUid) {
                if known { showPinPrompt = true } else { goToChat() }
            } else {
                Task { @MainActor in
                    if await ChatPin.keyExists(uid: otherUid) == true { showPinPrompt = true } else { goToChat() }
                }
            }
        } else {
            goToChat()
        }
    }

    // Split into layers so the type-checker doesn't time out on one giant modifier chain.
    var body: some View {
        withAlerts
            // In-place viewer (the reference app model, user request): the photo grows OUT of the avatar
            // circle and closes back INTO it — never a page. An overlay (not a cover) so the
            // profile stays visible behind and the drag can melt the white away.
            .overlay {
                if showProfilePhoto {
                    // The modern header flies out of the POSTER square and keeps the photo's own
                    // shape when it lands; the classic one keeps the circle it has always grown out
                    // of. Same machinery either way — only the start rect and the final shape differ.
                    // Opens whichever image the header is showing, so the photo that flies out is the
                    // one that was on screen rather than a different crop of it.
                    ProfilePhotoViewer(name: shownName,
                                       photoUrl: (useModernHeader ? gatedPosterUrl : gatedPhotoUrl) ?? "",
                                       sourceFrame: useModernHeader ? posterFlightRect : avatarFrame,
                                       poster: useModernHeader,
                                       // The classic circle opens as the whole, square photo (owner 2026-11-13).
                                       landsSquare: !useModernHeader,
                                       closeSignal: photoCloseTick,
                                       // The chrome comes back WITH the collapse, not after it.
                                       onClosingBegan: {
                                           withAnimation(.easeOut(duration: 0.28)) {
                                               chromeHiddenForPhoto = false
                                           }
                                       },
                                       isPresented: $showProfilePhoto)
                        // THE VIEWER OWNS THE WHOLE SCREEN. Without this the overlay is the page's
                        // frame, which stops below the status bar, and the viewer's chrome was being
                        // drawn up into the safe area by ignoring it one layer further in — drawn
                        // outside the frame it belongs to, which is a reliable way to get something
                        // you can see and cannot press. The viewer's own comment already claimed the
                        // container did this; now it actually does.
                        .ignoresSafeArea()
                }
            }
    }

    @ViewBuilder private var sections: some View {
        // The extra .padding(.top, 8) on each block below + the container's 20 = the reference app's ~28pt
        // section rhythm (owner's circled side-by-side: ours sat tight and uneven against theirs).
        if useModernHeader {
            // One block, not two: the poster owns the name AND the round actions, because both sit
            // on the wash it draws and neither can be positioned without knowing where the photo
            // ends.
            posterHeader
        } else {
            hero
            // The SAME row the poster shows. Someone with no photo keeps the round avatar above it,
            // but there is no reason their actions should be labelled pills while everyone else's
            // are glass circles — that is two designs in one app for no reason (owner's screenshot).
            glassActions
        }
        if source == .calls, lastCall != nil { callLogCard }
        notesCard.padding(.top, 8)   // between the tiles and the settings card (owner's screenshot)
        // Fariin Plus gift (approved look "12 GIFT"): its own card under the person's details.
        if showsGift { giftCard.padding(.top, 8) }
        if !isSelf { settingsCard.padding(.top, 8).allowsHitTesting(!isPreview) }
        // Reserved on the FIRST frame from the remembered count, so the page never shifts when the
        // real media arrives. No media ever sent → mediaHint is 0 and nothing is drawn, ever.
        //
        // ⚠️ NO `sectionHeader` HERE ANY MORE. The heading moved INSIDE the card in his 2026-09-05
        // concept, so this is now a plain card and takes the plain card's 8pt run-up — the same one
        // Notes and Settings above it use — instead of the taller inset a headed section gets. The
        // Groups section below still has its title outside its card and still gets the 12.
        if !media.isEmpty || mediaHint > 0, !ProfileTabsGate.isOn {
            mediaCard.padding(.top, 8)
        }
        // On the new page Groups in Common is the first tab below (owner 2026-12-19).
        if !isSelf && Flags.groupsEnabled && !(ProfileTabsGate.isOn && !isPreview) {
            // ⛔ THE GROUP PAGE'S MEMBERS SECTION, PIECE FOR PIECE (owner 2026-10-25: "use exactly the
            // one members card is using"): grey "N Groups in Common >" header that opens the list, the
            // card tight under it, 36pt rows, See All in a circle.
            VStack(alignment: .leading, spacing: 1) {
                groupsHeader
                groupsInCommonCard
            }
            .padding(.top, 12)
        }
        // Blocking or reporting yourself is not a thing a preview should offer.
        // The new page keeps Block and Report in More: the card stays only for what is left in it.
        // On the new page the Chat Key line moved into More (owner 2026-12-19: "remove card, it is
        // using more space"), so only Block / Report or a blocked page bring the card back.
        if !isSelf && !isPreview && (!blockInMore || blocked) { dangerCard.padding(.top, 8) }
        // The tabbed shared content, last on the page (owner 2026-12-08, @nan only).
        if ProfileTabsGate.isOn && !isPreview {
            ProfileTabsSection(cid: cid, seedMedia: media, cardColor: cardColor,
                               onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                               onSeeAll: { showAllMedia = true },
                               groups: (!isSelf && Flags.groupsEnabled)
                                   ? AnyView(VStack(alignment: .leading, spacing: 1) { groupsHeader; groupsInCommonCard })
                                   : nil,
                               pinnedTitle: $tabsTitle,
                               onPick: { tabsScroll &+= 1 })
                .id(ProfileTabsSection.scrollID)
                .padding(.top, 12)
        }
    }

    // Block / Report always VISIBLE at the bottom of the profile (the reference app pattern, user
    // decision) — a user who feels unsafe must see the way out, not hunt a "..." menu.
    private var dangerCard: some View {
        VStack(spacing: 0) {
            if blocked {
                // ⛔ TWO WAYS OUT OF A BLOCK, NOT ONE — owner, 2026-09-05: "Blocked user: two
                // buttons, Delete Chat and Unblock." Unblock was the only thing here, so a person
                // he had blocked left him holding the conversation with no way to be rid of it
                // short of unblocking them first.
                //
                // ⚠️ DELETE IS THE CHAT LIST'S OWN DELETE, NOT A SECOND ONE. `ChatService
                // .deleteForMe` is what the list's swipe and its menu already call, and writing a
                // different delete here would be two answers to one question — the kind of pair
                // that drifts apart the first time either is fixed. It marks the thread cleared for
                // my uid alone, which hides every message in it, mine and theirs, and takes the row
                // off my list. Their copy is untouched, which is what "on my side" means.
                // A system symbol, not an "ic_" asset: the catalogue has no trash of its own, and
                // `infoRow` routes anything without that prefix to SF Symbols.
                infoRow("Delete Chat", "trash", tint: .red, chevron: false) { showDeleteChat = true }
                rowDivider
                // ⛔ RED, AND ASKED FIRST — owner, 2026-09-27 (evening, reversing the morning's "text
                // colour"): "Unblock and icon make it red in profile, also add confirmation". Same
                // icon as Block. The question is the one Settings › Blocked Users already asks.
                infoRow("Unblock \(shownName)", "ic_block", tint: .red, chevron: false) { confirmUnblock = true }
            } else {
                // ⛔ HIS OWN GLYPHS — owner, 2026-08-23, who sent both vectors. `nosign` and
                // `exclamationmark.triangle` were Apple's, and they are the two most conspicuous
                // symbols left on a page that is otherwise drawn in the app's own set. Both are
                // template SVGs in the catalogue, so `infoRow` picks them up by the "ic_" prefix
                // and the red tint still reaches them.
                // ⛔ NO "Use Chat Key" AND NO "Remove Friend" ROWS HERE — owner, 2026-09-11, with
                // both ringed: "remove 2 things in profile". They were added that morning above
                // Block; he took them out the same evening. The key is still offered where it is
                // needed — the Message button's prompt on a keyed account, and the two bars inside
                // the conversation — and `MessageRequests.unfriend` stays in the service, unwired.
                // ⛔ THE OWNER IS TOLD THE KEY WAS USED — audit S4, 2026-09-11. The server has always
                // stamped `acceptedVia: "pin"` and nothing ever read it, so a leaked key opened
                // chats completely silently: this page showed an ordinary conversation with no hint
                // that it began with a secret rather than with a request somebody answered.
                //
                // ⚠️ DERIVED, NOT WRITTEN. It is a line computed from a field that is already on the
                // conversation, not a message put into anybody's history — so it is one line to
                // remove if he wants it gone, and it cannot leave a trace behind in a real chat.
                // Deliberately NOT shown to the person who typed the key: they know what they did,
                // and "you used their key" on their own screen is noise.
                if reachedMeWithMyKey, !blockInMore {
                    infoRow("Used your Chat Key to reach you", "ic_chat_key", chevron: false) {}
                    if !blockInMore { rowDivider }
                }
                if !blockInMore {
                    infoRow("Block \(shownName)", "ic_block", tint: .red, chevron: false) { showBlock = true }
                }
            }
            // ⛔ NO REPORT WHILE BLOCKED — owner, 2026-09-27: "hide the Report button when the user is
            // blocked". The blocked page is Delete Chat and Unblock and nothing else.
            if !blocked, !blockInMore {
                rowDivider
                infoRow("Report \(shownName)", ReportIcon.symbol, tint: .red, chevron: false) { openReport() }
            }
        }
        .profileSurface(plain: cardColor)
    }

    /// Section title above a card, with the reference app's own numbers (from the reference implementation, fetched and
    /// read — not measured off a screenshot): `defaultHeaderFont` = dynamicTypeHeadlineClamped, i.e.
    /// headline (17pt semibold), in the primary label colour; and a section WITH a card background
    /// gets `cellHInnerMargin * 0.5` = 8pt of extra leading on top of the 16pt page margin, so the
    /// title sits 24pt from the edge — 8pt further in than the card itself. Their gap down to the
    /// card is 10pt, which this page already used.
    private func sectionHeader(_ title: String) -> some View {
        Text(title).font(.headline)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
    }
    private var groupsHeaderText: String {
        let n = sharedGroups.count
        return n == 0 ? "No Groups in Common" : "\(n) Group\(n == 1 ? "" : "s") in Common"
    }

    // Nav bar trailing: just Edit (rename). The "…" More menu is a quick-action tile (below).
    /// Which scheme the NAVIGATION BAR is handed on an adaptive (photo-coloured) profile.
    ///
    /// iOS 27 and later: `.dark`, which is what the page is. Their bar draws its items' glass from
    /// the backdrop and ignores the scheme for it, so this gives light glass and white glyphs, which
    /// is the appearance the owner signed off.
    ///
    /// iOS 26: `.light`, purely so the MATERIAL matches. That version resolves the glass against this
    /// scheme, and `.dark` there produced the near black Back and Edit buttons on a bright page. The
    /// glyphs are pinned white at their own call sites so they do not come along.
    /// ⚠️ PRECOMPUTED, NOT WRITTEN INLINE. This page's modifier chain sits at the compiler's
    /// is already at the compiler's type-checking limit — three ternaries added to it in the body was
    /// enough to tip it into "unable to type-check this expression in reasonable time". Plain typed
    /// properties cost the inference engine nothing.
    /// ⛔ THE PROFILE'S MENUS FOLLOW THE PHONE, AND TWO ATTEMPTS TO CHANGE THAT BOTH MADE THINGS
    /// WORSE. Do not try a third without reading this.
    ///
    /// The page pins `\.colorScheme` to dark for its own subtree. A `Menu`'s contents are presented
    /// by UIKit in its OWN platform presentation, outside that environment, so Mute's durations and
    /// the More menu draw in the device's style. A subtree value cannot reach them; that is the
    /// whole of it.
    ///
    /// ⚠️ WHAT WAS TRIED. (1) Setting the WINDOW dark while the page was up and restoring it in
    /// `onDisappear` — which runs after the next screen has drawn, so going back to a chat rendered
    /// the whole conversation dark for a beat. (2) Setting the override on this page's own view
    /// CONTROLLER instead — but SwiftUI does not give each destination its own controller here, so
    /// the override reached every screen pushed from this one and All Media came up with a dark bar
    /// on a light page. Both fixes were more visible than the fault.
    ///
    /// A menu cannot be styled per-presentation from SwiftUI. The only honest way to have dark menus
    /// on this page is to stop using system menus here and present our own sheet, which is a design
    /// change and needs the owner's word rather than a third guess.

    private var barGlyph: Color { useAdaptive ? .white : .primary }

    /// ⛔ BACK AND EDIT ARE NOT TINTED. DO NOT GIVE THEM A TINT AGAIN — owner, 2026-08-22, twice.
    ///
    /// There was a `barGlassTint` here: `palette.card`, the extracted backdrop colour, handed to
    /// hand-built glass on our own chevron and our own Edit capsule. The reasoning was that iOS 26's
    /// glass does not read its backdrop the way 27's does, so `.dark` gives near-black discs on a
    /// bright page and `.light` gives cream ones — and that `PosterGlassSchemeFix` had solved exactly
    /// that for the five round buttons by handing 26 the colour itself, a row he approved.
    ///
    /// It does not follow for the bar, and he said so plainly. He photographed those two as tinted;
    /// shown a version that kept the colour and only changed the scheme it resolved in, he said no
    /// to that as well, in terms that leave nothing to interpret: he does not want the colour
    /// managed, he wants Apple's material. Both buttons are the system's own items again.
    ///
    /// ⚠️ THE ROUND ROW IS A SEPARATE DECISION AND STAYS AS IT IS. `PosterGlassSchemeFix` still tints
    /// those five, he approved them, and he ruled this change to the bar alone ("dont tuch other
    /// buttins only that buttons"). The bar and the row are allowed to differ; that is his call.
    private var barTint: Color? { useAdaptive ? .white : nil }

    /// ⚠️ NOT WHILE ALL MEDIA IS PUSHED OVER IT — owner, 2026-09-28, iOS 27, light phone: All
    /// Media's back and ••• were dark discs and its title was gone. A toolbar scheme set here stays
    /// in force for the screen pushed on top of this one, whatever that screen asks for itself
    /// (`MediaGalleryView.pageScheme`, which is right and was being out-voted). So this page lets go
    /// of the bar for as long as All Media is up.
    private var barColorScheme: ColorScheme? { useAdaptive && !showAllMedia ? Self.barScheme : nil }

    private static var barScheme: ColorScheme {
        if #available(iOS 27.0, *) { return .dark }
        return .light
    }

    /// Same shape as `navLeading` below, and for the same reason: one boolean, two branches, and
    /// the buttons written outside the builder. See the note there.
    private var showsEdit: Bool { !isSelf && !isPreview && !chromeHiddenForPhoto }

    @ToolbarContentBuilder private var navTrailing: some ToolbarContent {
        if showsEdit {
            ToolbarItem(placement: .topBarTrailing) { plainEditButton }
        }
    }

    /// ⛔ NOTHING IS DRAWN BEHIND THE WORD. THE BAR DRAWS IT — owner, 2026-08-22.
    ///
    /// This slot held a hand-built capsule for a while: our own Liquid Glass, tinted with the
    /// extracted `palette.card`, and `sharedBackgroundVisibility(.hidden)` on the item so the
    /// system's capsule got out of its way. That is what he photographed and called tinted, and
    /// when he was shown a version that kept the tint and only changed the scheme it resolves in,
    /// he said no to that too: he does not want the colour handled, he wants Apple's material.
    ///
    /// So the item is a plain button again and the bar puts it in its own glass, which is the
    /// untinted one, reading whatever backdrop iOS gives it. There is nothing here to keep in step
    /// with the round row below — that row still has its own treatment and is untouched, on his
    /// instruction ("dont tuch other buttins only that buttons").
    ///
    /// ⚠️ `.tint(barGlyph)` is the LETTERS, not the capsule. `.white` rather than `.primary` on the
    /// adaptive page: the bar's scheme is flipped to light on iOS 26 for the material's sake (see
    /// `barScheme`), and `.primary` would follow it to black on a photograph.
    private var plainEditButton: some View {
        Button("Edit") { showRename = true }.tint(barGlyph)
    }

    // The "More" tile's menu: housekeeping only. Block/Report moved OUT to the always-visible
    // dangerCard at the bottom of the page (the reference app pattern, user decision).
    @ViewBuilder private var moreMenuItems: some View {
        // Glow first: it is the one entry here about the PERSON rather than about the chat, and it
        // is the second of his two doors to the same action — see `glowActionButton`.
        // ⛔ `!blocked` TOO — 2026-09-11 audit. The BUTTON door is already inside `if !isSelf &&
        // !blocked` (see the action row), and this one, which is the same action, was gated on
        // `!isSelf` alone. So the ••• menu went on offering "Glow Story" for somebody this account
        // has blocked, and taking it put a real glow edge in the database — which is a story
        // audience, i.e. a way to start broadcasting to a person you had deliberately cut off. Two
        // doors to one action have to answer the same question; the note on `glowActionButton` says
        // as much and only one of them was doing it.
        if AppFeatures.glow, !isSelf && !blocked { glowMenuItem; Divider() }   // hidden 2026-10-10
        // The Chat Key notice, off the page (owner 2026-12-19): a quiet line at the top of More.
        if blockInMore, reachedMeWithMyKey, !isSelf {
            Section { Label { Text("Used your Chat Key to reach you") } icon: { MenuIcon("ic_chat_key") } }
        }
        // (No "View Profile Photo" here: tapping the avatar now offers the choice directly when the
        // person has both a story and a photo, so a menu duplicate would be clutter.)
        // Wallpaper pops back to the CHAT and posts to its ThreadView — from a story-opened profile
        // there is no chat underneath and the tap silently did nothing (audit).
        if source == .chat {
            Button { changeWallpaper() } label: {
                Label { Text("Change Wallpaper") } icon: { MenuIcon("ic_wallpaper") }
            }
        }
        // Their stories are hidden (owner 2026-12-03): the way back from their profile too. Only
        // while hidden; the profile never offered Hide.
        if storiesHidden {
            Button { StoryUnhide.show(otherUid) } label: { Label("Show Stories", systemImage: "eye") }
        }
        // "Share Profile", not "Share Contact" — what it sends is a Fariin profile link, and there is no
        // contact card behind it (no phone book, no numbers).
        Button { showShare = true } label: { Label { Text("Share Profile") } icon: { Image("ic_link_share").renderingMode(.template) } }
        // Fariin Plus gift: the second door to the profile's gift row, same rule (`showsGift`).
        if showsGift {
            Button { showGift = true } label: { Label { Text("Gift Fariin Plus") } icon: { Image("ic_gift").renderingMode(.template) } }
        }
        // ⛔ EXPORT CHAT — 2026-09-25. Messages left "Your Account Data" (see `DataExport`) and are
        // saved one conversation at a time from here, the way large messengers do it. Only where a
        // real chat exists: not your own profile, not a profile with no conversation behind it.
        // HIDDEN from this menu on the owner's order 2026-09-30; `exportChat()` is kept for later.
        if Self.showExportChat && !isSelf && hasChat {
            Button { Task { await exportChat() } } label: {
                Label("Export Chat", systemImage: "square.and.arrow.down")
            }
            .disabled(exportingChat)
        }
        Button { showClear = true } label: { Label("Clear Messages", systemImage: "trash") }
        if blockInMore, !isSelf, !blocked {
            Section {
                Button(role: .destructive) { showBlock = true } label: {
                    Label { Text("Block \(shownName)") } icon: { Image("ic_block").renderingMode(.template) }
                }
                Button(role: .destructive) { openReport() } label: {
                    Label("Report \(shownName)", systemImage: ReportIcon.symbol)
                }
            }
        }
    }

    /// ⛔ BLOCK AND REPORT IN MORE ON THE NEW PAGE (owner 2026-12-19: "Block and Report put inside the
    /// More button", the reference app's place). The old page keeps its red card.
    private var blockInMore: Bool { ProfileTabsGate.isOn }

    private var hasChat: Bool {
        ConversationsRepository.shared.conversations.contains { $0.id == cid && !$0.isGroup }
    }

    private func exportChat() async {
        exportingChat = true
        defer { exportingChat = false }
        do {
            chatExportFile = ExportFile(url: try await DataExport.chatExport(
                cid: cid, otherUid: otherUid, otherName: shownName))
        } catch {
            chatExportError = error.localizedDescription
        }
    }

    /// The pinned tab bar's title for the nav bar, nil while it sits in the page (ProfileTabsSection).
    @State private var tabsTitle: String?
    /// Bumped on a tab tap: the page scrolls the tabs to the top.
    @State private var tabsScroll = 0

    private var coreScrollBody: some View {
        ScrollViewReader { proxy in
        ScrollView {
            // A floor — see `coreScrollBars`. The cards below it are the deepest single tower on
            // the page, and this keeps them out of the chain's.
            VStack(spacing: 20) { AnyView(sections) }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
        }
        // A tab tapped (owner 2026-12-19): the tab bar goes up under the nav bar.
        .onChange(of: tabsScroll) { _, _ in
            withAnimation(.smooth(duration: 0.35)) { proxy.scrollTo(ProfileTabsSection.scrollID, anchor: .top) }
        }
        }
        .modifier(RestrictedCapture(cid: cid))
        // Named so the backdrop can read its own offset and stretch on a rubber-band pull.
        .coordinateSpace(name: "profileScroll")
        // NO animation on this. The scroll IS the animation: animating a value that changes every
        // frame makes it chase the finger and lag. It only settles when the rubber band does, which
        // the scroll view already animates for us.
        .onPreferenceChange(HeroOffsetKey.self) { heroOffset = $0 }
        // THE PAGE: one flat colour extracted from their photograph, or the grouped-list grey/black
        // for anybody with no photo to read.
        //
        // The backdrop is drawn for the whole modern-header path, palette or no palette — it holds
        // the plain page colour until the reading lands and then washes into it. Swapping views at
        // that moment instead would be a cut, and a cut is the flash.
        .background {
            if useModernHeader {
                ProfileAdaptiveBackdrop(palette: palette, fallback: pageBackground)
            } else {
                pageBackground.ignoresSafeArea()
            }
        }
        // ONE ANSWER, READ BY EVERY CARD ON THE PAGE. Set on the whole scroll rather than passed to
        // six call sites, so a card added later is themed just by existing.
        .environment(\.profilePalette, useAdaptive ? palette : nil)
        // ⚠️ A COLOURED PROFILE IS ALWAYS DARK MODE, WHATEVER THE PHONE IS SET TO. Owner, twice:
        // "when am using full color please always use the dark-mode colors" (2026-08-08) and "dont
        // use light mode in profile always use dark mode" (2026-08-19). The page's colour is held
        // below the lightness where white text starts to fail, so there is one text colour here and
        // no second family to get wrong.
        //
        // `\.colorScheme`, NOT `.preferredColorScheme`. The latter sets the WINDOW's style and is
        // dead code inside a screen here — KulanApp sets one outside RootView and an outer one
        // always wins. This one is a subtree value, so nothing outside this page is touched.
        .environment(\.colorScheme, useAdaptive ? .dark : scheme)
        // Two ways in, because a photo is either already here or on its way. The cache answers on
        // the first frame for anyone you have seen before; the notification carries a cold download
        // in afterwards and the page washes to it rather than flashing.
        .task(id: gatedPosterUrl ?? "") { await loadPalette() }
        // ⛔ A NEW PHOTO WHILE THE PAGE IS OPEN SWAPS THE PICTURE, NOT THE LAYOUT — 2026-09-25 photo
        // audit, within the rule written on `headerFacts`: the layout is decided once, the image
        // inside it may change. The conversation mirror is live; when it carries a strictly newer
        // upload of this person's photo and the page is already showing one, the picture follows.
        // A photo appearing on a letter layout, or a removal, waits for the next open (that would
        // be a layout change, which is exactly what the rule forbids).
        .onChange(of: liveMirrorPhoto) { _, new in
            guard headerFacts.hasPhoto, let new, !new.isEmpty,
                  ProfileStore.isNewer(new, than: headerFacts.photoUrl) else { return }
            let conv = ConversationsRepository.shared.conversations.first { $0.id == cid && !$0.isGroup }
            let poster = conv?.posters[otherUid].flatMap { $0.isEmpty ? nil : $0 }
            headerFacts = ProfilePhotoIndex.Header(hasPhoto: true, photoUrl: new,
                                                   posterUrl: poster ?? new, thumb: headerFacts.thumb)
        }
        .onReceive(NotificationCenter.default.publisher(for: .profilePaletteReady)) { note in
            guard let u = note.object as? String, u == gatedPosterUrl else { return }
            photoPalette = ProfilePalette.cached(for: u)
        }
        // Owner, 2026-10-08: this person's profile read failed and came good after recovery.
        .onReceive(NotificationCenter.default.publisher(for: ProfileStore.profileRefreshed)) { note in
            guard let u = note.object as? String, u == otherUid else { return }
            Task { await load() }
        }
        // ⚠️ THE REFUSAL IS SAID WHERE THE CALL WAS TRIED, AND THIS IS ONE OF THE PLACES IT IS
        // TRIED. Same fix as ThreadView's, and the same report a screen later (owner, 2026-08-07:
        // "you forget in profile — when I enter that user profile then I try to call, nothing
        // happened, menu is coming late"). The alert was declared on the chat list and on the
        // conversation; a profile sits ON TOP of both, and a SwiftUI alert cannot present from a
        // view that is covered — so the tap set the state and the sentence waited for the profile
        // to be dismissed. One `restrictedCallee`, bound wherever a call button lives.
        .alert("Can't Call",
               isPresented: Binding(get: { CallService.shared.restrictedCallee != nil },
                                    set: { if !$0 { CallService.shared.restrictedCallee = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This person restricts who can call them.")
        }
        // 2026-09-24 fix-all #196: a refused glow write, same wording as the other "Couldn't update" alerts.
        .alert("Unblock \(shownName)?", isPresented: $confirmUnblock) {
            Button("Cancel", role: .cancel) {}
            Button("Unblock", role: .destructive) {
                // Flip first (audit, 2026-09-24): the write only returns once the server answers, so
                // offline the row sat unchanged and read as a dead button. A refusal flips it back.
                blocked = false
                Task {
                    if !(await ChatService.setBlocked(cid, false)) {
                        await MainActor.run { blocked = true; unblockFailed = true }
                    }
                }
            }
        }
        .alert("Couldn't unblock", isPresented: $unblockFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The server did not accept it. Try again in a moment.")
        }
        // audit P1: the three Block doors flipped the screen and never checked the result.
        .alert("Couldn't block", isPresented: $blockFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check your connection and try again.")
        }
        .alert("Couldn't update", isPresented: $glowWriteFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Try again in a moment.")
        }
    }

    /// ⛔ THE BAR'S ITEMS LIVE IN THEIR OWN PROPERTIES, AND THE TYPE CHECKER IS WHY.
    ///
    /// These were two inline `.toolbar { }` closures in the chain below. Each holds a
    /// conditional — the leading one holds three branches after Back and Edit gained their
    /// own tinted glass — and a builder closure with branches inside a chain that is already
    /// at the limit is what tipped it over twice in a row, first as one expression and then
    /// again after it had been cut in half. `navTrailing` has been a property since the first
    /// time this happened; these two join it.
    /// ⛔ NO BRANCHES LEFT IN THIS BUILDER, AND KEEP IT THAT WAY. The fourth rewrite of this slot,
    /// and the reason is written here so the fifth does not undo it.
    ///
    /// It was three `ToolbarItem` branches with their views written inline, then two with the bodies
    /// lifted out. Every branch of a `ToolbarContentBuilder` is a distinct type the checker has to
    /// reconcile, and one of them carried `sharedBackgroundVisibility`, which is another wrapper
    /// around another type — in a file that has hit "unable to type-check this expression in
    /// reasonable time" three separate times. Splitting the chain in two did not fix it, splitting
    /// it in three did not fix it, and lifting the closures out did not fix it. The branches
    /// themselves were the cost.
    ///
    /// Dropping our tinted chevron took the last of them: one item, always, and the choosing moved
    /// inside `leadingCloseButton` where it is a plain `@ViewBuilder` and costs nothing.
    @ToolbarContentBuilder private var navLeading: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) { leadingCloseButton }
    }

    /// Opens the in-place photo viewer. The viewer runs its own morph, so `showProfilePhoto` is set
    /// plainly; only the chrome (back chevron -> X, Edit, story ring) fades, with the same 0.28 s
    /// ease-out the close uses in `onClosingBegan`, so open and close match.
    private func openProfilePhoto() {
        showProfilePhoto = true
        withAnimation(.easeOut(duration: 0.28)) { chromeHiddenForPhoto = true }
    }

    /// ⛔ THERE IS NO CHEVRON OF OURS ANY MORE, AND THAT IS THE POINT.
    ///
    /// One stood here: a 43pt circle with `chevron.backward` in it, calling `dismiss()`, wearing our
    /// own Liquid Glass tinted with the extracted palette, with the system's item hidden behind it.
    /// It existed only to carry that tint, and the tint is what he rejected — twice, counting the
    /// version that kept it and only changed the scheme it resolved in.
    ///
    /// With it gone this slot is empty on a normal pushed profile, which is what puts the system's
    /// own back button back on screen: real Apple glass, untinted, reading its own backdrop, and
    /// laid out by the bar rather than by hand. The 43 and the 58 measured off his screenshots went
    /// with it — they were only ever written down because an item that hides its shared background
    /// stops being laid out by it.
    ///
    /// ⚠️ It still gets its colour from `.tint(barTint)` further down, not from the bar's scheme, so
    /// it stays white over a photograph through the iOS 26 material flip.
    ///
    /// The X, in the two states that have one — and nothing at all in the state that does not, which
    /// is a plain page where the system's own chevron is still in this slot.
    ///
    /// ⚠️ `chromeHiddenForPhoto`, NOT `showProfilePhoto` — the X belongs to the CHROME, not to the
    /// handoff. `showProfilePhoto` has to stay true until the very last frame because it is what
    /// hides the header photo the viewer stands in for; the back chevron returns the moment a close
    /// BEGINS. Gating the X on the handoff meant that for the length of the collapse both were on
    /// screen at once, a chevron and an X side by side, which is the owner's screenshot.
    ///
    /// The PREVIEW has no back chevron either: it is presented, not pushed, so its stack has nothing
    /// behind it and the slot sat empty. It takes `barGlyph` rather than `.primary` because it rides
    /// the photograph, like the Edit button opposite it.
    @ViewBuilder private var leadingCloseButton: some View {
        if chromeHiddenForPhoto {
            Button { photoCloseTick &+= 1 } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
            }
            .tint(.primary)
        } else if isPreview {
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
            }
            .tint(barGlyph)
        } else if showsBack {
            Button { dismiss() } label: {
                Image(systemName: "chevron.backward").font(.system(size: 17, weight: .semibold))
            }
            .tint(barGlyph)
            .accessibilityLabel("Back")
        } else if inPanel {
            // The side panel's close (wide only): nothing behind it to go back to.
            Button { closePage() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold))
            }
            .tint(barGlyph)
            .accessibilityLabel("Close")
        }
    }

    @ToolbarContentBuilder private var navPrincipal: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            ZStack {
                // The story control, in the one strip of the photo nothing else occupies —
                // between Back and Edit. Nothing takes over from it any more; an empty middle is
                // the correct state for a person with no story.
                // The tab bar is pinned under the bar (owner 2026-12-19): its title, on blur.
                if let t = tabsTitle, !chromeHiddenForPhoto {
                    Text(t).font(.headline).foregroundStyle(.primary)
                        .transition(.opacity)
                } else if useModernHeader, !chromeHiddenForPhoto, let g = publicStory, !g.stories.isEmpty {
                    // The flight's source when the header has scrolled away and this badge is
                    // what is on screen. A DIFFERENT key from the hero avatar's, deliberately:
                    // they are two rectangles in two places, only one is ever visible, and one
                    // key for both would let the story fly home to whichever had reported last.
                    // The badge puts it on its first circle — see `StoryStackBadge.rectKey`.
                    Button { openProfileStory(g, from: "profile-story-badge") } label: {
                        StoryStackBadge(group: g, textColor: toolbarOnPhoto,
                                        rectKey: "profile-story-badge")
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    /// ⚠️ THE CHAIN IS SPLIT IN TWO, AND IT IS THE COMPILER THAT ASKED, NOT A REFACTOR.
    ///
    /// Everything from here down used to hang off `coreScroll` in one expression: the scroll, the
    /// backdrop, two environments, a task, a notification, an alert, four `toolbar` blocks, both
    /// toolbar-background modifiers and the load. That single expression was already at the point
    /// where Swift gives up — "unable to type-check this expression in reasonable time" — and adding
    /// one more modifier to it tipped it over twice in a row.
    ///
    /// Nothing is reordered and nothing is dropped. The chain runs in exactly the same sequence; it
    /// is simply handed to the type checker in pieces.
    ///
    /// ⚠️ THREE PIECES NOW, NOT TWO, AND THE SECOND SPLIT COST A BUILD TOO. Giving Back and Edit
    /// their own tinted glass added a condition to the leading slot and turned one toolbar item into
    /// three, and that was enough to put THIS half back over the same limit. Same remedy, same rule:
    /// do not merge them back, and if a modifier has to be added here, add it to whichever half is
    /// shorter.
    ///
    /// ⛔ THE `AnyView` BELOW IS LOAD-BEARING. IT IS NOT A STYLE CHOICE AND IT MUST NOT BE REMOVED.
    ///
    /// Splitting into computed properties pleased the type CHECKER but changed nothing for the
    /// RUNTIME: `some View` is still one concrete type, and the four halves stack back up into a
    /// single generic tower about sixty levels deep. Swift builds that type from its mangled name
    /// with a RECURSIVE decoder, one stack frame per level, and it does that while the navigation
    /// push is already ~150 frames down the main thread's stack. Build 738 ran out of stack in the
    /// middle of the decode and died on the guard page: `EXC_BAD_ACCESS (SIGSEGV)`, "Thread stack
    /// size exceeded", with sixty-four `decodeMangledType` frames on top. Every profile, every time.
    ///
    /// `AnyView` is the only thing in SwiftUI that ENDS a type. Each one here is a floor: the half
    /// above it is decoded on its own, and the half below is decoded on its own, so the deepest
    /// single tower is roughly a third of what it was and the decoder finishes with room to spare.
    /// Three floors, one per joint. The cost is one box per body pass, which is nothing.
    ///
    /// If this page ever grows another modifier chain, give it a floor too.
    private var coreScrollBars: some View {
        AnyView(coreScrollBody)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        // Keep the nav bar visible always: toggling it hidden while the photo viewer opens
        // shrank the scroll's top inset, which jumped the whole page UP (user report). The
        // viewer's own full-screen backdrop covers the bar, so no toggle is needed.
        .toolbar(.visible, for: .navigationBar)
        // The side panel sits beside the chat, whose tab bar stays (`inSplitDetail`).
        .toolbar(inPanel ? Visibility.automatic : Visibility.hidden, for: .tabBar)
        // Hide the back chevron while the photo viewer is open so it doesn't float over the photo.
        // We hide the ITEMS, never the bar itself — toggling bar visibility changes the scroll
        // inset, which is what used to jump the whole page.
        // That viewer is the ONLY reason left to hide it. There was a second: a hand-built chevron
        // of ours stood in this slot to carry tinted glass, and the system's had to be out of the
        // way for it. He asked for the system's material instead, so ours is gone and this is back
        // to the one case it was written for.
        .navigationBarBackButtonHidden(chromeHiddenForPhoto)
        // The system back chevron takes its colour from here, not from the bar's scheme, so it stays
        // white through the iOS 26 material flip above.
        .tint(barTint)
        .toolbar { navTrailing }
        // The photo viewer's X, as a BAR ITEM in the back button's place. The top strip belongs to
        // the navigation bar, which sits above the viewer overlay and eats its touches — an X drawn
        // inside the overlay up there is visible through the transparent bar and dead to the finger
        // (three device reports). The strip's owner holds the button; the tick reaches the viewer
        // as closeSignal and runs its normal reverse morph.
        //
        // ⚠️ THREE SEPARATE ToolbarItems, NOT ONE HOLDING AN if/else. They differ in a modifier
        // that belongs to the ITEM rather than to its contents: our back chevron has to hide the
        // system's shared glass so its own tinted glass is the only surface, and the two X's must
        // keep theirs. One item cannot be both.
        .toolbar { navLeading }
        // ⛔ THE BAR CARRIES THE STORY BADGE AND NOTHING ELSE (owner, 2026-08-20).
        //
        // It used to fade a small avatar and the name into the middle of the bar as the header
        // scrolled away, on the reasoning that otherwise nothing on screen said whose profile this
        // was. He has seen it and called it what it is: you are already on the person's page, with
        // their picture filling the top of it and their name written underneath, so a second copy
        // riding the bar is the same thing twice.
        //
        // What stays is the story control, which is not a duplicate of anything — a ring and a count
        // that exist nowhere else on the page, and only when there is a story to open.
        //
        // ⚠️ THE BADGE NO LONGER FADES ON SCROLL EITHER. It faded because a name was arriving to take
        // its place; with nothing arriving, fading it out would leave an empty bar over a story that
        // is still there to open. It stays, and stays tappable.
        .toolbar { navPrincipal }
    }

    /// The second half of the chain above — the bar's own appearance, and the load. Split only for
    /// the type checker; it runs in the same sequence it always did.
    private var coreScrollWithBars: some View {
        // A floor — see `coreScrollBars`.
        AnyView(coreScrollBars)
        // Let the photo run under the bar while it is still there, then hand the bar back its own
        // material the moment the photo's bottom edge passes it.
        //
        // Tied to where the PHOTO is, not to `collapse`: collapse is spent after 96pt of scrolling
        // and the photo is 393pt tall, so anything driven off it would drop a material over a photo
        // that is still on screen. This changes the bar's BACKGROUND, never its visibility —
        // toggling visibility resizes the scroll inset, which is what used to jump the whole page.
        // Pinned tabs (owner 2026-12-19): a blurred bar with the tab's title, as the reference app.
        .toolbarBackground(tabsTitle != nil ? .visible : (photoUnderBar ? .hidden : .automatic), for: .navigationBar)
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        // BACK AND EDIT ARE ALWAYS THE DARK-MODE PAIR (owner, 2026-08-19), and this is the only
        // modifier that can say so: the back chevron belongs to the navigation stack, not to this
        // view, so the `\.colorScheme` set on the scroll below never reaches it — that value stops
        // at the page's own content, which is exactly why the page went dark and the bar did not.
        //
        // Nothing else about them changes: same placement, same size, same Liquid Glass the system
        // draws for a bar item. Only which of its two appearances it draws.
        //
        // `nil` on the plain page, where "always dark" would mean a white chevron on a light grey
        // page. `useAdaptive` is true for everyone with a photo, so in practice this is always dark
        // wherever there is a colour to be dark against.
        // ⚠️ AND ON iOS 26 IT IS `.light`, WHICH IS NOT A CONTRADICTION OF THE LINE ABOVE.
        //
        // This one switch drives BOTH the bar's material and its glyph colour. iOS 27 draws the
        // items' glass from the backdrop and ignores the scheme for it, so `.dark` there gives what
        // the owner wants: light glass, white chevron. iOS 26 obeys it for the material too, and the
        // result is the near black Back and Edit discs in his screenshot, far heavier than the same
        // page one version later.
        //
        // So 26 is handed `.light` to get the material right, and the three glyphs that ride this bar
        // are pinned to white just below so they do not follow it. Nothing else on the page moves:
        // the page's own `\.colorScheme` is still dark, which is the rule that matters.
        .toolbarColorScheme(barColorScheme, for: .navigationBar)
        // Insights › Profile views: one view for them, at most once a day per person.
        // Fariin Plus profile visitors: tells the server, which keeps it only for an account that may
        // see Plus. Silent, nothing on screen; a person only (a 1:1 pair id), never my own page or a preview.
        .onAppear {
            ProfileViews.record(otherUid)
            if !isSelf && !isPreview && cid.contains("_") { PlusVisitors.record(otherUid) }
        }
        .task {
            // ⛔ NO CONVERSATION, NO SHARED MEDIA. In preview there is no chat between me and myself,
            // and every one of these reads builds a Firestore path out of `cid` — which throws an
            // ObjC exception on an empty one rather than returning nil. See the note in `load`.
            //
            // ⚠️ THIS WAS `guard !cid.isEmpty else { return }`, AND IT SKIPPED `load()` WITH IT —
            // which is the one call that fetches the @handle and the bio. The preview drew the name
            // it was handed in its initialiser and nothing else (owner: "in preview i see my name
            // but iam not seeing my usarname"). Only the CONVERSATION half may be skipped here; the
            // PERSON half has to run, and `load()` already draws that line internally.
            let hasChat = !cid.isEmpty
            if hasChat {
                // Seed from the warm cache FIRST so "All Media" shows instantly (no late pop-in on
                // re-entry); the async load() then refreshes it.
                // The remembered count first (disk, instant), then the warm cache, then the network.
                mediaHint = ChatService.SharedMediaPresence.count(cid)
                if media.isEmpty, let cached = ChatService.cachedSharedMedia(cid) { media = cached }
                // LOCAL values BEFORE the network round-trips (audit): the timer row said "Off" for
                // seconds on a slow connection — and the picker opened preselected wrong — though the
                // repository already knew the answer.
                disappearSeconds = ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.disappearSeconds ?? 0
                // NOT in preview: this is the name I have saved for a CONTACT, and in preview the
                // "contact" is me. What the preview must show is the name strangers see.
                localName = ContactNames.shared.name(for: otherUid)
            }
            // `load()` owns mediaHint from here: it is the only place that knows whether the count it
            // has is an ANSWER or a failure. Setting it from `media.count` out here zeroed the hint
            // whenever the load failed, which is how the section disappeared from a chat full of photos.
            await load()
            if hasChat {
                disappearSeconds = ConversationsRepository.shared.conversations.first(where: { $0.id == cid })?.disappearSeconds ?? 0
            }
            // Their public ("Everyone") story, if any — surfaces as a ring on the hero avatar so
            // anyone who reaches this profile can watch it, contact or not.
            // NOT while Stories are turned off (audit): Settings promises "you will no longer be
            // able to share or view stories" and the chat list already draws no rings, but this page
            // still showed one, played the story, and wrote a view receipt to the author.
            if !isSelf, !UserDefaults.standard.bool(forKey: "storiesOptedOut") {
                // THE FIRST-FRAME SEED IS IN `init` NOW, not here. This block used to claim it put
                // the ring up "on the FIRST frame", and it never could: `.task` runs after the view
                // has already been drawn once, so the bar was always empty for a beat and then
                // filled. That is the flicker the owner reported.
                //
                // It stays as a second chance, for the narrow case init could not answer: the story
                // tray finishing its load while this screen is already open. Guarded on nil so it
                // can only ADD, never replace what init already latched.
                if publicStory == nil,
                   let known = StoriesRepository.shared.others.first(where: { $0.authorUid == otherUid }),
                   !known.stories.isEmpty {
                    publicStory = known
                }
                if let fresh = await StoriesRepository.shared.publicStoryGroup(
                    for: otherUid, name: shownName, photoUrl: gatedPhotoUrl) {
                    publicStory = fresh
                }
                // else: keep the tray-seeded group (a contacts-only story is still watchable here)
            }
        }
    }

    // Sheets, full-screen covers and pushes.
    private var withSheets: some View {
        // A floor — see `coreScrollBars`.
        AnyView(coreScrollWithBars)
            .fullScreenCover(item: $viewerImage) { msg in
                // No system .zoom: MediaOpen flies the tapped thumb (see the strip's tap),
                // the same pipeline as the conversation and the gallery. The story cover below still
                // uses .zoom - stories deliberately keep the system hero transition.
                ImageViewerView(message: msg, cid: cid, rectScope: .profile)
            }
            // Audit: strip videos were routed into the IMAGE viewer, which guards on imageUrl (nil
            // for videos) and spun forever. Same player + routing the gallery uses.
            .fullScreenCover(item: $viewerVideo) { msg in
                VideoPlayerScreen(message: msg, cid: cid, clipProvider: { nil }, rectScope: .profile,
                                  onForcedClose: { viewerVideo = nil })
            }
            // (No story cover here any more: the ring opens through `StoryDoor`, the same
            // presentation and the same drag-down close as the chat list — and because the hero
            // avatar reports its radius as half its width, the story grows out of that circle and
            // lands back into it as a CIRCLE. See `openProfileStory`.)
            .navigationDestination(isPresented: $showAllMedia) {
                MediaGalleryView(cid: cid, title: shownName, photoUrl: photoUrl, onGoToChat: galleryGoToChat)
            }
            // "Go to Chat" from the gallery: drop the gallery with animations DISABLED, in the same runloop
            // ThreadView drops this profile, so the whole branch collapses instantly to the conversation —
            // the profile is never rendered (SwiftUI's boolean nav can't animate a multi-level pop cleanly).
            .onReceive(NotificationCenter.default.publisher(for: .goToMessage)) { _ in
                var t = Transaction(); t.disablesAnimations = true
                withTransaction(t) { showAllMedia = false }
            }
            .navigationDestination(item: $openGroup) { g in
                let me = AuthService.shared.uid ?? ""
                ThreadView(cid: g.id, title: g.displayName(me), photoUrl: g.displayPhoto(me))
            }
            .sheet(isPresented: $showAllGroups, onDismiss: {
                if let g = pendingGroup { pendingGroup = nil; openGroup = g }
            }) {
                GroupsInCommonSheet(groups: sharedGroups) { g in
                    pendingGroup = g
                    showAllGroups = false
                }
            }
            .navigationDestination(isPresented: $openChat) {
                ThreadView(cid: cid, title: name, photoUrl: photoUrl)
                    // Only in the sheet over a story: pulling the header down closes the sheet.
                    .environment(\.chatSheetPullDown,
                                 source == .story ? ({ held in chatBarHeld = held } as ((Bool) -> Void)?) : nil)
            }
            // ⛔ THE SHEET LETS GO OF THE DRAG WHILE A CONVERSATION IS OPEN INSIDE IT — his
            // 2026-08-18 "open a friend's story, tap the profile, tap Message, and scrolling down
            // does not follow my finger".
            //
            // This profile is a SHEET when it is reached from a story, and a sheet coordinates its
            // drag-to-dismiss with the scroll view inside it: while that scroll view is at the top of
            // its content, a downward drag belongs to the sheet rather than to the list.
            //
            // ⚠️ THE MESSAGE LIST IS INVERTED (`NativeMessageList`: the collection view carries a
            // scaleY(-1) and so does every cell), and that turns the rule upside down. A conversation
            // OPENS at the newest message, which in the flipped view is `contentOffset` zero — the
            // scroll view's "top". So the one gesture that reads older messages, a drag downward from
            // where the chat opens, is also the exact gesture the sheet claims. Both want it, the
            // sheet wins, and the list does not move under the finger. Nothing is wrong with the list:
            // the same drag works perfectly on a chat opened any other way, because no other way puts
            // one inside a sheet.
            //
            // Turning interactive dismissal off for exactly as long as the chat is up hands the drag
            // back to the list. The way out of the chat is the back chevron that is already in the
            // bar above it, and the moment that is tapped the sheet can be dragged down again.
            .interactiveDismissDisabled(openChat && !chatBarHeld)
            // ⛔ UP FROM THE BOTTOM, AS DISAPPEARING MESSAGES — owner 2026-10-16: Encryption and
            // Restricted chat slid in sideways. Both are sheets now with that page's chrome (its
            // own bar, the X at the top left); the pages themselves are unchanged.
            .sheet(isPresented: $showVerify) {
                SlideUpPage {
                    VerifyEncryptionView(cid: cid, peerName: name, peerUid: otherUid, peerPhotoUrl: photoUrl)
                }
            }
            .navigationDestination(isPresented: $showSounds) { SoundsNotificationsView(cid: cid) }
            .sheet(isPresented: $showRestricted) { SlideUpPage { RestrictedChatView(cid: cid) } }
            // ⛔ ONLY THE GIVE PATH REACHES THIS — see `glowActionButton`. The sheet's own button is
            // what performs the give, so backing out of it with the ✕ or a swipe leaves the
            // relationship exactly as it was.
            .sheet(isPresented: $showGlowIntro) {
                // The name you gave them wins over the one they gave themselves, the same order
                // every other label on this page uses. `localName` is optional, not empty-string.
                GlowIntroSheet(name: localName ?? name) {
                    glow.give(to: otherUid) { if $0 != nil { glowWriteFailed = true } }   // 2026-09-24 fix-all #196
                }
            }
            .sheet(isPresented: $showRename) {
                // The editor owns the whole card now (first/last/note + delete); this just re-reads
                // the resulting display name for the header.
                SetNicknameView(uid: otherUid, profileName: name, photoUrl: photoUrl) {
                    localName = ContactNames.shared.name(for: otherUid)
                }
            }
            .sheet(isPresented: $showDisappear) {
                DisappearingMessagesView(cid: cid, current: disappearSeconds) { s in
                    disappearSeconds = s
                    Task { await ChatService.setDisappear(cid, seconds: s) }
                }
            }
            // ⛔ THE CONFIRMATION LANDS HERE, NOT IN THE SHEET (owner 2026-08-22: "when I send there
            // is no notification"). The sheet is closing as the send finishes, and a message that
            // leaves with the thing it is about is not a message — so the sheet reports what it did
            // and this page is what says it.
            .sheet(isPresented: $showShare) {
                SendContactSheet(contactText: shareText, onSent: { flashShareToast($0) })
            }
            .sheet(isPresented: $showGift) {
                PlusGiftView(uid: otherUid, name: shownName, photoUrl: gatedPhotoUrl)
                    .presentationDetents([.medium, .large])
            }
            // Export Chat: the decrypted text is deleted the moment the share sheet closes.
            .sheet(item: $chatExportFile, onDismiss: { DataExport.cleanup() }) { f in
                ActivityView(items: [f.url])
            }
            .alert("Could not export this chat", isPresented: Binding(
                get: { chatExportError != nil }, set: { if !$0 { chatExportError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(chatExportError ?? "")
            }
            // Same shape the story viewer's own toast uses — a capsule at the bottom, up on a
            // spring, gone on a fade after a second and a half.
            .overlay(alignment: .bottom) {
                if shareToastShown {
                    Text(shareToast)
                        .font(.subheadline.weight(.medium)).foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 10)
                        .background(.black.opacity(0.75), in: Capsule())
                        .padding(.horizontal, 24)
                        .padding(.bottom, 40)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .sheet(isPresented: $showAddGroup) {
                AddToGroupView(contactUid: otherUid, contactName: shownName, contactPhoto: photoUrl)
                    .presentationDetents([.medium, .large])   // small sheet by default (user request)
            }
    }

    // Menus, dialogs and the rename alert.
    private var withAlerts: some View {
        // A floor — see `coreScrollBars`.
        AnyView(withSheets)
            // ⛔ `darkAlert`, NOT `.alert`. This page is always dark whatever the phone is set to,
            // and a SwiftUI alert cannot be told that from here — the whole reckoning, including the
            // two ways it has already been tried and reverted, is in `DarkAlert.swift`. Same titles,
            // same messages, same destructive red.
            // ⛔ CLEAR MESSAGES = ALL OF THEM, FOR ME ONLY (owner 2026-11-10: "Clear My Messages" did
            // nothing: it tried to hard-delete my own messages, which the rules refuse, and the error
            // was swallowed). Now the same watermark as Clear Chat: every message up to now is hidden
            // on my devices; the other person keeps theirs.
            .darkAlert("Clear all messages?",
                       message: "All messages in this chat are removed for you only. \(shownName) still has them.",
                       isPresented: $showClear,
                       actions: [
                        .cancel(),
                        .destructive("Clear") {
                            // A refusal here must not blank the strip — only a real answer replaces it.
                            Task {
                                await ChatService.deleteForMe(cid)
                                if let fresh = await ChatService.sharedMedia(cid) { media = fresh; mediaHint = fresh.count }
                            }
                        },
                       ])
            // shownName, not the raw name (audit): renamed to "Mom", the button said "Block Mom"
            // but this safety-critical confirm asked about "ayaan_99" — reads as a different person.
            // LEADS WITH WHAT IT DOES TO THEM, because that is the question being asked. It used to
            // open on what you lose ("You won't be able to send messages…"), which answers a
            // question nobody is standing here asking: somebody about to block a stranger wants to
            // know whether that stranger can still reach them.
            //
            // ⛔ ONE SENTENCE — owner, 2026-08-23, who wrote the wording out. It ran to four clauses
            // and he had to read them all standing over a button he had already decided to press.
            // The two facts that were cut (they are not told; you cannot message them either) are
            // still true and still written down — on the Blocked list in Settings, which is where
            // somebody goes to ask about blocking rather than to do it.
            //
            // ⚠️ "Blocked users", not their name. His sentence, and it reads as the app stating a
            // rule rather than as a page narrating one person, which is the tone this dialog wants.
            // ⛔ THE REFERENCE'S PROMPT, WORD FOR WORD IN SHAPE — owner's fourth screenshot: one
            // sentence, Not Now on the left, the way in on the right. Shown by the Message button
            // when they only take messages from friends and we are not; Not Now simply closes it.
            .darkAlert("\(shownName) only accepts messages from people who know their Chat Key",
                       message: "If you know it, you can message them now.",
                       isPresented: $showPinPrompt,
                       actions: [
                        .cancel("Not Now"),
                        // Next runloop turn, for the reason ThreadView's copy states (audit U2).
                        .plain("Use Chat Key") { DispatchQueue.main.async { showPinEntry = true } },
                       ])
            // On success the conversation is accepted server-side already; opening it is all that
            // is left, and the thread shows a live composer the moment its snapshot lands.
            .sheet(isPresented: $showPinEntry) {
                // The sheet already hands its success to the next runloop turn (audit U3), so the
                // push begins after the dismissal rather than fighting it.
                ChatPinEntrySheet(uid: otherUid, name: shownName,
                                  handle: handle.isEmpty ? nil : "@" + handle) { _ in goToChat() }
            }
            .darkAlert("Block \(shownName)?",
                       message: "Blocked users will not be able to call you or send you messages.",
                       isPresented: $showBlock,
                       actions: [
                        .cancel(),
                        .destructive("Block") {
                            // Flip first (audit, 2026-09-24): `setBlocked` only returns once the
                            // server answers, so offline the page kept offering Block after Block
                            // was pressed. Same for the three Block doors below.
                            blocked = true
                            Task {
                                if !(await ChatService.setBlocked(cid, true)) {
                                    await MainActor.run { blocked = false; blockFailed = true }
                                }
                            }
                        },
                        // The same pair the Report confirm already offers, from the other side. The
                        // two doors were not symmetrical: reporting could also block, but blocking
                        // could not also report, and blocking is the door people actually walk
                        // through first — you stop somebody reaching you, and only then think about
                        // telling anyone. Without this that thought costs finding a second screen.
                        .destructive("Block and Report") {
                            // Block as above, then the report sheet so a reason is chosen. Closing
                            // the sheet without sending leaves the block in place.
                            blocked = true
                            Task {
                                if !(await ChatService.setBlocked(cid, true)) {
                                    await MainActor.run { blocked = false; blockFailed = true }
                                }
                            }
                            DispatchQueue.main.async { openReport(preBlocked: true) }
                        },
                       ])
            // The report sheet (owner 2026-11-08): reasons, a confirm page with Block, and a thanks
            // page with Mute. It replaced the two-button Report alert.
            .sheet(item: $reportTarget) { ReportSheet(target: $0) }
            // ⛔ THE PAGE CLOSES AFTER THE DELETE. What he was looking at is a conversation that no
            // longer has a row on his list, so leaving him on it would mean the only way back is a
            // back button into a list that no longer holds the thing he came from.
            //
            // The wording says "on this device" rather than naming the other person, because the
            // one fact that matters here is whose copy goes: his. Theirs is untouched, and a dialog
            // that did not say so would be letting him think otherwise.
            .darkAlert("Delete this chat?",
                       message: "Every message in this chat will be removed from this device. The other person keeps their own copy.",
                       isPresented: $showDeleteChat,
                       actions: [
                        .cancel(),
                        .destructive("Delete Chat") {
                            Task {
                                await ChatService.deleteForMe(cid)
                                closePage()
                            }
                        },
                       ])
    }

    /// The private note from Edit (ContactNames, device-only — nothing here is ever sent, which is
    /// what lets the header say "only visible to you"). Read live from the store so saving the sheet
    /// updates this card instantly.
    private var contactNote: String {
        ContactNames.shared.card(for: otherUid).note.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Notes card (owner's reference screenshot): icon + "Notes" + "only visible to you", the note
    /// under it at 2 lines, and More only when there is a third line to reveal. Collapsed on every
    /// fresh open by construction — see the @State pair.
    @ViewBuilder private var notesCard: some View {
        let note = contactNote
        if !isSelf, !note.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                // Matched to the settings rows below it (Disappearing Messages / Sounds / Verify):
                // same 14pt gap, same 26pt icon column, and the title in the SAME plain body font —
                // it was 17pt semibold, which read as a heading rather than a row label (owner:
                // "Notes is looks bold and big, use the font size disappearing message uses").
                HStack(spacing: 14) {
                    Image("ic_notes").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 21, height: 21).frame(width: 26)
                    Text("Notes")
                    Spacer(minLength: 8)
                    Text("only visible to you")
                        .font(.system(size: 14)).foregroundStyle(.secondary)
                }
                // Derived, never stored: editing the note re-measures on the next body run with no
                // stale flag to clear.
                let overflows = Self.noteExceedsTwoLines(note, width: noteWidth)
                Group {
                    if overflows && !noteExpanded {
                        // "More" RIDES THE END OF LINE 2 rather than taking a line of its own (owner:
                        // "more button Follow line 2 dont make line 3"). SwiftUI cannot place a Button
                        // inside wrapped text, so it is concatenated as a text run and the block below
                        // takes the tap. The note is pre-trimmed to the longest prefix that still
                        // leaves room for the tail, so the label always lands ON the second line
                        // instead of being pushed off by the system's own truncation.
                        (Text(Self.noteCollapsedPrefix(note, width: noteWidth) + "… ")
                            + Text("More").foregroundStyle(Color.fariinAction).fontWeight(.semibold))
                            // audit P4: this tap target had no VoiceOver label or button trait.
                            .accessibilityLabel("Show more")
                            .accessibilityAddTraits(.isButton)
                    } else {
                        Text(note)
                    }
                }
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .lineLimit(noteExpanded ? nil : 2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Measure at the REAL rendered width: a 100-char note wraps to 2 or 3 lines
                    // depending on the device, so guessing by character count would show More on a
                    // note that already fits (and hide it on one that doesn't).
                    .background(
                        GeometryReader { g in
                            Color.clear.onChange(of: g.size.width, initial: true) { _, w in noteWidth = w }
                        }
                    )
                    .contentShape(Rectangle())
                    .onTapGesture {
                        guard overflows else { return }
                        withAnimation(.easeInOut(duration: 0.2)) { noteExpanded.toggle() }
                    }
                // Expanded: "Less" keeps its own row — there is no truncated line for it to ride.
                if overflows && noteExpanded {
                    Button("Less") {
                        withAnimation(.easeInOut(duration: 0.2)) { noteExpanded = false }
                    }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Color.fariinAction)
                    .buttonStyle(.plain)
                    .accessibilityLabel("Show less")
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .profileSurface(plain: cardColor)
        }
    }

    /// True when the note needs a third line at this width — the same font the card renders with.
    private static func noteExceedsTwoLines(_ note: String, width: CGFloat) -> Bool {
        guard width > 1, !note.isEmpty else { return false }
        let font = UIFont.systemFont(ofSize: 16)
        let box = CGSize(width: width, height: .greatestFiniteMagnitude)
        let height = (note as NSString).boundingRect(
            with: box, options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil).height
        return height > font.lineHeight * 2 + 1   // +1 absorbs rounding on the exact-2-line case
    }

    /// The longest prefix of `note` that still fits two lines once "… More" is appended.
    ///
    /// Without this the system truncates to fill both lines and the appended label has nowhere to
    /// go but a third line, which is the exact thing being avoided. Binary search over a note capped
    /// at 100 characters is ~7 measurements. The tail is measured SEMIBOLD, the weight it renders
    /// at, so the reserved room is never short.
    private static func noteCollapsedPrefix(_ note: String, width: CGFloat) -> String {
        guard width > 1 else { return note }
        let font = UIFont.systemFont(ofSize: 16)
        let limit = font.lineHeight * 2 + 1
        func fits(_ count: Int) -> Bool {
            let s = NSMutableAttributedString(string: String(note.prefix(count)) + "… ",
                                              attributes: [.font: font])
            s.append(NSAttributedString(string: "More",
                                        attributes: [.font: UIFont.systemFont(ofSize: 16, weight: .semibold)]))
            return s.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                  options: [.usesLineFragmentOrigin, .usesFontLeading],
                                  context: nil).height <= limit
        }
        let full = note.count
        if fits(full) { return note }
        var lo = 0, hi = full
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if fits(mid) { lo = mid } else { hi = mid - 1 }
        }
        // Trim a dangling space so the ellipsis sits flush against the last word.
        return String(note.prefix(lo)).trimmingCharacters(in: .whitespaces)
    }

    // Profile settings rows (standard order): Disappearing Messages, Sounds & Notifications,
    /// One row in the Plus colour, no chevron (it opens a sheet, not a page). See `showsGift`.
    private var giftCard: some View {
        infoRow("Gift Fariin Plus", "ic_gift", tint: PlusBadgeStyle.color, chevron: false) { showGift = true }
            .profileSurface(plain: cardColor)
    }

    // Verify Encryption. Wallpaper / Share / Clear / Report / Block now live in the "…" menu.
    private var settingsCard: some View {
        VStack(spacing: 0) {
            infoRow("Disappearing Messages", "ic_disappearing", value: disappearLabel, badge: "profile.disappearing") { showDisappear = true }
            rowDivider
            // Restricted chat (owner, 2026-10-03). Beside the timer: both are rules for the chat
            // that bind both people. See `ChatRestrictions`.
            // The owner's own icon (2026-10-04).
            infoRow("Restricted Chat", "ic_restricted_chat", value: chatRestricted ? "On" : "Off", badge: "profile.restricted") {
                showRestricted = true
            }
            rowDivider
            // The same glyph Settings uses for its Notifications row (owner: reuse that one).
            infoRow("Sounds & Notifications", "ic_notifications", value: muted ? "Muted" : "On", badge: "profile.sounds") { showSounds = true }
            rowDivider
            // ⛔ NO CHAT BUBBLE ROW HERE (owner 2026-11-07, "remove profile this card"): bubble
            // styles are reached from Settings > Appearance, the long-press menu and the wallpaper sheet.
            // ⚠️ THE SAME COLOUR AS THE TWO ROWS ABOVE IT, on his 2026-08-18 instruction. It wore
            // `.accentColor`, so on a profile it was the one blue line in a card of black ones — and
            // the accent is WHITE at night, which is its own trap (see the accent-is-white note).
            // Verifying is not a destructive action and not a link; it is the third setting in a
            // settings card, and it now looks like one. Block and Report keep their red, which says
            // something the others do not.
            infoRow("Verify Encryption", "ic_verify_encryption", badge: "profile.verifyEncryption") { showVerify = true }
        }
        .profileSurface(plain: cardColor)
    }

    // Groups this contact and I both belong to. "N Groups in Common" + Add-to-a-Group + the list;
    // "No Groups in Common" + Add-to-a-Group only (no list) when there are none.
    private var sharedGroups: [Conversation] {
        let me = AuthService.shared.uid ?? ""
        // Membership only — NOT isCleared (audit): swipe-deleting a quiet group's ROW while
        // remaining a member made it vanish from "Groups in Common", contradicting the header.
        return ConversationsRepository.shared.conversations
            .filter { $0.isGroup && $0.users.contains(otherUid) && $0.users.contains(me) }
            .sorted { $0.displayName(me).lowercased() < $1.displayName(me).lowercased() }
    }

    /// The group page's "N Members >" header: headline in the secondary grey, a chevron, and the
    /// whole line opens the full list. With no groups there is no list, so no chevron and no tap.
    private var groupsHeader: some View {
        let hasGroups = !sharedGroups.isEmpty
        return Button { showAllGroups = true } label: {
            HStack(spacing: 4) {
                Text(groupsHeaderText).font(.headline)
                if hasGroups { Image(systemName: "chevron.right").font(.subheadline.weight(.semibold)) }
                Spacer(minLength: 8)
            }
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .padding(.leading, 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!hasGroups)
        .accessibilityLabel(hasGroups ? "\(groupsHeaderText), See All" : groupsHeaderText)
    }

    private var groupsInCommonCard: some View {
        let me = AuthService.shared.uid ?? ""
        let groups = sharedGroups
        // The members card's rule: up to six rows; past six, the first five and See All.
        let hasMore = groups.count > groupsShown
        let shown = hasMore ? Array(groups.prefix(groupsShown - 1)) : groups
        return VStack(alignment: .leading, spacing: 0) {
            MemberCircleRow(icon: "plus", title: "Add to a Group") { showAddGroup = true }
            ForEach(shown) { g in
                groupDivider
                Button { openGroup = g } label: {
                    // A member row's shape: 36pt photo, the name, and the count where the rank goes.
                    HStack(spacing: 12) {
                        AvatarView(name: g.displayName(me), photoUrl: g.displayPhoto(me), size: 36)
                        Text(g.displayName(me)).font(.body).foregroundStyle(.primary).lineLimit(1)
                        Spacer(minLength: 8)
                        Text(g.memberCountLabel).font(.subheadline).foregroundStyle(MemberCircleRow.accessoryGrey)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if hasMore {
                groupDivider
                MemberCircleRow(icon: "chevron.down", title: "See All") { showAllGroups = true }
            }
        }
        .profileSurface(plain: cardColor)
    }

    /// The members card's separator, starting at the text: 16 in + the 36pt photo + 12.
    private var groupDivider: some View { Divider().padding(.leading, 64) }

    private func setMuted(_ until: Double) {
        muted = true; mutedUntil = until
        Task { await ChatService.setMute(cid, until: until) }
    }
    // "Muted until 1:12 PM" (today) / "Muted until 9 Jul, 1:12 PM" (later) / "Muted always" (standard).
    private var muteUntilLabel: String {
        let secs = mutedUntil / 1000
        if secs > Date().addingTimeInterval(3600 * 24 * 365 * 5).timeIntervalSince1970 { return "Muted always" }
        let date = Date(timeIntervalSince1970: secs)
        let t = Calendar.current.isDateInToday(date)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(date: .abbreviated, time: .shortened)
        return "Muted until \(t)"
    }

    // "Change Wallpaper" (from the "…" menu): pop back to the chat, then open the wallpaper picker.
    private func changeWallpaper() {
        let target = cid
        closePage()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            NotificationCenter.default.post(name: .openChatWallpaper, object: target)
        }
    }

    // One tappable row: icon, title, optional trailing value, chevron. `tint` colors icon+title.
    // The row itself is `ProfileInfoRow`, shared with the group info page.
    /// The report sheet for this person. Mute is offered when we have a chat to mute.
    /// `preBlocked`: opened from "Block and Report", the block is already done.
    private func openReport(preBlocked: Bool = false) {
        let hasChat = ConversationsRepository.shared.conversations.contains { $0.id == cid }
        reportTarget = ReportTarget(kind: .user, targetId: otherUid, cid: cid, personUid: otherUid,
                                    name: shownName, muteCid: hasChat ? cid : nil,
                                    onBlocked: { blocked = true }, preBlocked: preBlocked)
    }

    private func infoRow(_ title: String, _ icon: String, value: String? = nil,
                         tint: Color = .primary, chevron: Bool = true, badge: String? = nil,
                         action: @escaping () -> Void) -> some View {
        ProfileInfoRow(title: title, icon: icon, value: value, tint: tint, chevron: chevron, badge: badge, action: action)
    }

    /// The line between two rows of one card. The system's own `Divider` is resolved against the
    /// system background, so on a tinted card it reads as a scratch rather than as a separator —
    /// the palette carries its own, mixed from the same colour the card is made of.
    @ViewBuilder private var rowDivider: some View {
        if useAdaptive, let palette {
            Color(uiColor: palette.separator)
                .frame(height: 0.5)
                .padding(.leading, 56)
        } else {
            Divider().padding(.leading, 56)
        }
    }

    // Compact in the row (8h / 10m / 1w); the picker inside shows the full text.
    private var disappearLabel: String {
        disappearSeconds == 0 ? "Off" : ChatService.disappearShortLabel(disappearSeconds)
    }
    // MARK: - Sections

    // Their privacy audience, honored by MY client: am I allowed their photo/bio/calls?
    // "Contact" = we share a real conversation — which is what PrivacyPrefs.isContact tests
    // (a 1:1 with an actual last message). The old `source == .chat ||` shortcut treated ARRIVING
    // from a chat as proof, but a brand-new empty chat opened from an @handle search is also
    // "from a chat", so a stranger who never exchanged a word saw a My-Friends-only photo, bio and
    // live call tiles (audit). The callee-side call gate already used the message-history rule, so
    // the two disagreed.
    private var iAmContact: Bool { PrivacyPrefs.isContact(otherUid) }
    /// The photo's own "My Chats" test, the one `storage.rules` makes — see `mayViewPhotoOf`.
    private var mayViewPhoto: Bool { PrivacyPrefs.mayViewPhotoOf(otherUid) }
    /// audit P6: `targetPrivacy` starts empty and only fills in once `load()` answers; a missing
    /// key reads as "everyone" (`PrivacyPrefs.allows`'s own default), so the live check below was
    /// wide open for that whole gap. Before `load()` finishes this defers to `headerFacts` instead
    /// — it already applied the audience it knew about at open time (see its own note) — so the
    /// normal profile still paints on the first frame with no flicker, and one the cache never
    /// gated does not flash open behind a privacy map that has not spoken yet.
    private var photoAllowedNow: Bool {
        loaded ? PrivacyPrefs.allows(targetPrivacy, "photo", contactOfMine: mayViewPhoto) : headerFacts.hasPhoto
    }
    /// The circle's picture. `headerFacts` already applied the audience it knew about at open time;
    /// the live check stays as well, so a privacy map that lands DURING the visit still hides the
    /// picture. It can no longer move the layout — the image goes, the shape of the page does not.
    private var gatedPhotoUrl: String? {
        photoAllowedNow ? headerFacts.photoUrl : nil
    }
    /// What the HEADER draws: their tall crop when there is one, otherwise the avatar. Behind the
    /// same privacy gate as the avatar — a poster is the same photograph, so hiding one and showing
    /// the other would be a hole in the setting rather than a fallback.
    /// THE COVER, DECODED ONCE. `headerFacts` is settled in the initialiser and does not change
    /// mid-visit, so this is computed rather than stored and never re-decodes on a scroll — 30 pixels
    /// of JPEG, behind the same privacy gate as the picture it stands in for, because a cover of a
    /// photo I may not see is still that photo.
    private var headerThumb: UIImage? {
        guard photoAllowedNow else { return nil }   // audit P6: same gate as `gatedPhotoUrl`
        if let b64 = headerFacts.thumb, !b64.isEmpty,
           let data = Data(base64Encoded: b64), let ui = UIImage(data: data) { return ui }
        // ⚠️ AND THE ROUND AVATAR WHEN THE RECORD HAS NO THUMB — same photograph, already decoded.
        //
        // The thumb travels WITH the profile record, so a picture changed since this record was
        // fetched has none here, and the header drew nothing at all until the full poster finished
        // downloading ("new profile picture … is appearing late"). The avatar for the same person is
        // in the cache from the chat list, and a small copy of the right photograph beats an empty
        // header for the second it takes the large one to arrive.
        guard let avatar = gatedPhotoUrl, !avatar.isEmpty else { return nil }
        return DiskImageCache.shared.smallImageSync(avatar)
    }

    private var gatedPosterUrl: String? {
        photoAllowedNow ? headerFacts.posterUrl : nil   // audit P6: same gate as `gatedPhotoUrl`
    }

    /// Fariin Plus animatedAvatar: whose video may play on this page (my own on my own page).
    private var videoSubject: String { isSelf ? (AuthService.shared.uid ?? "") : otherUid }
    /// Their video, behind the same gate as the photo (the Storage rules hold it to the photo's own
    /// audience too). nil = the photo alone, which is also what everyone without the video sees.
    private var heroVideo: AvatarVideo? {
        photoAllowedNow && headerFacts.hasPhoto ? AvatarVideoIndex.shared.playable(videoSubject) : nil
    }
    /// ⛔ TIDIED ON THE WAY OUT, BECAUSE THE STORED STRING CANNOT BE REACHED (owner 2026-08-22: "old
    /// users still using bio spaces, can you clear that bio").
    ///
    /// The bio field refuses blank lines now and cleans its own on save, but that only ever helps the
    /// person doing the typing. A bio written before the rule is on somebody ELSE's account: nobody
    /// here can edit it, and it will keep arriving with its blank lines until its owner happens to
    /// open their own profile and press Save. His screenshot is one of those — a stranger's bio
    /// spreading four words down a whole page.
    ///
    /// So the READER tidies it. Display-side is the right side for this anyway: it needs no
    /// migration, it fixes every old bio at once including ones written by people who never update,
    /// and a page that cannot be broken by the data it is given is worth more than a one-off sweep
    /// through the database.
    /// Raise the confirmation, then take it away. Deliberately the same 1.5s and the same pair of
    /// curves the story viewer's `flashSentToast` uses, so the app has one way of saying "done".

    private func flashShareToast(_ text: String) {
        shareToast = text
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { shareToastShown = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation(.easeOut(duration: 0.25)) { shareToastShown = false }
        }
    }

    private var gatedAbout: String {
        // No `loaded` gate here on purpose: `load()` writes `about` and `targetPrivacy` in the same
        // step (cached peer first, then the fetch), so a bio is never on screen without the privacy
        // map it came with. Gating on `loaded` would blank the bio on the first frame and shift the page.
        guard PrivacyPrefs.allows(targetPrivacy, "bio", contactOfMine: iAmContact) else { return "" }
        return Limits.oneParagraph(about, max: Limits.bioChars)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The backdrop behind the hero: their own photo, blurred, fading into the page.
    ///
    /// NO PHOTO IS NEVER A GREY BOX. The app already gives every name a fixed pair of colours
    /// (`AvatarPalette.gradient(for:)`, chosen by hashing the name) and fills their letter avatar
    /// with it. The cover reuses that exact pair, so kasim's profile is violet from top to bottom and
    /// it is the SAME violet as his circle in the chat list. The colour follows the person around the
    /// app instead of being decoration invented for this screen.
    ///
    /// Drawn behind the hero rather than replacing it, so the story ring, the tap routing and the
    /// avatar's geometry reporting are all untouched.
    @ViewBuilder private var heroBackdrop: some View {
        // ⛔ NOTHING AT ALL WITHOUT A PHOTOGRAPH (owner, 2026-08-20: "non profile users plz remove
        // top color").
        //
        // This is the letter gradient at 40%, and on somebody with a picture it is a soft echo of
        // the avatar under the name. On somebody without one it is the whole top of the page tinted
        // by a colour derived from their NAME — pink for one contact, teal for the next, with
        // nothing on screen it belongs to. A plain page is the honest state, and the light and dark
        // it already follows come free with it.
        if hasPhotoHeader {
        GeometryReader { geo in
            let minY = geo.frame(in: .named("profileScroll")).minY
            // Pull-to-stretch: minY goes POSITIVE as the scroll rubber-bands.
            let stretch = max(0, minY)
            LinearGradient(colors: AvatarPalette.gradient(for: shownName),
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                // SOFTENED, not raw. The same colour that is right on a 44pt circle is a shouting
                // block across a whole header, and at full strength the yellow and cyan in the
                // palette make the name on top hard to read. Drawing it at part opacity over the
                // page lets the page do the softening, which also means it lands correctly in dark
                // mode (deepened, not bleached) with no second set of hand-tuned colours.
                .opacity(0.40)
                // SCALE, never a frame change. Resizing re-measures the view every frame of the
                // pull; scaling is a GPU transform. `.bottom` anchor so it grows upward off-screen
                // and the join with the page below never moves.
                .scaleEffect(x: 1, y: 1 + (stretch / max(geo.size.height, 1)), anchor: .bottom)
                // Fades to the page colour so the cards below sit on the normal grey with no seam.
                // Measured from the BOTTOM, not as a fraction: the overshoot above changes the total
                // height, and a fractional stop would slide the fade up into the avatar with it.
                .mask(LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: max(0, 1 - 120 / max(geo.size.height, 1))),
                    .init(color: .clear, location: 1),
                ], startPoint: .top, endPoint: .bottom))
                // Published so the nav bar can fade its own copy of the name in as this leaves.
                .preference(key: HeroOffsetKey.self, value: minY)
        }
        // Full bleed: the hero is inside the 16pt page inset, and a cover that stopped at that inset
        // would read as a card rather than a header.
        .padding(.horizontal, -16)
        // UP BEHIND THE BARS. The hero begins below the safe area, so a backdrop sized to the hero
        // began there too and left a white strip across the status bar and nav bar (owner
        // screenshot). `ignoresSafeArea` alone does not help here: this is a background inside
        // scrolling content, and the scroll view's own inset is what is holding it down. Reaching up
        // by a fixed overshoot is what actually gets it behind the bar; anything past the top of the
        // screen is clipped and costs nothing, which is why the number is generous rather than
        // measured.
        .padding(.top, -180)
        .allowsHitTesting(false)
        }
    }

    /// How far the header has scrolled away, 0 (at rest) to 1 (gone). ONE number, so everything that
    /// reacts to the scroll stays in step; separate triggers per element drift apart by a frame and
    /// read as loose. Clamped, so flinging cannot push anything past its end state.
    ///
    /// ⚠️ NOTHING READS IT TODAY. Its two consumers were the collapsed name in the bar, removed on
    /// the owner's word (see the toolbar note), and the bar's background, which is driven off where
    /// the PHOTO is instead — 96pt of scroll against a 393pt photo were never the same question. It
    /// is kept because `heroOffset` is still measured and reported, and this is what that
    /// measurement means; anything added to this bar next will want it rather than a second reading.
    private var collapse: Double {
        min(1, max(0, Double(-heroOffset) / 96))
    }

    /// Per-story seen flags for the hero ring; one unseen arc while nothing is loaded (it is hidden then).
    private var heroRingSeen: [Bool] {
        let _ = storySeenTick
        guard let g = publicStory, !g.stories.isEmpty else { return [false] }
        return StoryPrefs.seenFlags(g.stories, upTo: g.lastViewedAt)
    }

    private var hero: some View {
        VStack(spacing: 6) {
            ZStack {
                // Story ring (the reference app/the reference app pattern): a colored gradient ring means this person has
                // an active public story — tap the avatar to watch it instead of opening the photo.
                //
                // ALWAYS RENDERED, only faded: the ring is wider than the avatar, so rendering it
                // conditionally resized this ZStack (88 → 100) the moment the async story lookup
                // landed — the page visibly re-arranged itself a beat after opening. Reserving the
                // space (same trick as the @handle line below) means the ring can only fade in, and
                // nothing ever moves.
                // ⛔ THE APP'S OWN RING (owner 2026-11-05): was the old pink-orange-yellow; now
                // `StoryRingView`, one arc per story, its gradient and its watched grey.
                StoryRingView(seen: heroRingSeen, lineWidth: 3)
                    .frame(width: 132, height: 132)   // the photo below plus the same 6pt gap
                    .opacity(publicStory != nil && !chromeHiddenForPhoto ? 1 : 0)
                    .animation(.easeOut(duration: 0.2), value: publicStory != nil)
                // ⛔ 120, NOT 88 — owner, 2026-09-26, the no-photo circle ringed: "the circle looks
                // small". The ring above and the flight radius below move with it.
                AvatarView(name: shownName, photoUrl: gatedPhotoUrl, size: 120,
                           onPhotoResolved: { heroHasPhoto = $0 })
                    // Fariin Plus animatedAvatar: their video over the photo, muted and looping.
                    .overlay {
                        if let heroVideo {
                            AvatarVideoLayer(uid: videoSubject, video: heroVideo)
                                .frame(width: 120, height: 120)
                                .clipShape(Circle())
                                .allowsHitTesting(false)
                        }
                    }
                    // The viewer IS this avatar while open — hide the original so the morph reads
                    // as one circle leaving and returning, not a copy floating over it.
                    .opacity(showProfilePhoto ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { avatarFrame = $0 }
            }
            .contentShape(Circle())
            // ⚠️ THE FLIGHT'S SOURCE, AND THE REASON THIS PROFILE GETS ANOTHER MAINSTREAM MESSENGER'S CIRCLE.
            //
            // The radius is HALF THE SIDE, which is the whole shape system: `StoryCardMorph` reads
            // the number its source reports and runs a circular flight when it is half the short
            // side — a square crop, a fully round mask, at every fraction rather than only at the
            // landing. Report anything smaller here and the story grows out of this circle as a
            // rounded rectangle, which is exactly what the chat-row ring did before the morph
            // learned the difference.
            //
            // 120 is `AvatarView(size: 120)` above. One number, stated once.
            .modifier(MediaRectReporter(id: "profile-story", scope: .storyRow, cornerRadius: 60))
            .onTapGesture {
                // What the eye sees, not what the url says — no picture means nothing to open.
                let hasPhoto = heroHasPhoto
                // ⛔ TAP = STORY, HOLD = PHOTO, NO SHEET (owner 2026-11-08): the story when there is
                // one, else the photo. A long press (below) always opens the photo.
                if let s = publicStory { openProfileStory(s, from: "profile-story") }
                else if hasPhoto { openProfilePhoto() }
            }
            .onLongPressGesture(minimumDuration: 0.4) {
                guard heroHasPhoto else { return }
                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                openProfilePhoto()
            }
            // Attached HERE, on the hero, not on the outer chain that already carries three alerts:
            // stacking presentations on one view is what made the Edit Photo sheet never appear.
            // Bottom sheet, not confirmationDialog: on iOS 26 the system dialog anchors itself to the
            // avatar as a little callout bubble, and the user wants a sheet from the bottom.
            // TAPPABLE HERE, and only here. A profile is the one screen where a tap on the mark
            // cannot have meant something else, and it is where somebody goes when they actually
            // want to know who this is. Anybody can type a tick into their display name; a real one
            // opens a sheet that says what was checked, and a typed one does nothing at all.
            HStack(spacing: 6) {
                Text(shownName).font(.title.weight(.bold))
                    .holdToCopy(shownName)   // owner 2026-11-11: hold to copy, a glass "Copy" pill
                VerifiedMark(uid: otherUid, size: 20, explains: true)
                PlusBadge(uid: otherUid, size: 20, opensPage: true)   // Fariin Plus, after the tick
            }
            // Always reserve the @handle line (a space when it hasn't loaded yet) so the
            // async profile fetch fills it in WITHOUT pushing the action tiles down — that
            // height change was the up/down "jump" when opening a profile from Calls (cold
            // data) vs from a chat (warm). Reserving the row makes both equally smooth.
            Text(handle.isEmpty ? " " : "@\(handle)")
                .font(.body).foregroundStyle(.secondary)   // owner 2026-10-10: one size, as My Profile
                .frame(minHeight: 22)
                .holdToCopy(handle.isEmpty ? "" : "@\(handle)")
            // Bio shown as centered text under the handle (like a group's description under the member
            // count) — not a labeled "bio" card.
            if !gatedAbout.isEmpty {
                Text(gatedAbout)
                    .font(.subheadline).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32).padding(.top, 2)
                    // A bio is variable height, so it can't be pre-reserved like the @handle line.
                    // The cache above removes the shift entirely for profiles we've seen; on a genuine
                    // first-ever open this makes it ease in rather than snap.
                    .transition(.opacity)
            }
            // ⛔ THEIR LINKS, DIRECTLY UNDER THE BIO — owner, 2026-09-11, his third screenshot: two
            // small capsules between the bio and the row of action circles. Drawn by one shared
            // view so this header and the poster one below cannot drift apart.
            ProfileLinkChips(links: links, tint: linkTint)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 20)
        .padding(.bottom, 14)
        .background(heroBackdrop)
        .animation(.easeOut(duration: 0.22), value: gatedAbout)
    }

    // Native menu (pops up) instead of a custom action sheet. When ALREADY muted, the menu is just
    // "Muted until <time>" + Unmute — the durations only appear when the chat is unmuted. NOT on
    // your own profile (audit): its "me_me" cid has no conversation, so picking a duration wrote a
    // mutedBy map into a phantom server doc. Shared by both headers so the two can never drift.
    @ViewBuilder private var muteMenuItems: some View {
        if muted {
            Section(muteUntilLabel) {
                Button("Unmute") { muted = false; mutedUntil = 0; Task { await ChatService.setMute(cid, until: 0) } }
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

    // MARK: - Modern header

    private var posterHeader: some View {
        ProfilePosterHeader(
            name: shownName,
            // The TALL crop, falling back to the avatar. The avatar keeps its own url everywhere
            // else on this page — the toolbar circle, the classic hero, the story lookup — because
            // those are all the round one.
            photoUrl: gatedPosterUrl,
            scrollSpace: "profileScroll",
            // The cover that came down with the record, so the header never has to draw a letter for
            // somebody who plainly has a photograph. See `UserProfile.photoThumb`.
            placeholder: headerThumb,
            onPhotoRect: { notePosterRect($0) },
            // The artwork's own rect, so the viewer starts on the picture that is on screen.
            onArtworkRect: { posterRects.art = $0 },
            // ⛔ NOT WRITTEN TO `heroOffset` — owner 2026-10-18, scroll lag. Nothing reads
            // `collapse` (see its note), and writing the offset every frame re-ran this whole page
            // for nothing. Put it back only together with something that reads it.
            onScroll: { _ in },
            // A tap is the PHOTO, always. The story has its own control in the toolbar now, so the
            // "which did you mean" sheet the round avatar needed is gone from this path.
            onTap: { openProfilePhoto() },
            // NO LAYOUT FEEDBACK FROM THE DOWNLOAD. A failed load means "offline" as often as it
            // means "gone", and either way the answer lands seconds after the page did. The header
            // draws their letter on their own colour while it has no bitmap, which is a real large
            // avatar rather than a slab, so there is nothing left for a late answer to correct.
            // While the viewer is open the photo IS the viewer — hiding the header's copy keeps it
            // one picture moving rather than two stacked on each other. The wash stays, so the page
            // behind the viewer keeps its background.
            photoHidden: showProfilePhoto,
            // THE ONE NUMBER BOTH SIDES READ. With the adaptive page on, the photo dissolves into
            // the very colour the page begins with, so there is nothing left at the join to see.
            // Off, it is the grouped background it has always arrived at.
            fadeInto: posterFadeInto,
            // The round photo stands in if the tall crop cannot be fetched (2026-09-29).
            fallbackUrl: gatedPhotoUrl,
            // Fariin Plus animatedAvatar: their video over the header photo.
            videoUid: videoSubject,
            video: heroVideo,
            caption: { posterCaption($0) },
            actions: { glassActions }
        )
    }

    /// Name, @handle and bio, sitting on the photo. Same content and the same anti-jump trick as the
    /// classic hero: the @handle line is always reserved, so the async profile fetch fills it in
    /// without pushing the buttons down.
    private func posterCaption(_ pageInk: Color) -> some View {
        // The look (white words on a soft dark fade, owner 2026-11-09) lives in `ProfilePosterCaption`,
        // shared with the Fariin Plus preview of this header.
        _ = pageInk
        return ProfilePosterCaption(name: shownName, handle: handle, about: gatedAbout,
                                    links: links, linkTint: linkTint) {
            VerifiedMark(uid: otherUid, size: 20, explains: true)
            PlusBadge(uid: otherUid, size: 20, opensPage: true)   // Fariin Plus, after the tick
        }
    }

    /// The five actions as icon-only glass circles, on BOTH headers — the labelled pills they
    /// replaced are gone, so there is one row to keep right instead of two that drift. Order runs
    /// glow, call, mute, search, more; the call circle holds both kinds of call in a menu, and the
    /// voice circle the reference row starts with is what Glow took.
    ///
    /// Every rule the pills enforced is enforced here: a blocked person cannot be called, your own
    /// profile cannot call itself, and Search only appears where there is a chat to search.
    private var glassActions: some View {
        // ⚠️ `allowsHitTesting`, NOT `.disabled`. Disabled would grey every circle out, and the whole
        // point of the preview is to show what these look like to somebody else. They are drawn
        // exactly as they are and simply do not answer a finger.
        actionsRow.allowsHitTesting(!isPreview)
    }

    private var actionsRow: some View {
        HStack(spacing: 0) {
            // ⛔ MESSAGE IS THE FIRST ACTION ANYWHERE THERE IS NO CHAT ALREADY UNDER THE PROFILE —
            // his 2026-08-18 report: opening somebody's profile from their story left him with no way
            // to write to them. It was offered from the CALLS list only, and a story is the same
            // situation: a profile reached from somewhere that is not the conversation.
            //
            // From a chat it stays hidden, because the chat is the screen underneath and a button
            // that goes back where you came from is not an action.
            //
            // `!isSelf` because my own story opens my own profile, and `!blocked` for the reason the
            // call buttons already carry: an action offered to somebody you have blocked is a button
            // that can only disappoint.
            if source != .chat, !isSelf, !blocked {
                Button { tapMessage() } label: { PosterActionIcon(icon: "message.fill", onPhoto: hasPhotoHeader, label: "Message") }
                    .tint(.primary)
                    .accessibilityLabel("Message")
            }
            // THE CALL BUTTONS STAY ON THE PROFILE even when the person refuses calls (owner
            // 2026-08-04: "why you are hiding call voice and call video button… plz show that
            // button, and when users click show sheet"). Hiding them answered the question before
            // it was asked, and left you looking at a profile with a hole in it and no explanation.
            // Pressing one now says why, in the sheet built for exactly that.
            //
            // BLOCKED still hides them, and that is a different thing: it is MY decision about
            // them, not theirs about me, and a button that says "you blocked this person" is not
            // information anybody needs on their own screen.
            if !isSelf && !blocked {
                // The call screen opens the same way from here as from anywhere else (2026-10-04):
                // one presentation in `CallContainer`, no zoom out of this circle.
                // ⛔ GLOW TOOK THE VOICE-CALL BUTTON'S PLACE — owner, 2026-09-02: "remove voice call
                // button to change Glow button". Glow is the thing he wants people to reach on
                // somebody's profile, and the row keeps its five circles rather than growing a
                // sixth. Voice did not lose the profile, it moved: it lives in the call button's
                // menu now — see `callMenuButton`.
                //
                // ⚠️ TWO DOORS TO ONE ACTION, HIS ASK: this button AND "Glow Story" in the ••• menu
                // below. They call the same thing — a second door is only a second door.
                if AppFeatures.glow {   // hidden 2026-10-10
                    glowActionButton
                    callMenuButton
                } else {
                    // Owner 2026-10-11: with Glow hidden, voice gets its own circle back and the
                    // video circle dials straight away. Same `startCall`, same `fromProfile: true`.
                    Button { CallService.shared.startCall(to: otherUid, name: name, photo: photoUrl,
                                                          video: false, fromProfile: true) } label: {
                        PosterActionIcon(icon: "phone.fill", onPhoto: hasPhotoHeader, label: "Voice")
                    }
                    .tint(.primary)
                    .accessibilityLabel("Voice call")
                    Button { CallService.shared.startCall(to: otherUid, name: name, photo: photoUrl,
                                                          video: true, fromProfile: true) } label: {
                        PosterActionIcon(icon: "video.fill", onPhoto: hasPhotoHeader, label: "Video")
                    }
                    .tint(.primary)
                    .accessibilityLabel("Video call")
                }
            }
            if !isSelf {
                Menu { muteMenuItems } label: {
                    PosterActionIcon(icon: muted ? "ic_bell" : "ic_bell_off", onPhoto: hasPhotoHeader,
                                     label: muted ? "Unmute" : "Mute")
                }
                .tint(.primary)
                .accessibilityLabel(muted ? "Unmute" : "Mute")
            }
            if source == .chat && !isSelf {
                Button { onSearch() } label: { PosterActionIcon(icon: "magnifyingglass", onPhoto: hasPhotoHeader, label: "Search") }
                    .tint(.primary)
                    .accessibilityLabel("Search")
            }
            if !isSelf {
                Menu { moreMenuItems } label: { PosterActionIcon(icon: "ellipsis", onPhoto: hasPhotoHeader, label: "More") }
                    .tint(.primary)
                    .accessibilityLabel("More")
            }
        }
    }



    /// BOTH KINDS OF CALL BEHIND ONE CIRCLE — owner, 2026-09-05, circling the video button: tapping
    /// it opens a menu offering "Voice call" and "Video call" instead of dialling video where his
    /// finger lands.
    ///
    /// This is also where voice comes home. Glow took the voice circle in September, which left the
    /// profile with one call button and no way to place a voice call from it; a menu gives both
    /// kinds a place again without adding a sixth circle to a row he has already signed off.
    ///
    /// ⚠️ NEITHER CALL IS STARTED ANY DIFFERENTLY. Both items call the same `startCall` this button
    /// called, with the same `fromProfile: true`. That flag is not decoration: it tells `CallService`
    /// to raise the "this person does not take calls" sheet on THIS page rather than on a screen the
    /// user has already walked away from, and the block gate sits inside `startCall` where it covers
    /// every dial site at once. Dropping either would be a silent hole in the privacy answer.
    ///
    /// The label is the same `PosterActionIcon`, and `Menu` is the shape Mute and ••• already use in
    /// this row, so the glass circle is unchanged.
    private var callMenuButton: some View {
        Menu {
            Button { CallService.shared.startCall(to: otherUid, name: name, photo: photoUrl,
                                                  video: false, fromProfile: true) } label: {
                Label("Voice call", systemImage: "phone")   // owner 2026-10-10: outline
            }
            Button { CallService.shared.startCall(to: otherUid, name: name, photo: photoUrl,
                                                  video: true, fromProfile: true) } label: {
                Label("Video call", systemImage: "video")   // outline
            }
        } label: {
            PosterActionIcon(icon: "video.fill", onPhoto: hasPhotoHeader, label: "Call")
        }
        .tint(.primary)
        .accessibilityLabel("Call")
        // No zoom source any more (2026-10-04): every call opens through the one presentation in
        // `CallContainer`, the same from here as from the chat header.
    }

    /// GIVE OR TAKE BACK A GLOW, from the profile — his 2026-09-02 design, and the only place in
    /// the app a glow can be given.
    ///
    /// ⚠️ GIVING IS ONE TAP; TAKING BACK ASKS. They are not symmetrical acts: giving a glow is
    /// generous and instantly undoable, while removing one silently cuts somebody out of an
    /// audience they are currently in. His words: "when he click Glowing show context menu remove
    /// glowing" — so the second state is a MENU, not a toggle that fires on touch.
    /// ⛔ NEITHER STATE UNTIL THE RELATIONSHIP IS KNOWN (from the parked 09-05 Glow fixes, landed
    /// 2026-09-28). Before the glow listeners answer, `isGlowing` is false for everybody, so a person
    /// you already glow showed "Glow Story" and a tap tried to give it again. Held dimmed and inert
    /// until the relationship has loaded; a failed load keeps it inert rather than guessing.
    private var glowRelationshipKnown: Bool { glow.hasLoaded && !glow.hasFailed }

    @ViewBuilder private var glowActionButton: some View {
        if !glowRelationshipKnown {
            // A failed load is asked again on a tap (loading audit 2026-11-17); it stays dimmed and
            // does nothing else until the relationship is known.
            PosterActionIcon(icon: GlowStyle.icon, onPhoto: hasPhotoHeader, label: "Glow")
                .opacity(0.35)
                .contentShape(Rectangle())
                .onTapGesture { if glow.hasFailed { glow.retryIfFailed() } }
                .accessibilityLabel("Glow Story")
                .accessibilityHint("Loading")
        } else if glow.isGlowing(otherUid) {
            Menu {
                // ⛔ THE GLOW MARK ON THE REMOVE ROW, NOT AN ✕ — owner, 2026-09-05, with a shot of
                // this row. The ✕ described the mechanic, which is that a row closes something; the
                // mark names the thing being taken away. Filled is the glyph a live glow already
                // wears everywhere else in the app, so the row shows exactly what ends.
                //
                // The role is still `.destructive`, so the row is still red and still asks before
                // anything happens — his rule that removing is never a bare tap. The mark is a
                // template image, so it takes that red the same way the ✕ did; the wording and the
                // action are untouched and only the glyph changed.
                Button(role: .destructive) { glow.remove(to: otherUid) { if $0 != nil { glowWriteFailed = true } } } label: {   // 2026-09-24 fix-all #196
                    Label { Text("Remove Glowing") } icon: { GlowStyle.mark(20, filled: true) }
                }
            } label: {
                // ⛔ THE GLOW MARK, FILLED — NOT `checkmark.seal.fill`, 2026-09-11 audit.
                //
                // ⚠️ THAT SYMBOL IS THE VERIFIED BADGE. `VerifiedMark` draws a sealed tick on this
                // very page, inches from this button, to mean "this account is official" — so a
                // profile you were merely glowing showed the verified glyph on its action row, and
                // the one thing a messenger must never be ambiguous about is which accounts are
                // verified. It was a stand-in from before the feature had its own drawing.
                //
                // `ic_glow_fill` is that drawing, it already exists, and the filled weight is what a
                // live glow wears everywhere else in the app — including the Remove row directly
                // below this one, which was already using it. The two now match.
                PosterActionIcon(icon: GlowStyle.iconFill, onPhoto: hasPhotoHeader, label: "Glow")
            }
            .tint(.primary)
            .accessibilityLabel("Remove Glowing")
        } else {
            // ⛔ THE EXPLAINER STANDS BETWEEN THE TAP AND THE GIVE — owner, 2026-09-02: "when the
            // user clicks Glow on a profile, show a sheet explaining what Glow is… only when they
            // want to GIVE a glow, not when they want to remove one". Both give doors go through it;
            // the Remove branch above is untouched, which is the asymmetry he asked for.
            Button { showGlowIntro = true } label: {
                // `PosterActionIcon` already knows an "ic_*" asset from an SF Symbol name, so his
                // drawing needed nothing here beyond the new name.
                PosterActionIcon(icon: GlowStyle.icon, onPhoto: hasPhotoHeader, label: "Glow")
            }
            .tint(.primary)
            .accessibilityLabel("Glow Story")
        }
    }

    /// The ••• menu's Glow entry — the second of his two doors. Same two states as the button.
    @ViewBuilder private var glowMenuItem: some View {
        if !glowRelationshipKnown {
            // Same hold as the button: shown, not tappable, until the relationship is known.
            Button { } label: { Label { Text("Glow Story") } icon: { GlowStyle.mark(20) } }
                .disabled(true)
        } else if glow.isGlowing(otherUid) {
            // Same row as the button's menu, down to the glyph — see `glowActionButton`. Two doors
            // to one action means two rows that have to read identically, or the second door looks
            // like a different action.
            Button(role: .destructive) { glow.remove(to: otherUid) { if $0 != nil { glowWriteFailed = true } } } label: {   // 2026-09-24 fix-all #196
                Label { Text("Remove Glowing") } icon: { GlowStyle.mark(20, filled: true) }
            }
        } else {
            // Same door, same sheet — see `glowActionButton`.
            Button { showGlowIntro = true } label: {
                Label { Text("Glow Story") } icon: { GlowStyle.mark(20) }
            }
        }
    }

    // Shareable contact link (opens/starts a chat with this user in Fariin).
    // Owner, 2026-10-03: the link alone. The card drawn from it already shows the name and photo,
    // so the "Chat with … on Fariin:" line only repeated it. With no handle there is no link, and
    // the line is all there is to send.
    private var shareText: String {
        handle.isEmpty ? "Chat with \(name) on Fariin" : KulanApp.userLink(handle: handle)
    }

    // The most recent real call with this person (nil if none) — drives the call-log card.
    private var lastCall: CallEntry? {
        CallsRepository.shared.calls.filter { $0.cid == cid }.max { $0.date < $1.date }
    }

    private var callLogCard: some View {
        Group {
            if let call = lastCall {
                VStack(alignment: .leading, spacing: 8) {
                    Text(call.date.formatted(.dateTime.month(.abbreviated).day().year()))
                        .font(.subheadline).foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        // Direction + kind from the entry itself (audit: this card hardcoded "voice
                        // call" for video calls, and used raw `missed` — my own unanswered outgoing
                        // call showed as a red "Missed". missedIncoming is the standard rule the
                        // Calls tab already follows.)
                        Image(systemName: call.missedIncoming
                              ? (call.video ? "video.slash.fill" : "phone.down.fill")
                              : (call.mine ? "phone.arrow.up.right" : "phone.arrow.down.left"))
                            .foregroundStyle(call.missedIncoming ? .red : .secondary)
                        Text({
                            let kind = call.video ? "video call" : "voice call"
                            if call.missedIncoming { return "Missed \(kind)" }
                            return call.mine ? "Outgoing \(kind)" : "Incoming \(kind)"
                        }())
                        Spacer()
                        Text(call.date.formatted(date: .omitted, time: .shortened))
                            .foregroundStyle(.secondary)
                    }
                    .font(.subheadline)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                // 24, matching every other card on this screen (the sections below, the action tiles, the
                // media card). This one was left at 14, so it sat directly above a 24 card with visibly
                // tighter corners - the mismatch the user circled. `.continuous` is the Apple curve.
                .profileSurface(plain: cardColor)
            }
        }
    }

    /// ⛔ ONE SIZE, ONE RADIUS, ONE GAP FOR EVERY TILE IN THE ROW. He circled a row whose tiles did
    /// not agree with each other, so the three numbers are named once here and read by both kinds of
    /// tile — the grey placeholder and the photograph are literally the same square, one of them
    /// with a picture in it, and they cannot drift apart again.
    ///
    /// 84 is the height this row already had, and the height the page reserves for it while the
    /// media loads, so nothing on the page moves when the real thumbnails land.
    ///
    /// 12 is half the card's own 24. The strictly concentric value would be 10 (the card's 24 less
    /// the 14pt inset the tiles sit at); 2pt over that is invisible at this size, and it reads as a
    /// rounded thumbnail rather than a slightly-softened square, which is what his concept draws.
    ///
    /// 8 is the page's own rhythm, and it is the gap between every pair of tiles including the
    /// placeholders — evenly spaced was the other half of what he asked for.
    /// (The four numbers live on `ProfileMediaCard` now, shared with the group info page.)

    /// ALL MEDIA AS ONE CONTAINER — his 2026-09-05 concept. The heading sits at the top left of the
    /// card and "See All ›" at the top right, on one line, with a single row of thumbnails beneath
    /// them that runs off the right edge of the card so the row says it scrolls without a control
    /// having to say so.
    ///
    /// Two things moved to get there. The heading came IN from the page (which is why the section
    /// above no longer draws a `sectionHeader`), and "See All" came UP from the bottom of the card
    /// to the end of the heading line — the card now reads in the order he drew it.
    ///
    /// ⚠️ THE ROW RUNS THE FULL WIDTH OF THE CARD AND THE CARD CLIPS IT. The scroll view used to sit
    /// inside the card's padding and clip 14pt short of the edge, which stopped the tiles dead in
    /// open space and is what made the row look like it ended rather than continued. Now the inset
    /// is on the row's CONTENT, so the first tile still lines up under the heading while the last
    /// visible one is cut by the card itself.
    ///
    /// Nothing about what a tile opens, or where the media comes from, is touched here.
    private var mediaCard: some View {
        // Shared with the group info page (`ProfileMediaCard`). Videos → the PLAYER (audit: they
        // went to the image viewer, whose loader guards on imageUrl and spun forever).
        ProfileMediaCard(cid: cid, media: media, hint: mediaHint, cardColor: cardColor,
                         onOpen: { m in if m.isVideo { viewerVideo = m } else { viewerImage = m } },
                         onSeeAll: { showAllMedia = true })
    }

    // MARK: - Logic


    private func load() async {
        // Your OWN profile (opened from your story): otherUid is "" and the "me_me" cid has no
        // conversation doc — the peer fetch below returned nil, so your @handle and bio never
        // loaded (audit). Read them from the profile store's own record instead.
        if isSelf {
            if let mine = ProfileStore.shared.me {
                handle = mine.handle; about = mine.about; links = mine.links
            }
            loaded = true
            return
        }
        // The media strip from this chat's messages already in memory, BEFORE any network read
        // (2026-11-17 loading audit: it waited behind three round trips). The fuller pass below
        // replaces it the same way as before.
        if !cid.isEmpty, media.isEmpty, let local = ThreadMessageCache.shared.messages(for: cid) {
            let localMedia = local
                .filter { ($0.isImage || $0.isVideo || $0.isAlbum) && !$0.predatesThisDevice && !$0.viewOnce }
                .reversed()
                .flatMap { $0.expandedGalleryItems(cid: cid) }
            if !localMedia.isEmpty { media = Array(localMedia) }
        }
        // Paint from Firestore's LOCAL cache first (no network): for anyone we've opened before, the
        // @handle and bio are there on the first frame, so the page doesn't shift when the server
        // fetch lands. The fetch below still runs and corrects anything stale.
        if handle.isEmpty, about.isEmpty, let c = await ProfileStore.shared.cachedPeer(otherUid) {
            handle = c.handle; about = c.about; targetPrivacy = c.privacy; links = c.links
        }
        if let p = await ProfileStore.shared.fetch(otherUid) {
            handle = p.handle; about = p.about; targetPrivacy = p.privacy; links = p.links
            // Audit round 2, A4 (2026-11-26): the bio doc's rule keeps their Bio audience on the
            // server and is used only as a gate. Refused = hidden; allowed or no answer = keep
            // `users.about` under `gatedAbout` as before. Its own task, so nothing here waits on it.
            let bioUid = otherUid
            Task { @MainActor in
                if await ProfileStore.shared.bioVisibleToMe(bioUid) == false { about = "" }
            }
            // ⛔ A PHOTO LEARNED AFTER THE PAGE OPENED IS SHOWN — owner, 2026-09-27, a person with a
            // photo drawn as a silhouette for the whole visit. The layout is decided on the first
            // frame (so it never jumps), from what this phone already knew; when that was nothing,
            // the fetch a moment later found the photo and the page ignored it. Letter → photo is
            // allowed now, once, and only when the profile really has one this viewer may see.
            // ⛔ AND A RECENT REFUSAL IS ASKED AGAIN, NOT TRUSTED — owner, 2026-09-29, the same
            // person a silhouette on one open and a photo on the next. `header` says "none" for a
            // url that failed in the last minute, so re-running it alone gave the same silhouette.
            // A real download of the round photo decides: on success the loader files it as good
            // and `header` answers yes. Asked now, then at 3s and 10s while the page is open.
            // Its own task, so the rest of this load (the conversation, the story) never waits on it.
            if !headerFacts.hasPhoto, let photo = p.photoUrl, !photo.isEmpty {
              Task { @MainActor in
                for wait in [0.0, 3.0, 10.0] {
                    if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    if Task.isCancelled || headerFacts.hasPhoto { break }
                    var next = ProfilePhotoIndex.header(uid: otherUid, fallbackPhoto: photo,
                                                        fallbackPoster: p.posterUrl,
                                                        iAmContact: PrivacyPrefs.mayViewPhotoOf(otherUid))
                    if !next.hasPhoto, await ProfilePhotoLoader.shared.avatar(photo) != nil {
                        next = ProfilePhotoIndex.header(uid: otherUid, fallbackPhoto: photo,
                                                        fallbackPoster: p.posterUrl,
                                                        iAmContact: PrivacyPrefs.mayViewPhotoOf(otherUid))
                    }
                    // Late by nature (a network answer, after the page is up): the circle header
                    // cross-fades into the poster, with the page and bar colours, instead of
                    // swapping in one frame.
                    if next.hasPhoto {
                        withAnimation(.easeInOut(duration: 0.3)) { headerFacts = next }
                        break
                    }
                }
              }
            }
        }
        // ⛔ AN EMPTY `cid` IS NOT A DOCUMENT, AND FIRESTORE ANSWERS THAT WITH AN OBJC EXCEPTION.
        //
        // `documentWithPath:` does not return nil for an empty path, it THROWS `invalid argument` —
        // an NSException, which is not catchable by `try?` and aborts the process. That is the crash
        // report from build 621: tapping Preview in Edit Profile, straight to SIGABRT.
        //
        // The preview has no conversation by construction: it is my own profile drawn the way a
        // stranger sees it, so there is no chat between us to read. Everything above this line is
        // about the PERSON and still runs; only the conversation half is skipped.
        guard !cid.isEmpty else { loaded = true; return }
        if let snap = try? await FirestoreHub.db.collection("conversations").document(cid).getDocument(),
           let d = snap.data() {
            let me = AuthService.shared.uid ?? ""
            let muteUntil = ((d["mutedBy"] as? [String: Any])?[me] as? NSNumber)?.doubleValue ?? 0
            // 2026-09-26 block rebuild: my list first (always current), the chat's old copy second.
            let isBlocked = BlockList.snapshot.contains(otherUid)
                || ((d["blockedBy"] as? [String: Any])?[me] as? Bool ?? false)
            // Usually the same as the frame-one seed (no change, nothing animates); when the server
            // disagrees, the tile, the row and the bottom card change smoothly instead of popping.
            withAnimation(.smooth(duration: 0.2)) {
                muted = muteUntil > Date().timeIntervalSince1970 * 1000
                mutedUntil = muteUntil
                blocked = isBlocked
            }
        }
        // 2026-09-24 decision D8: somebody blocked with no chat (or before one) is on my account's
        // block list only; the page must offer Unblock for them too.
        if !blocked, !otherUid.isEmpty, !otherUid.contains("/"), let me = AuthService.shared.uid, !me.isEmpty,
           let snap = try? await FirestoreHub.db.collection("users").document(me)
               .collection("blocked").document(otherUid).getDocument(),
           snap.exists {
            withAnimation(.smooth(duration: 0.2)) { blocked = true }
        }
        // LOCAL FIRST, THE WAY THE REFERENCE APP DOES IT: its media gallery is a query over its own message
        // database, so it renders offline and instantly; it never asks the network for something it has
        // already received. Fariin has no SQLite store, but it does keep this chat's decrypted messages
        // in memory — that cache is what lets the conversation paint before the push transition
        // finishes, and you reach this profile BY WAY OF that conversation, so it is warm exactly when
        // you need it. Reading media out of it costs nothing, needs no connection, and answers on the
        // first frame (user: "we are sending image but when i click profile all media I am not seeing…
        // why need internet that section").
        if let local = ThreadMessageCache.shared.messages(for: cid) {
            // Reverse the MESSAGES, then flatten (audit): reversing after flattening inverted the
            // items INSIDE each album, so the strip visibly reshuffled when the server pass —
            // which keeps album order — replaced this one a beat later.
            let localMedia = local
                .filter { ($0.isImage || $0.isVideo || $0.isAlbum) && !$0.predatesThisDevice && !$0.viewOnce }   // owner 2026-11-10
                .reversed()                       // cache is oldest-first; this strip is newest-first
                .flatMap { $0.expandedGalleryItems(cid: cid) }
            if !localMedia.isEmpty { media = Array(localMedia) }
        }
        // Then the server, which sees further back than the in-memory window. A FAILED load returns nil
        // and is ignored — it must never empty a strip that local knowledge already filled.
        if let fresh = await ChatService.sharedMedia(cid) {
            media = fresh
            mediaHint = fresh.count   // authoritative: a chat whose media was deleted stops reserving
        } else if !media.isEmpty {
            mediaHint = media.count   // offline, but we know what we have
        } else {
            // audit P3: the fetch failed and there is nothing local either — the remembered
            // count from SharedMediaPresence was a guess, not an answer, and holding onto it
            // draws grey placeholders that will never fill in.
            mediaHint = 0
        }
        loaded = true
    }
}

// Full shared-media gallery (reached via "See All").
struct SharedMediaGridView: View {
    let cid: String
    let media: [Message]
    @Environment(\.dismiss) private var dismiss
    @State private var viewer: Message?
    private let cols = [GridItem(.flexible(), spacing: 3),
                        GridItem(.flexible(), spacing: 3),
                        GridItem(.flexible(), spacing: 3)]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: cols, spacing: 3) {
                    ForEach(media) { m in
                        if let url = m.imageUrl {
                            SecureImageView(imageUrl: url, enc: m.enc, cid: cid)
                                .frame(height: 116)
                                .frame(maxWidth: .infinity)
                                .clipped()
                                .onTapGesture { viewer = m }
                        }
                    }
                }
                .padding(2)
            }
            .navigationTitle("Shared Media")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            // `.album` scope: this grid registers no rects either, so the close falls back honestly
            // instead of flying to a chat bubble hidden behind this sheet.
            .fullScreenCover(item: $viewer) { ImageViewerView(message: $0, cid: cid, rectScope: .album) }
        }
    }
}

// In-place profile-photo viewer (tap the hero avatar). the reference app model, per the user's request:
// the circle GROWS out of the avatar, stays a circle the whole time, and closes back INTO the
// avatar — never presented as a page/cover. While the finger holds and moves the photo (or
// swipes down), the white theme backdrop melts away with drag distance so the profile shows
// through behind; release far enough closes into the avatar, otherwise it springs back.
/// One shape for both morphs: a rounded rect whose radius is animated, which at half the shorter
/// side IS a circle. The classic viewer keeps its circle by holding the radius at w/2 the whole way;
/// the poster holds it at zero. A channel's photo takes the squircle branch instead.
/// The viewer's one clip, round or squircle, with BOTH numbers animatable (owner 2026-10-29 review
/// fix). The squircle branch used to be `AnyShape(SquircleShape(n:fill:))`: `SquircleShape` has no
/// `animatableData`, so the curve was drawn only at the end value and the morph jumped (a near
/// square from the first frame when opening, the small squircle at full size when closing). Here
/// `morph` (0 = the avatar's squircle, 1 = a square) is interpolated per frame like `corner`, and
/// the shape is never type-erased, so the clip really travels.
private struct ViewerClip: Shape {
    var corner: CGFloat
    var morph: CGFloat
    let squircle: Bool

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(corner, morph) }
        set { corner = newValue.first; morph = newValue.second }
    }

    func path(in rect: CGRect) -> Path {
        guard squircle else {
            let r = min(corner, min(rect.width, rect.height) / 2)
            return Path(roundedRect: rect, cornerRadius: r, style: .circular)
        }
        let m = min(max(morph, 0), 1)
        let n = SquircleShape.exponent + 60 * m
        let fill = SquircleShape.scale + (1 - SquircleShape.scale) * m
        return SquircleShape(n: n, fill: fill).path(in: rect)
    }
}

// Chat media keeps its own always-black viewer — that's for real photos, this is a portrait.
// Profile photos are plain URLs (not E2EE) served from the same DiskImageCache AvatarView
// fills, so it opens instantly.
//
// Internal rather than file-private because a group's photo opens exactly the same way, and a
// second copy of a morph this carefully tuned is a second copy to keep in step.
struct ProfilePhotoViewer: View {
    let name: String
    let photoUrl: String
    let sourceFrame: CGRect          // the hero avatar (or the poster square), in global coords — morph start AND end
    /// Poster mode: grow out of the square header and land at the photo's OWN aspect ratio, square
    /// corners throughout. Off: the round-avatar morph this viewer was built for, unchanged.
    var poster: Bool = false
    /// Grow out of a ROUND avatar and land on the whole photo, square (Settings, owner order).
    /// The corner rounds off during the flight rather than at the start, so the first frame is
    /// still the circle the picture is leaving — a square first frame would be the one-frame jump
    /// this viewer keeps being reported for.
    var landsSquare: Bool = false
    /// With `landsSquare`: land as a 1:1 square the screen's width, the photo cropped to fill it,
    /// instead of at the photo's own shape (owner 2026-10-19, the group photo: "make it 1:1").
    var squareCrop: Bool = false
    /// A CHANNEL'S PHOTO (owner 2026-10-29: "opens like a circle, and closing it turns into a circle
    /// before my squircle"). The flight starts and ends on the avatar's own squircle and opens into
    /// the square photo by flattening the same curve, never through a circle.
    var squircle: Bool = false
    /// Close REQUEST from outside — the parent bumps this when its toolbar X is tapped, and the
    /// viewer runs the same reverse morph as a drag or backdrop tap. The X lives in the parent's
    /// NAVIGATION BAR because the top strip belongs to UIKit's bar, which sits above this whole
    /// overlay and eats its touches: every in-overlay X drawn up there was visible through the
    /// transparent bar and dead to the finger — this bug came back three times before the strip's
    /// owner was made to hold the button.
    var closeSignal: Int = 0
    /// ⛔ FIRED WHEN A CLOSE BEGINS, NOT WHEN IT ENDS. The page's chrome — Edit, the back chevron,
    /// the story badge — is gated on "is the viewer up", and that flag only drops when the overlay is
    /// torn down, a beat AFTER the collapse has finished. So the picture flew home and then, later,
    /// everything else appeared at once: the owner's "feels like a pop, and late". With this the page
    /// can bring its chrome back ON the collapse, over the same third of a second.
    var onClosingBegan: () -> Void = {}
    @Binding var isPresented: Bool
    @State private var image: UIImage?

    init(name: String, photoUrl: String, sourceFrame: CGRect, poster: Bool = false,
         landsSquare: Bool = false, squareCrop: Bool = false, squircle: Bool = false, closeSignal: Int = 0,
         onClosingBegan: @escaping () -> Void = {}, isPresented: Binding<Bool>) {
        self.name = name
        self.photoUrl = photoUrl
        self.sourceFrame = sourceFrame
        self.poster = poster
        self.landsSquare = landsSquare
        self.squareCrop = squareCrop
        self.squircle = squircle
        self.closeSignal = closeSignal
        self.onClosingBegan = onClosingBegan
        _isPresented = isPresented
        // The avatar this grows out of is already on screen, so its bitmap is already in memory.
        // Seeding here means the morph begins holding the photo, instead of a grey disc that swaps
        // to the photo a frame later — which reads as part of the "jump".
        //
        // ⛔ AND FROM THE AVATAR'S OWN CACHE — owner, 2026-09-27: "the first time I tap my photo in
        // Settings it opens like a pop". Since 2026-09-25 the avatar on screen is drawn by
        // `ProfilePhotoLoader`, which keeps its own memory, not `DiskImageCache`'s. So on a first
        // tap this found nothing, the morph started with no picture and no aspect, and the photo
        // popped in when the load landed; the second tap found it, because the first had stored it
        // here. The avatar's bitmap is the thing on screen, so it is asked first, then the disk
        // (a synchronous read of a file the avatar already has, for the same reason).
        _image = State(initialValue: ProfilePhotoLoader.shared.cachedAvatar(photoUrl)
                       ?? DiskImageCache.shared.memoryImage(for: photoUrl)
                       ?? DiskImageCache.shared.smallImageSync(photoUrl))
    }
    @State private var progress: CGFloat = 0   // 0 = sitting on the avatar, 1 = open in the center
    @State private var drag: CGSize = .zero
    @State private var zoom: CGFloat = 1
    @State private var closing = false
    /// Two fingers are pinching right now.
    @State private var pinching = false
    /// A drag gesture is between its first change and its end.
    @State private var dragActive = false
    /// The current drag met a pinch: it neither moves nor closes the viewer.
    @State private var dragWasPinch = false

    // Solid page when open and resting; the DRAG is what melts the white (fully, not partially).
    private var backdropOpacity: Double {
        let dist = Double(sqrt(drag.width * drag.width + drag.height * drag.height))
        return Double(progress) * max(0, 1 - dist / 260)
    }

    /// The picture's own shape. 1 until the bitmap is here, which is only ever the frame before the
    /// morph starts — and a square start is exactly what the poster header is showing anyway.
    private var imageAspect: CGFloat {
        guard let image, image.size.height > 0 else { return 1 }
        return image.size.width / image.size.height
    }

    /// The header dissolves its photo into the page over the bottom third. The viewer starts life
    /// wearing that same fade, so the first frame is indistinguishable from what was already on
    /// screen, and opens to the whole picture as it lifts. Without it the photo pops solid the
    /// instant it leaves the header, which is exactly the kind of one-frame jump this screen keeps
    /// being reported for. `Color.black` in the classic case is a mask that does nothing.
    @ViewBuilder private var liftMask: some View {
        if poster {
            // THE HEADER'S OWN NUMBER, not a hand-picked one. The photo starts giving out at
            // `blurStart` up there, and the viewer's first frame has to be the same picture at the
            // same place — a mask that let go 45pt earlier was part of what read as a jump.
            let start = PosterGeometry.blurStart(width: sourceFrame.width)
            LinearGradient(stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: start + (1 - start) * progress),
                .init(color: .clear, location: 1),
            ], startPoint: .top, endPoint: .bottom)
        } else {
            Color.black
        }
    }

    var body: some View {
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            // the reference app's exact sizing: AvatarViewController pins its CircleView to the view width minus
            // 48 (24pt inset each side), with no upper cap — so on a wide phone the circle keeps
            // growing instead of stopping at an arbitrary maximum, which is what our `min(…, 360)` did.
            let d = geo.size.width - 48
            // POSTER: the full width at the picture's OWN aspect ratio, or limited by height when the
            // picture is taller than the screen — so it lands showing everything, cropping nothing,
            // and running off nothing. The frame's shape travels from the header's square to the
            // photo's real one, which is why the crop opens up as it flies instead of the image
            // stretching.
            let wholePhoto = poster || landsSquare
            let square = landsSquare && squareCrop
            let targetW = square ? geo.size.width
                : (wholePhoto ? min(geo.size.width, geo.size.height * imageAspect) : d)
            let targetH = square ? targetW : (wholePhoto ? targetW / imageAspect : targetW)
            // Interpolate between the header's rect and where it is going.
            let w = sourceFrame.width  + (targetW - sourceFrame.width)  * progress
            let h = sourceFrame.height + (targetH - sourceFrame.height) * progress
            // Round the whole way as an avatar; square the whole way as a poster; round-to-square
            // across the flight when the picture leaves a circle and lands as the whole photo.
            let corner = poster ? 0 : (landsSquare ? (w / 2) * (1 - progress) : w / 2)
            let srcX = sourceFrame.midX - origin.x, srcY = sourceFrame.midY - origin.y
            let x = srcX + (geo.size.width / 2 - srcX) * progress + drag.width
            let y = srcY + (geo.size.height / 2 - srcY) * progress + drag.height
            ZStack {
                Color(.systemBackground).opacity(backdropOpacity).ignoresSafeArea()
                    .onTapGesture { close() }
                Group {
                    if let image {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Color(.secondarySystemFill)   // placeholder keeps the morph shape while loading
                    }
                }
                .frame(width: w, height: h)
                // one shape from first frame to last — it never becomes a page. A channel's: its
                // squircle at 0, the curve flattening and filling the frame to a square at 1.
                .clipShape(ViewerClip(corner: corner, morph: progress, squircle: squircle))
                .mask { liftMask }
                .scaleEffect(zoom)
                .position(x: x, y: y)
                // ⛔ PINCH AND DRAG (2026-10-19 fix round): a drag that was part of a pinch moved the
                // photo, left it off centre when the pinch ended, or closed the viewer. Now a drag
                // touched by a pinch never moves or closes it, the photo goes home on every way out,
                // and only a mostly vertical drag closes.
                .gesture(
                    MagnificationGesture()
                        .onChanged {
                            guard !closing else { return }
                            pinching = true
                            if dragActive { dragWasPinch = true }
                            if drag != .zero { drag = .zero }
                            zoom = max(1, $0)
                        }
                        .onEnded { _ in
                            pinching = false
                            if !dragActive { dragWasPinch = false }
                            guard !closing else { return }
                            withAnimation(.spring(duration: 0.3)) { zoom = 1; drag = .zero }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged {
                            dragActive = true
                            if pinching { dragWasPinch = true }
                            guard !dragWasPinch, zoom == 1, !closing, progress == 1 else { return }
                            drag = $0.translation
                        }
                        .onEnded { v in
                            dragActive = false
                            let wasPinch = dragWasPinch || pinching
                            dragWasPinch = false
                            guard !closing else { return }
                            guard !wasPinch, zoom == 1,
                                  abs(v.translation.height) > abs(v.translation.width) else {
                                withAnimation(.spring(duration: 0.3)) { drag = .zero }
                                return
                            }
                            // the reference app's rule, matched exactly (MediaInteractiveDismiss): progress is the
                            // straight-line distance over distanceToCompletion = 88, and `.ended`
                            // finishes whenever `percentComplete > 0` — ANY real movement closes it,
                            // cancel is effectively unreachable. Ours demanded 120pt before it would
                            // let go, which is why closing felt like work next to theirs.
                            let dist = sqrt(v.translation.width * v.translation.width
                                            + v.translation.height * v.translation.height)
                            if dist > 0 { close() }
                            else { withAnimation(.spring(duration: 0.3)) { drag = .zero } }
                        }
                )
                // NO in-overlay X. Its strip belongs to the parent's navigation bar (a UIKit view
                // ABOVE this overlay), which ate every touch aimed at the corner: three rounds of
                // rearranging the button inside this file changed nothing because the thief was
                // never in this file. The X is now a toolbar item on the presenting page, wired
                // back here through `closeSignal` — see the property's comment.
            }
        }
        .onChange(of: closeSignal) { _, _ in close() }
        .onAppear {
            // ONE FRAME AT THE START, THEN ANIMATE. This is why opening jumped while closing was
            // smooth: closing changes a view that is already on screen, so there is a previous frame
            // to move from. Opening ran inside the transaction that INSERTS the viewer, and a view
            // being inserted has no previous frame — SwiftUI drew it at progress 1 and there was
            // nothing left to animate. Handing the change to the next runloop means the avatar-sized
            // circle is really on screen first, and the spring then has somewhere to travel from.
            DispatchQueue.main.async {
                withAnimation(.spring(duration: 0.38, bounce: 0.15)) { progress = 1 }
            }
        }
        .task {
            // The seed may be the avatar's small thumbnail (see `init`), so the full picture is still
            // read and swapped in: the same photo, sharper, never a different one, so nothing flashes.
            if let cached = await DiskImageCache.shared.image(for: photoUrl) { image = cached; return }
            if image != nil, DiskImageCache.shared.memoryImage(for: photoUrl) != nil { return }
            // The shared download (2026-09-25): one request with every avatar of the same person.
            guard case .image(let data) = await ProfilePhotoLoader.shared.fetch(photoUrl) else { return }
            // Decoded off the main thread and held to display size, as `DiskImageCache.image(for:)`
            // does (2026-10-19 fix round): a large original decoded on main at first draw stalled
            // the opening morph and kept a full-size bitmap in memory.
            let decoded = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                guard let raw = UIImage(data: data) else { return nil }
                let bounded = raw.boundedForDisplay()
                return (bounded === raw ? raw.preparingForDisplay() : bounded) ?? raw
            }.value
            guard let ui = decoded, !Task.isCancelled else { return }
            DiskImageCache.shared.store(ui, data: data, for: photoUrl)
            image = ui
        }
    }

    // Close = the reverse morph: progress and drag animate home TOGETHER, so the circle flies
    // from wherever the finger left it straight back into the avatar, shrinking as it goes.
    // The overlay is removed only after the animation lands (the hidden avatar swaps back in).
    private func close() {
        guard !closing else { return }
        closing = true
        // Told FIRST, so the page's own fade runs beside this spring rather than after it.
        onClosingBegan()
        withAnimation(.spring(duration: 0.34, bounce: 0.12)) { progress = 0; drag = .zero; zoom = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.36) { isPresented = false }
    }
}


/// A contact-info page shown as a sheet, with `DisappearingMessagesView`'s chrome: its own bar,
/// inline title (the page's), and the X at the top left that closes it.
private struct SlideUpPage<Content: View>: View {
    @Environment(\.dismiss) private var dismiss
    @ViewBuilder let content: Content

    var body: some View {
        NavigationStack {
            content
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    if #available(iOS 26.0, *) {
                        ToolbarItem(placement: .cancellationAction) { CloseXButton { dismiss() } }
                            .sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .cancellationAction) { CloseXButton { dismiss() } }
                    }
                }
        }
    }
}

/// Every group I share with this person (owner 2026-10-25: "use exactly the one the members card is
/// using"). The group page's Members sheet in its shape: a sheet rising from the bottom, X at the
/// leading edge, the title inline, the rows in one card sorted by name (no A-Z headers or index
/// since 2026-10-27), search at the bottom. A row closes the sheet and the profile opens that group.
struct GroupsInCommonSheet: View {
    let groups: [Conversation]
    let onOpen: (Conversation) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var searching = false
    private var me: String { AuthService.shared.uid ?? "" }

    // owner 2026-10-27: no A-Z headers or letter index, one card sorted by name.
    private var shown: [Conversation] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return groups
            .filter { q.isEmpty || $0.displayName(me).lowercased().contains(q) }
            .sorted { $0.displayName(me).localizedCaseInsensitiveCompare($1.displayName(me)) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                    Section {
                        ForEach(shown) { g in
                            // The members sheet's row: 40pt photo, the name, the count where the rank goes.
                            Button { onOpen(g) } label: {
                                HStack(spacing: 12) {
                                    AvatarView(name: g.displayName(me), photoUrl: g.displayPhoto(me), size: 40)
                                    Text(g.displayName(me)).foregroundStyle(.primary).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text(g.memberCountLabel).font(.subheadline).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 16).padding(.vertical, 9)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowInsets(EdgeInsets())
                        }
                    }
            }
            .listStyle(.insetGrouped)
            .contentMargins(.top, 12, for: .scrollContent)
            .searchable(text: $query, isPresented: $searching, prompt: "Search")
            .navigationTitle("Groups in Common")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
        }
    }
}
