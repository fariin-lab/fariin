import SwiftUI
import Observation
import PhotosUI
import Photos
import CoreTransferable
import AVFoundation
import UIKit
import CoreLocation
import FirebaseFirestore
import FirebaseFunctions   // 2026-09-24 decision D12: consumeOnceImage call
import UniformTypeIdentifiers
import QuickLook

/// THE ONE DOOR FROM A TAPPED CALL LINK TO ITS LOBBY (owner, 2026-10-07: "when I click a group call
/// link it shows 'Open link?'; open the page straight away, not the browser"). Inside the app our own
/// call link never asks and never reaches a web sheet: the answer is the pre-join screen, the same one
/// the app opens when the link is tapped from outside (KulanApp.joinCallLink), with the same refusal
/// over a live call. Both link routers in this file come here, the UIKit rows' and the SwiftUI rows'.
enum CallLinkDoor {
    @MainActor static func open(key: String) {
        guard !GroupCallService.shared.isActive, !GroupCallService.shared.connecting,
              !CallService.shared.isLive else {
            GroupCallService.presentOverTop(GroupCallService.busyNotice)
            return
        }
        GroupCallService.shared.openLobby(key: key)
    }
}

// Gallery-video handoff: PhotosPicker exports the movie to a temp FILE (no giant Data
// copy through memory); we transcode from that URL and delete it after.
struct PickedMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("pick-\(UUID().uuidString).\(received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}

/// What the chat screen is currently doing — a straight port of their `ConversationUIMode`.
///
/// The three are MUTUALLY EXCLUSIVE, which is the point. As two separate booleans it was possible
/// to be searching and selecting at once, and the bottom bar picked a winner by the order of its
/// `if` chain rather than because the states could not coexist.
enum ChatUIMode {
    case normal
    case search
    case selection

    /// Their `hasSelectionUI`. Written as a switch rather than `== .selection` for the same reason
    /// theirs is: a fourth mode added later has to answer this question deliberately.
    var hasSelectionUI: Bool {
        switch self {
        case .normal, .search: return false
        case .selection: return true
        }
    }
}

/// 2026-10-19: groups I was removed from this session, with me already out of `users`. The chat
/// list drops them, so a later open of the same chat would otherwise find no conversation and
/// draw a plain composer. Memory only: a fresh launch starts empty.
@MainActor enum FormerGroups {
    static var removed: [String: Conversation] = [:]
}

struct ThreadView: View {
    let cid: String
    let title: String
    let photoUrl: String?
    /// ⛔ THE CHAT LIST'S LONG-PRESS PREVIEW — owner, 2026-09-27: "the preview is not real; do what
    /// the reference app does". Theirs is the real conversation screen with one flag
    /// (`isInPreviewPlatter`): no input bar, no banners, and nothing it shows is marked read, because
    /// a preview is a glance, not an open. True here means exactly that: the whole chat as it is,
    /// and no side effect on the server or on the rest of the app.
    var preview = false
    /// ⛔ A PUBLIC GROUP SEEN FROM OUTSIDE — owner 2026-10-21, with a screenshot: tapping a public
    /// group I am not in opens the real chat (its messages, photo, name, "N members") with a blue
    /// Join Group bar where the composer goes, as the reference app does. Set only by
    /// `PublicGroupSheet`, and only after the rules let this phone read the group's messages. Like
    /// `preview`, nothing here may write as a member: no receipts, unread resets, typing, drafts
    /// sent, call or group-document listeners. A class, not the preview struct itself: this view
    /// sits at the stack limit (build 990), so it holds one pointer.
    var guest: PublicGroupGuest?

    @State private var repo: ThreadRepository
    /// This chat's own row in the chat list, with its live title and photo (perf audit T5).
    @HeapState private var listHead = ListedConversation(nil)
    /// ⛔ THE TYPED TEXT IS NOT THIS VIEW'S STATE (perf audit T1, the reference app's way: its input
    /// panel holds its own text). Every key wrote `@State` here and re-ran this whole screen, the list
    /// diff included, two or three times per key. The text, the caret and the idle timer live in
    /// `chrome.composer`; the bar draws what is typed by itself. Only a change made HERE (a draft
    /// restored, a send clearing the field, a mention inserted, the first-message cap) bumps
    /// `inputRevision`, the one value the body reads to hand the bar new text.
    private var input: String {
        get { chrome.composer.text }
        nonmutating set { setComposerText(newValue, fromBar: false) }
    }
    @State private var inputRevision = 0
    /// The "@token" at the caret (groups), the only fact about the text the body draws from.
    @State private var mentionToken: String?
    /// Hold Post > Schedule Post in a channel (2026-10-28).
    @State private var showSchedulePost = false
    // Inserted "@name" -> the uids picked under it, in pick order (groups). A list: two members
    // with the same name kept only the last pick, so "@Ahmed" twice pinged the second one twice
    // and the first never (audit 2026-10-20).
    @State private var mentionMap: [String: [String]] = [:]
    // 2026-09-24 decision D-composer-5: the composer's caret (UTF-16 offset), so the @mention popup
    // and insertion follow the cursor, not the end of the text; and where to put the caret after an
    // insertion, valid only for the exact text it was computed with (never stale on another text).
    private var composerCaret: Int? {
        get { chrome.composer.caret }
        nonmutating set { chrome.composer.caret = newValue; refreshMentionToken() }
    }
    @State private var caretAfterMention: (text: String, at: Int)?
    @State private var showGroupAdd = false
    @State private var showGroupCall = false
    @State private var showSoloCall = false
    @State private var groupCallActive = false
    @State private var groupCallVideo = false
    /// Who is in the group's call (the media server's list, `groupCallPeek`), for the join bar.
    @State private var groupCallPeople: [String] = []
    @State private var groupCallMicOn: Set<String> = []
    @State private var groupCallListener: ListenerRegistration?
    @State private var tappedMember: GroupInfoView.MemberAction?
    /// Open Profile on a member's card: the card closes, then their profile slides in on this
    /// chat's stack (owner 2026-10-26: "a full page, not a sheet").
    @State private var memberProfile: GroupInfoView.MemberAction?
    /// The poll whose results page is open (2026-10-19: the footer of a poll bubble).
    /// ⛔ ITS ID ONLY, NEVER A `Message` (build 990 crash, 2026-10-20): a `@State` holds its value
    /// inside this view, and a Message is huge. SwiftUI copies ThreadView many times on the main
    /// thread's stack while it builds the chat, and the extra size overflowed the stack the moment
    /// a chat opened (EXC_BAD_ACCESS, stack guard). Keep every @State here small.
    @State private var pollResultsFor: MessageRef?
    /// A channel post whose Quotes page is open (owner 2026-11-06).
    @State private var quotesFor: MessageRef?
    /// ⛔ THE REPLIES SHEET IS STILL LEAVING (owner 2026-11-08: "sometimes Replies doesn't open").
    /// SwiftUI drops a sheet asked for while the last one is still closing; a tap then is held here
    /// and opened by the sheet's onDismiss (`openReplies`).
    @State private var repliesClosing = false
    @State private var repliesQueued: MessageRef?
    /// What a tap inside the Replies sheet asked for (a profile, the channel page), run once the
    /// sheet is really down instead of after a guessed delay (R-15).
    @State private var afterRepliesClose: (() -> Void)?
    @State private var quotesStartOnQuotes = false
    struct MessageRef: Identifiable { let id: String }
    @HeapState private var replyingTo: Message? = nil
    /// A channel post quoted into this chat, waiting above the composer for my words (owner 2026-11-06).
    struct QuoteDraft: Equatable {
        /// Empty until the server has made the quote (`token` resolves it, see `QuoteStore.start`).
        var qid: String
        var card: QuoteCard
        var token: String = ""
        /// The post's picture as this phone made it for the quote (the bar's thumbnail, owner 2026-11-06).
        var picture: UIImage? = nil
        /// How the first try made the post's picture (an older sealed post), so a fresh try after a
        /// failure sends the same picture instead of none.
        var makePicture: QuotePictureMaker? = nil
    }
    /// A picture maker kept on a draft. Never part of the draft's equality.
    struct QuotePictureMaker: Equatable {
        let make: () async -> Data?
        static func == (a: Self, b: Self) -> Bool { true }
    }
    @HeapState private var quoting: QuoteDraft? = nil
    /// Messages from the Forward sheet waiting above the composer for Send (owner 2026-11-15). Lives
    /// and dies with this screen: leaving the chat drops it.
    @HeapState private var stagedForward: StagedForward? = nil
    /// One send of a channel post's link as a plain link: its post could not be quoted (2026-11-08).
    @State private var postLinkPlainOnce = false
    /// The quote being made for the post link in the composer (`prefetchPostLink`).
    struct PostLinkPrefetch { let url: String; let token: Task<String?, Never> }
    @State private var postLinkPrefetch: PostLinkPrefetch?
    @State private var photoItem: PhotosPickerItem?
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var editImage: EditImageWrap?     // single picked/captured photo → chat editor
    @State private var panelEditImage: EditImageWrap?   // picked FROM the attach sheet → editor OVER the sheet (X returns to it)
    @State private var panelVideoApprove: VideoWrap?    // video picked FROM the sheet → trim editor OVER the sheet (X returns to it)
    @State private var panelMediaApprove: MediaWrap?    // mixed picked FROM the sheet → pager OVER the sheet (X returns to it)
    @State private var panelMultiVideo: MultiVideoWrap? // ALL-video multi FROM the sheet → multi-video editor over it
    /// Removed inside an approval screen while the media sheet is still open behind it. Handed to the
    /// strip so its ticks match what is actually in the post.
    @State private var deselectedIds: Set<String> = []
    @State private var multiVideoApprove: MultiVideoWrap? // ALL-video multi (main picker) → multi-video editor
    @State private var videoToApprove: VideoWrap?    // picked video → approval page (caption) before send
    struct EditImageWrap: Identifiable {
        let id = UUID(); let image: UIImage; var sourceKey: String? = nil
        var arrival: EditorArrival? = nil   // set when the photo is still flying in (attach tile open)
    }
    struct ComingSoonWrap: Identifiable { let id = UUID(); let icon: String; let title: String }
    @State private var mediaToApprove: MediaWrap?    // 2+ picked items (images AND/OR videos) → mixed approval pager
    struct MediaWrap: Identifiable {
        let id = UUID(); let items: [ApprovalMedia]
        // Opened out of an attach tile while selecting: the page it starts on, and the flight's arrival.
        var start = 0; var arrival: EditorArrival? = nil
    }
    struct VideoWrap: Identifiable {   // picked video → approval page (caption)
        let id = UUID(); let url: URL
        // Set when it was opened out of an attach tile (see onPickVideo).
        var sourceKey: String? = nil; var poster: UIImage? = nil; var arrival: EditorArrival? = nil
        /// The file still arriving (see openAttachVideo); `url` is a placeholder when this is set.
        var load: AttachVideoLoad? = nil
    }
    struct MultiVideoWrap: Identifiable {   // ALL-video multi → single-editor chassis + rail
        let id = UUID(); let clips: [ApprovalClip]
        var start = 0; var arrival: EditorArrival? = nil   // see MediaWrap
    }

    // A 2+ selection that is ENTIRELY videos routes to the multi-video editor (the single video editor's
    // exact page + thumbnail rail — user spec); any mix keeps the pager.
    static func videoClips(from items: [ApprovalMedia]) -> [ApprovalClip]? {
        let clips = items.compactMap { item -> ApprovalClip? in
            if case .video(let aid, let url, let thumb, let dur) = item {
                return ApprovalClip(assetId: aid, url: url, thumb: thumb, duration: dur)
            }
            return nil
        }
        return clips.count == items.count && clips.count >= 2 ? clips : nil
    }
    // A tapped album opens a swipeable gallery of its photos (synthetic image messages), starting on
    // the tapped one.
    struct AlbumViewerWrap: Identifiable { let id = UUID(); let gallery: [Message]; let startId: String }
    @State private var viewedOnceTick = 0            // bump after consuming a view-once photo → bubbles refresh
    /// Bumped when a message or album tile is hidden "for me", so the row re-measures. The hide is a
    /// process-wide set with no observation of its own; without this the album kept its OLD height
    /// in the layout cache while the mosaic re-solved to a new one.
    @State private var hiddenTick = 0
    /// Bumped when a group or channel invite card's live answer lands (`LiveGroupCard`), so the card
    /// shows today's name, photo and count, or "This link is no longer valid" (2026-11-06).
    @State private var groupCardTick = 0
    @HeapState private var pendingViewOnceConsume: Message? = nil   // view-once photo open in the viewer → mark on close
    @State private var sendingPhoto = false
    @State private var typingSent = false
    // 3s idle → auto-stop typing (idle pause timer). In the composer box, not state (perf audit T1).
    private var typingIdleStop: DispatchWorkItem? {
        get { chrome.composer.typingIdleStop }
        nonmutating set { chrome.composer.typingIdleStop = newValue }
    }
    @HeapState private var viewerImage: Message? = nil
    @State private var albumViewer: AlbumViewerWrap?   // tapped album photo → swipeable album gallery
    @HeapState private var albumScreen: Message? = nil           // tapped a photo GROUP → the album list screen
    @HeapState private var viewerVideo: Message? = nil   // tapped video bubble → full-screen player
    @State private var stickerSheet: StickerSheetItem?  // tapped sticker → its sheet (2026-10-17; custom ones too 2026-10-19)
    @State private var statusUnavailable = false     // tapped a status reply whose story expired
    @State private var sendError: String?
    @State private var afterSendError: (() -> Void)?   // 2026-09-24 fix-all #149: runs when that alert is dismissed
    @State private var showCamera = false
    @State private var showAttachPanel = false
    // The attach sheet is `AttachSheetController` (grows out of the "+", 62% at rest, full on caption
    // focus). Bumping this asks it for the full height.
    @State private var attachExpandTick = 0
    /// Owner 2026-10-14: the attach bar's left button becomes a close (X) only while the sheet is at
    /// its full height AND the grid has been scrolled by at least a row; it goes back to the album
    /// button the moment the sheet starts to leave full height or the grid returns to its top.
    @State private var attachSheetFull = false
    @State private var attachGridScrolled = false
    /// Runs once the attach sheet is fully gone (a tile's next screen), instead of a guessed delay.
    @State private var attachAfterClose: (() -> Void)?
    @State private var recentsHasSelection = false   // attach sheet: ≥1 photo selected → show caption+send, hide sources
    /// The attach sheet showing its album LIST instead of the photo grid. It lives here rather than
    /// inside the strip because the button that flips it (`albumButton`) sits in this view's bottom
    /// row, beside the attach bar, and the list it flips is inside the strip.
    @State private var attachShowAlbums = false
    /// A specific album (not Recents) fills the sheet's grid. Written by the strip when one is
    /// picked; written FALSE by the round button's arrow to mean "back to Recents". See the
    /// binding's note in `AttachRecentsStrip`.
    @State private var attachInAlbum = false
    @State private var attachAlbumsInstant = false   // Album-from-Recents opens without the slide
    @State private var comingSoon: ComingSoonWrap?   // generic "coming soon" sheet (currently unused tiles)
    enum CallBackKind: String, Identifiable { case voice, video; var id: String { rawValue } }
    @State private var pendingCallBack: CallBackKind?   // tapped a call-history row → confirm before dialing
    @State private var showLocationShare = false     // Location tile → Select Location map
    /// The Location page as a layer INSIDE the attach sheet (owner 2026-10-15): the sheet stays,
    /// the page slides over the photos, back slides it away. See `LocationPickerSheet.embedded`.
    @State private var attachLocation = false
    /// Live location (2026-11-13): the duration sheet, and the live map page.
    @State private var showLiveShare = false
    @State private var liveMapOpen = false
    /// My running live card tapped: Stop Sharing or View Live Location.
    @State private var liveOwnAsk = false
    /// This chat's live docs (by sharer), listened while the chat is open: a card ends the moment
    /// its sharer stops.
    @State private var liveDocs: [String: LiveDocState] = [:]
    /// Moves every 30 s while a live card runs, so "52 min left" counts down.
    @State private var liveNow = Date()
    @State private var liveListener: ListenerRegistration?
    /// The GIF picker as a layer inside the attach sheet, as Location (owner 2026-10-15).
    @State private var attachGif = false
    /// The Add files page as a layer inside the attach sheet, as Location (owner 2026-10-15).
    @State private var attachFiles = false
    /// ⛔ THE OLD MOTION, THE NEW PAGES — owner 2026-10-15, after trying them inside the sheet: "I
    /// don't like it; keep the new design but the old animation: the attach sheet closes, then the
    /// page opens". Each page is its own sheet again. Back (or the edge swipe) closes the page and
    /// re-opens the attach sheet on the photos; a send closes everything.
    @State private var attachReopen = false
    @State private var showPollComposer = false      // Poll tile (groups) → new-poll composer
    /// A poll waiting for its sheet to finish closing before it is sent (owner 2026-10-21, the gap
    /// under a new poll). See the `.sheet(isPresented: $showPollComposer)` below.
    @State private var pollAwaitingDismiss: String?
    @State private var showFileImporter = false
    @State private var showGifPicker = false
    /// The GIF sheet opens on its search field (the sticker panel's Search, owner 2026-10-31).
    @State private var gifPickerSearching = false
    @State private var filePreview: PreviewFile?
    @State private var pdfDoc: PDFDocWrap?           // received PDF → custom PDFKit reader (Liquid Glass)
    @State private var showLibrary = false
    @State private var showVideoSoon = false
    @State private var showContactInfo = false   // tap avatar/name in header → profile (or Group Info for groups)
    @State private var showMyProfile = false     // my own username tapped in a message → my profile
    @State private var showRestrictAnswer = false   // their request to turn Restricted chat off
    /// The two confirmations behind the request's Accept and Reject buttons (owner, 2026-10-12: the
    /// reference app asks before either answer is sent).
    @State private var confirmRestrictAccept = false
    @State private var confirmRestrictReject = false

    /// THE RESTRICTED CHAT REQUEST I CAN ANSWER NOW, by its notice's message id, or nil.
    ///
    /// Open (`pendingRestrictRequestBy`, which lapses after a day), asked by THEM, of ME (my switch
    /// is the one on). The notice does not carry the request's id, so it is matched the way the
    /// writes are ordered: the chat field first, the notice a moment later. So it is the newest
    /// request notice from the asker that is not older than the request (5s for clock skew). Older
    /// notices in the history are plain lines; the asker's own copy never has buttons.
    private var liveRestrictRequestId: String? {
        guard !isGroup, let c = conversation, let by = c.pendingRestrictRequestBy,
              by != me, c.restrictedByMe(me) else { return nil }
        let floor = c.restrictRequestAt?.addingTimeInterval(-5)
        return repo.items.last { m in
            m.isRestrictRequest && m.authorId == by && (floor.map { m.createdAt >= $0 } ?? true)
        }?.id
    }
    @State private var showEncryptionInfo = false   // empty-chat notice → the safety-number screen
    @State private var showWallpaper = false      // "Change Wallpaper" from the profile menu opens the picker here
    // Hold-to-record voice gesture state (standard hold-to-record).
    @State private var recordLocked = false        // recording continues after finger lifts
    // Listening back to a paused note before sending it. Not one-way: the review bar's red mic
    // records the next stretch and the recorder stitches them at send. See ChatComposerView's strip.
    @State private var reviewingNote = false
    @State private var previewPlayer: AVAudioPlayer?
    @State private var previewPlaying = false
    @State private var previewURL: URL?
    // The finished note's own bars, and how far through it you are. `pauseForReview` returns the
    // waveform of everything recorded so far; drawing it is what makes the review step feel like
    // listening rather than staring at a number.
    @State private var previewWaveform: [Int] = []
    /// The review strip's bars, sampled from the stitched file the way the reference app samples a
    /// note (see `SampledWaveform`). Filled by the `.task(id: previewURL)` on the strip.
    @State private var previewDecibels: [Float] = []
    /// ⛔ NOT STATE (perf audit T6): the review ticker writes it 20 times a second, and as `@State`
    /// each tick re-ran this whole screen. Written straight onto the bar's waveform instead.
    private var previewProgress: Double {
        get { chrome.composer.progress }
        nonmutating set { chrome.composer.progress = newValue; chrome.composer.bar?.liveProgress(newValue) }
    }
    @State private var previewTimer: Timer?
    @State private var holdHint = false             // "hold to record" flash after an accidental tap
    @State private var holdHintDismiss: DispatchWorkItem?   // cancels a superseded flash's own timer (audit)
    @State private var slowTip: String?             // slow mode's tip above the send button
    @State private var slowTipDismiss: DispatchWorkItem?
    @State private var voiceViewOnce = false        // "1" armed on the recording bar → send as one-time listen
    @State private var voiceOnceToast = false       // the little auto-fading confirmation when it arms
    @State private var voiceOnceDismiss: DispatchWorkItem?   // cancels a superseded toast's own timer (audit)
    @State private var pinIndex = 0                  // which of the (≤5) pinned messages the bar shows
    @State private var showPinnedSheet = false       // "See All" → full sheet of pinned messages
    /// Live finger translation while holding. ⛔ NOT STATE (perf audit T3): every touch sample re-ran
    /// this whole screen. A move is pushed straight onto the bar (`updateHoldRecording`); a reset to
    /// zero always comes with a state change (lock, cancel, interruption), whose pass carries it with
    /// the bar's own clock, as before.
    private var recordDrag: CGSize {
        get { chrome.composer.drag }
        nonmutating set { chrome.composer.drag = newValue }
    }
    @State private var recordCancelArmed = false    // dragged left past the cancel threshold
    @State private var holdStarted = false          // guards a single start per hold
    /// ⛔ THE HOLD UI WAKES ONLY FOR A REAL HOLD — owner, 2026-08-27: "the hold to record system
    /// make only woke when user hold, not flick even when tap". The RECORDING starts at touch-down
    /// (audio must not lose the first word, and tap→hands-free depends on it), but the hold row,
    /// timer and big mic used to appear at touch-down too — so every quick tap flashed the hold UI
    /// for the tap's length before the locked bar took over. This flag is what the BAR is shown:
    /// false until the press proves itself a hold (0.5s — the same threshold the release decision
    /// uses — or the finger sliding toward cancel/lock), so a tap draws nothing it then takes back.
    @State private var holdRevealed = false
    @State private var holdBeganAt: Date = .distantPast   // touch-down time: a sub-0.3s release is a TAP, not a hold
    @State private var micDenied = false            // mic permission denied → "open Settings" alert
    @State private var photosDenied = false         // Photos add permission denied → "open Settings" alert
    @State private var recordingBlockedByCall = false   // tried to record while a call owns the mic
    @State private var voiceRestricted = false          // 2026-09-24 feature-audit: tried to record while restricted from voice
    @State private var recorder = AudioRecorder()
    @State private var highlightId: String?
    // NEW-REACTION BADGE (user request): someone reacts to one of my older messages while I am reading
    // up the chat. The jump-to-bottom arrow cannot say that — it points at the newest message, not at
    // the one that was reacted to — so this is its sibling: it shows the emoji, and tapping it scrolls
    // to that exact message and flashes it.
    @State private var reactionJumpId: String?
    @State private var reactionJumpEmoji = ""
    @State private var seenReactionSigs: [String: String] = [:]
    @State private var reactionSigsSeeded = false
    /// The list's tap-to-dismiss-keyboard, held for one runloop turn so an inner tap that wants the
    /// keyboard kept (a reply quote jump) can cancel it — see listBody.
    @State private var pendingKeyboardDismiss = false
    /// When the composer was last touched — the tap-to-dismiss canceller. See `TouchClock`.
    @State private var composerTouch = TouchClock()
    /// Bumped at the TOP of every send path, before the composer is cleared. See `noteSendTick`.
    @State private var sendTick = 0
    /// When a message was last sent, for the mic's post-send cooldown. See `beginHoldRecording`:
    /// the mic fades into the send button's slot, so a double-tap on Send would otherwise start a
    /// recording. Theirs keeps the same window under its own named constant.
    @State private var lastSendAt = Date.distantPast
    @State private var infoTarget: MessageRef?     // group message → "read by" info sheet (id only, see pollResultsFor)
    @State private var nativeScrollTarget: String? // UIKit list: rowId to scroll into view (reply/search jump)
    // Keyboard is native (safeAreaBar + .always). But because the list is full-bleed UNDER the composer, the
    // composer's own inset isn't folded — so we measure the bar height and feed it as extra bottom clearance
    // (so the newest message clears the bar). Not a keyboard signal; the keyboard comes from .always.
    @State private var composerBarHeight: CGFloat = 0
    @State private var pinBarHeight: CGFloat = 0   // pinned-message bar height → floating date pill drops below it
    /// Set when this person's identity key has been replaced by a different one — see SafetyKeyLog.
    /// Read once on open and again whenever the fetch notices a change while the chat is up.
    @State private var keyChanged = false
    // ⛔ ONE MODE, ONE WRITER — their `ConversationUIMode` and the `uiMode` setter that owns it.
    //
    // Selection and search used to be two loose booleans that any call site could set. Six different
    // places wrote `selecting = true` by hand and one of them forgot the animation; nothing made the
    // two states mutually exclusive; and nothing ran when either changed, so the work that has to
    // follow a mode change had to be remembered at every site. Theirs is an enum whose setter resets
    // the selection and notifies, and every entry point is one line: `uiMode = .selection`.
    //
    // ⚠️ `selecting`, `wasSelecting` and `searchActive` are DERIVED below. Nothing writes them.
    @State private var uiMode: ChatUIMode = .normal
    /// The mode as of the previous pass — their `previousViewStateSnapshot?.uiMode`, which is what
    /// `wasShowingSelectionUI` is read from. Leaving selection is two passes: this still says
    /// `.selection` for the one that slides the circle out, then catches up and the circle is
    /// removed from the cell. Catching up IS their second `enqueueReload`.
    @State private var previousUIMode: ChatUIMode = .normal
    @State private var selectedIds = Set<String>()
    // Bumped inside SWIFTUI context-menu actions that reload cells (Select). The UIKit list defers its
    // reloads through the menu's dismissal animation — UIKit's own callbacks can't see SwiftUI menus,
    // which is how Select kept stranding the system's blur backdrop over the whole chat.
    @State private var menuActionTick = 0
    // Composer link-preview draft (sender-side fetch, the reference app's model — see LinkPreviewService). The
    // card shows above the input the moment a pasted/typed link resolves; X suppresses that URL.
    @State private var linkDraft: LinkPreviewService.LinkDraft?
    @State private var suppressedLinkUrl: String?
    @State private var linkDetectTask: Task<Void, Never>?
    // 2026-09-24 feature-audit: the link being fetched, so the card slot shows a spinner and the
    // host while the page loads instead of nothing for up to 16 seconds (the reference app's
    // loading state). Nil once the card lands or the fetch comes back empty.
    @State private var linkLoadingUrl: URL?
    @State private var bulkForward: [Message]?
    @State private var showBulkDeleteConfirm = false
    /// 2026-09-24 feature-audit (delete-message): a bulk Delete for Everyone is still talking to the
    /// server; the selection bar shows a spinner and takes no taps until it ends.
    /// The header's "Delete All" — the whole conversation, not the selection. See `navigationBar`.
    @State private var showDeleteAllConfirm = false
    // In-chat search (opened from the profile's "search" tile) — a top bar + ↑/↓ through matches.
    /// ⛔ THE SEARCH TERM THE CHAT USES, NOT THE KEYS AS THEY ARE TYPED (perf audit T4). The field
    /// keeps its own text (`InChatSearchField`) and hands over the trimmed term once typing has
    /// paused for 250 ms, so a keystroke redraws the field only. The matcher, the row highlights and
    /// the results list all read this one value.
    @State private var searchTerm = ""
    /// Which search run is current; an older one's answer is dropped (the matcher runs off main).
    /// `pendingNavigate`: a run in flight was asked to move the list (a typed term). A newer run that
    /// supersedes it, such as the silent refresh on `itemsVersion`, takes that over, so the newest
    /// answer still navigates (2026-11-11: a message landing mid-search lost the jump).
    private final class SearchRun {
        var seq = 0
        var pendingNavigate = false
        func cancel() { seq &+= 1; pendingNavigate = false }
    }
    @State private var searchRun = SearchRun()
    @State private var searchCorpus: [InChatMessage] = []
    @State private var searchMatches: [InChatMessage] = []   // filtered, oldest→newest
    @State private var searchIndex = 0
    /// The results as a list instead of in the chat (the reference's "Show as List").
    @State private var searchAsList = false
    @State private var lastSearchText: String?   // identical-query dedup: arrows/focus don't re-run the search
    @State private var searchJumpSeq = 0         // coalesces rapid next/prev jumps — only the latest target lands
    @FocusState private var searchFocused: Bool
    // UIKit message list (opens at exact bottom, scroll-continuity on load-older, no jump).
    // Default ON now; the SwiftUI list stays as a fallback toggle in Settings ▸ Privacy while it settles.
    @State private var isAtBottom = true
    // Reported by the list, NOT `!isAtBottom`: the arrow now waits until the reader is about five
    // bubbles up, while isAtBottom stays at 44pt for everything that moves or marks read.
    @State private var showJumpButton = false
    /// How far the composer bar stands above the keyboard (or above the safe-area line at rest),
    /// reported by the list's controller, which is what places it. The floating overlays clear the
    /// bar by this. The default is one bar's worth so the first frame is not wrong.
    /// ⛔ NOT THIS VIEW'S STATE (perf audit T2): during a finger-driven keyboard dismiss it changes
    /// every frame, and as `@State` each frame re-ran this whole screen. It lives in `chrome.lift`,
    /// which only the few overlays that sit on it observe (`LiftReader`).
    private var composerLift: ComposerLiftBox { chrome.lift }
    /// This screen counted itself into the shared repository (`repo.open`), so it must count itself
    /// out on leaving. False for a suspended group, which opens nothing (2026-10-27).
    @State private var repoOpened = false
    /// The bar's side inset, reported with the lift by the same controller. The floating buttons
    /// and the @-mention popup align to it.
    @State private var composerSide: CGFloat = 20
    /// clientIds already re-driven automatically. Cleared whenever the signal drops, so every
    /// reconnection is worth one fresh attempt — see `autoRetryFailedMedia`.
    @State private var autoRetried: Set<String> = []
    @State private var sweptOnOpen = false   // the one open-the-chat retry sweep has run
    @State private var visibleRows = VisibleRowsBox()   // ids currently on screen → remember where I left
    @State private var tappedLink: URL?                 // link tapped in a bubble → ONE screen-level confirm
    @State private var tappedUserNotFound = false       // @username tapped but no such user (screen-level alert)
    // reference-style media open/close TEST (Settings > Privacy): the tapped photo/video springs from
    // the bubble rect instead of the system zoom transition.
    // Retired experiment (Settings toggle removed 2026-07-23): hard-off, ignoring any stored
    // value, so nobody stays stuck on the the reference app media-open path with no way back.
    @AppStorage("readReceipts") private var readReceiptsOn = true   // feeds the uikit tick + its cache key

    // Arrival high-water mark (audit S6): per-message arrival classification, not per-batch. A class
    // box — mutating it never re-runs the body.
    private final class ArrivalState {
        var newestCreatedAt = Date.distantPast
        var seeded = false
    }
    @State private var arrivalState = ArrivalState()

    // One drain per chat OPEN, not per onAppear (audit S5): returning from an in-chat profile push
    // re-fired the drain while the original send was still in flight → duplicate server doc + the
    // recipient's unread badge over-counted by one, permanently.
    private final class DrainGate { var done = false }
    @State private var drainGate = DrainGate()

    // Typing hygiene (audit M6): onChange(of: input) can't tell a keystroke from a programmatic
    // assignment, and independent setTyping Tasks could land out of order (remote "typing…" stuck
    // for the 15s expiry). suppressNext skips one onChange; chain serializes the writes.
    private final class TypingBox {
        var suppressNext = false
        var chain: Task<Void, Never>?
        var recordingRefresh: Timer?
        var typingRefresh: Timer?   // keeps a >15s composing burst alive on the other side
    }
    @State private var typingBox = TypingBox()

    private func setInputSilently(_ s: String) {
        // Arm the skip ONLY when the assignment will actually fire an onChange — assigning the same
        // value fires nothing, and the stranded flag then swallowed the FIRST real keystroke's
        // typing broadcast on every chat open with an empty draft (audit).
        if input != s { typingBox.suppressNext = true }
        input = s
        // A stale @mention can notify the wrong person (audit): mentionMap used to be cleared only
        // on send, so a pick made before a cancelled edit / draft restore / reply-cancels-edit swap
        // stayed on file and could resurface if the same name was ever typed by hand again. Every
        // programmatic replacement of the composer's content invalidates it — a plain-text draft is
        // just text until a name is picked again.
        mentionMap = [:]
    }

    private func broadcastTyping(_ v: Bool) {
        let prev = typingBox.chain
        let c = cid
        typingBox.chain = Task { await prev?.value; await ChatService.setTyping(c, v) }
    }

    // Recording rides the same serialized chain as typing — they write the SAME field, so an
    // out-of-order landing would stick one state over the other for the 15s expiry.
    private func broadcastRecording(_ v: Bool) {
        let prev = typingBox.chain
        let c = cid
        typingBox.chain = Task { await prev?.value; await ChatService.setRecording(c, v) }
    }
    @State private var settled = false   // suppress animated auto-scroll until the open transition + first load finish
    @State private var revealed = false  // list hidden until the first chunk has laid out — the chunked build was visible mid-push (user video)
    // (`replyStoryNS`, the zoom namespace a reply-opened story used to hero from, is gone with the
    // cover it belonged to. The quote thumbnail registers a rect for the flight instead — one flag
    // says whether this bubble's quote is a door at all, which is all the namespace was really
    // doing for the last few builds.)
    @State private var newWhileAway = 0
    @State private var unreadOnOpen = 0
    @State private var firstUnreadId: String?
    @State private var unreadJumpUsed = false   // owner 2026-10-21: the arrow's first-unread stop is spent
    @State private var didAnchorUnread = false
    /// The message a tapped notification announced (owner 2026-11-07), captured in `init` like
    /// `openedOnFocusMessage`. While it is missing from the rows, the open waits for the server
    /// window (`openAwaitsServer`), and the open never restores a saved reading position.
    @State private var openMid: String?
    /// The divider was held back for the server window (`openAwaitsServer`), so the server's own
    /// unread count may still place it after the reveal (`openReadPass`).
    @State private var dividerWaited = false
    /// The wait for the server window ran out (`giveUpServerAwait`, ~5 s): offline, or the tapped
    /// notification's message was deleted. `openAwaitsServer` is false from then on.
    @State private var openAwaitGaveUp = false
    /// The first land's 1.5 s wait for the server window on a chat whose cache is behind
    /// (`openCacheBehind`) has run out: the land goes ahead on the cached rows.
    @State private var behindHoldSpent = false
    /// This chat was opened ON a message (the floating voice bar): captured in `init`, see there.
    @State private var openedOnFocusMessage = false
    /// The post this chat was opened to (a quote card, the voice bar), kept for the whole open. The
    /// router's copy is consumed by the paging `.task`; read live, the list's later landing passes
    /// (the server window settling) found it gone and went to the newest (owner 2026-11-07, video:
    /// a quote card opened its channel on the post, then the chat jumped to the bottom).
    @State private var focusMessageId: String? = nil
    /// The saved-row paging (`.task` below the focus-message one) has run: found the row, hit its
    /// page cap, or hit its deadline. With `savedRowNeedsPaging` it holds the list's first land;
    /// never reset, so it can hold once per open and can never hold a chat that already landed.
    @State private var savedRowPagingDone = false
    // owner audit 2026-10-06 chat #10: quote / pin / "go to message" jumps page history in a Task;
    // the down arrow bumps this so a jump still loading when the reader asked for the bottom never
    // lands afterwards. Same "newer request wins" rule `searchJumpSeq` already gave search.
    @State private var jumpSeq = 0
    // owner audit 2026-10-06 chat #49: one token per flash, so an older flash's timer cannot clear a
    // newer flash of the same message early.
    @State private var flashSeq = 0
    // owner audit 2026-10-06 chat #13: how many controllers were already presented when this chat
    // appeared (normally 0). More than that = a sheet or cover is over the chat.
    @State private var baseCoverDepth = 0
    // owner audit 2026-10-06 chat #13: arrivals at the bottom while covered still owe a receipt.
    @State private var coveredReadPending = false
    @HeapState private var morePickerTarget: Message? = nil // any-emoji picker
    @HeapState private var channelReactTarget: Message? = nil   // a channel post's reactions (2026-10-29)
    @State private var reportSheet: ReportTarget?   // Report on a post or group message (2026-11-08)
    @State private var reactorsTarget: MessageRef?   // "who reacted" sheet (id only)
    @HeapState private var pendingDelete: Message? = nil
    /// owner 2026-10-18: an admin deleting other members' messages in a group (AdminDeleteSheet).
    @State private var adminDeleteRequest: AdminDeleteRequest?
    /// owner 2026-10-18: the words of the "You're restricted in this group" alert (voice, media).
    @State private var restrictedNoticeText = "An admin has turned off voice messages for you."
    @State private var restrictedNoticeTitle = "You're restricted in this group"
    // 2026-09-24 decision D14: a tapped failed message opens Resend / Delete instead of resending.
    @HeapState private var failedActionTarget: Message? = nil
    @HeapState private var editingMessage: Message? = nil   // INLINE edit — no modal/sheet
    // 2026-09-24 feature-audit: the message whose earlier versions are on screen, and the edits
    // still waiting for the server (their footer shows the sending clock until it answers).
    @State private var editHistoryTarget: MessageRef?   // id only
    @State private var editPendingIds: Set<String> = []
    @HeapState private var forwardTarget: Message? = nil    // forward-to-chat picker
    /// The forward sheet is open for Quote: it picks one chat and sends nothing itself.
    @State private var forwardIsQuote = false
    /// A channel post's share arrow: the Share with sheet (owner 2026-10-31).
    @HeapState private var sharePost: Message? = nil
    /// A plain flag now that the field is a `UITextView`: in, it asks the field to take or give up
    /// first responder; out, the field's delegate writes what actually happened (see
    /// `ChatComposerView.syncText`). `@FocusState` only ever spoke for a SwiftUI `TextField`.
    @State private var inputFocused = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dismiss) private var dismiss
    /// Non-nil only inside the profile sheet over a story: the header pulls the sheet away.
    @Environment(\.chatSheetPullDown) private var sheetPullDown
    @AppStorage("typingIndicators") private var typingPref = true
    @AppStorage("shareLastSeen") private var lastSeenPref = true

    private var me: String { AuthService.shared.uid ?? "" }

    // A person's display name: "You" for me, the member's name in a group, the 1:1 title otherwise.
    // Never the group name for a member (that was a bug in several call sites).
    private func personName(_ uid: String) -> String {
        if uid == me { return "You" }
        // In a group, the member's own name when this run has read it (audit 2026-10-26 item 22).
        return isGroup ? (GroupMemberRow.freshName(conversation, uid) ?? conversation?.names[uid] ?? "User") : title
    }
    /// ⛔ **A CHAT WITH A WALLPAPER IS ALWAYS DARK — OWNER, 2026-09-02, with a light-mode screenshot
    /// of a wallpapered chat: "Make it If User use custom welpeper always dark mode chats… if user
    /// non using welpeper if using default one That time only he can use dark mode and light mode".**
    ///
    /// A wallpaper is a photograph, and photographs are lit. In light mode the app's own surfaces go
    /// near-white and the incoming bubble's wash is built to sit on a picture, so the two fight and
    /// the whole screen washes out — which is what his screenshot shows. Dark is the only appearance
    /// the wallpapered chat was ever designed against.
    ///
    /// ⚠️ **PER CHAT, NOT PER APP.** `chatHasWallpaper` asks `WallpaperStore` for THIS cid, and that
    /// already folds in the all-chats default and treats an explicit per-chat "none" as no
    /// wallpaper. So a chat with no picture still follows the phone, which is exactly the half of
    /// his rule that keeps light mode usable.
    ///
    /// ⚠️ **THIS IS THE FLAG, AND IT IS NOT THE WHOLE MECHANISM.** It answers for everything that
    /// takes `dark` as an argument — the row models, the bubble palette, the chrome. Two other
    /// render paths cannot see it and are pinned separately, both in `body`: SwiftUI children read
    /// `\.colorScheme` from the environment, and hosted UIKit views resolve dynamic `UIColor`s from
    /// their own trait collection. See the note there. All three have to agree or the chat draws
    /// itself in two appearances at once, which is a bug this app has shipped before.
    ///
    /// ⚠️ **`.preferredColorScheme` IS NOT AN OPTION HERE and it is the obvious wrong turn.**
    /// `KulanApp` applies its own OUTSIDE `RootView`, and an outer one always wins — five pins in
    /// the auth flow were dead for weeks before anyone noticed. See [[kulan-preferredcolorscheme-trap]].
    ///
    /// ⛔⛔ REVERSED ON HIS WORD, 2026-09-29, with a screenshot of a wallpapered chat in dark mode:
    /// "bring back message list light mode and dark mode; now it works only in dark mode". A chat
    /// with a wallpaper follows the phone again, like every other chat. The built-in wallpapers
    /// carry a light and a dark palette for exactly this, and the preview's new dark/light button
    /// shows both. Everything above is kept as the history of why it was pinned; the three pins
    /// (this flag, the environment in `body`, `forceDark` on the list) are all lifted together.
    private var dark: Bool { scheme == .dark }

    init(cid: String, title: String, photoUrl: String?, preview: Bool = false, guest: PublicGroupGuest? = nil) {
        self.cid = cid
        self.title = title
        self.photoUrl = photoUrl
        self.preview = preview
        self.guest = guest
        // One repository per open chat, not one per init — see `ThreadRepository.forChat`.
        // A guest gets its own too, read-only (`previewOnly`), so the member's chat opened after
        // Join starts clean from the shared one.
        let r = (preview || guest != nil) ? ThreadRepository(cid: cid) : ThreadRepository.forChat(cid)
        if guest != nil { r.previewOnly = true }
        if guest?.readable == false { r.lockedGuest = true }
        _repo = State(initialValue: r)
        // ⛔ KNOWN FROM THE FIRST BODY (owner 2026-11-01: a channel opened with its post on the right,
        // as my own message, for the whole push). Rows are built in the first body and `onAppear`
        // comes after it, so cached rows drew as a 1:1 until then. `onAppear` still does the full
        // lookup with its stand-ins.
        let listed = ConversationsRepository.shared.conversations.first { $0.id == cid }
        _cachedConv = HeapState(wrappedValue: listed)
        _listHead = HeapState(wrappedValue: ListedConversation(listed))
        // ALWAYS start hidden — even a warm cache hit. Video showed the bug: when revealed started true
        // (cache hit), the chat was visible DURING the push transition at a not-yet-bottom position, then
        // jumped to the bottom. Starting hidden + settling under the veil (revealAtOpenAnchor, run from
        // onAppear for the cache path / onChange for the cold path) means it's never seen mid-scroll.
        _revealed = State(initialValue: false)
        // ⛔ READ HERE, NOT LIVE: the `.task` that pages to the focus message consumes the router's
        // id on its first line, so a later read cannot tell "no focus" from "focus, already taken".
        // `State(initialValue:)` keeps this first init's answer through every init SwiftUI runs after.
        _openedOnFocusMessage = State(initialValue: AppRouter.shared.pendingMessageId != nil)
        _focusMessageId = State(initialValue: AppRouter.shared.pendingMessageId)
        // A notification tap for THIS chat, from the last half minute (an older one never opened it).
        let tapped = AppRouter.shared.pendingOpenMid
        _openMid = State(initialValue: !preview && tapped?.cid == cid
                         && (tapped.map { Date().timeIntervalSince($0.at) < 30 } ?? false) ? tapped?.mid : nil)
    }

    private var threadScroll: some View {
        ScrollViewReader { proxy in scrollStack(proxy) }
            // Nobody to call (owner 2026-10-20): said in a centred alert. Here, not on the body's
            // chain, which is past the type-checker's budget.
            // One wording with the group page (A11, 2026-10-23): nothing failed, there is nobody to ring.
            .alert("Can't Call", isPresented: $showSoloCall) {
                Button("OK", role: .cancel) {}
            } message: { Text("You're the only one in this group.") }
            // ⛔ A GROUP FARIIN SUSPENDED OR CLOSED SHOWS NOTHING BUT WHY (owner 2026-10-20, after the
            // reference app): the messages are hidden, the reason sits in a pill in the middle, and
            // there is no message bar. A group its owner ENDED keeps its messages (groupModHidesChat).
            .opacity(groupModHidesChat ? 0 : 1)
            // A timed suspension ends by the clock: the chat comes back then (audit 2026-10-20).
            .task(id: conversation?.groupMod.untilMillis ?? 0) {
                let until = conversation?.groupMod.untilMillis ?? 0
                let wait = until / 1000 - Date().timeIntervalSince1970
                guard until > 0, wait > 0 else { return }
                try? await Task.sleep(nanoseconds: UInt64((wait + 0.5) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                muteLiftTick += 1
            }
            .allowsHitTesting(!groupModHidesChat)
            // The rules refuse a suspended group's messages (owner 2026-10-26); the hold lifted, the
            // chat listens again.
            .onChange(of: groupModHidesChat) { _, locked in
                repo.moderationLocked = locked
                if !locked {
                    // A chat that opened while locked never counted itself in (onAppear).
                    if !quiet && !repoOpened { repo.open(); repoOpened = true } else { repo.start() }
                }
            }
            // Followed or joined from the visitor's chat: this same screen carries on (see `becameMember`).
            .onChange(of: guest == nil) { _, member in if member && !preview { becameMember() } }
            .sheet(isPresented: $showSchedulePost) {
                SchedulePostSheet(text: input) { date in
                    let words = input.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task {
                        do {
                            try await ChannelService.schedule(cid: cid, text: words, at: date)
                            input = ""
                            ToastNotice.show("Scheduled for \(date.formatted(date: .abbreviated, time: .shortened)).")
                        } catch { ToastNotice.show(error.localizedDescription) }
                    }
                }
            }
            .overlay {
                if groupModHidesChat {
                    // ⛔ AN OPAQUE PAGE (owner 2026-10-26): the hidden list left the chat see-through, so
                    // the long-press preview showed the chat list behind it. The reference app's
                    // unavailable group: a plain page, why in the middle.
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 40)).foregroundStyle(.secondary)
                        Text(ChannelWords.forChat(cid, "This group is unavailable"))
                            .font(.headline).foregroundStyle(.primary)
                        Text(ChannelWords.forChat(cid, conversation?.groupMod.noticeText ?? ""))
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemBackground).ignoresSafeArea())
                    .transition(.opacity)
                }
            }
    }

    /// Suspended or disabled by Fariin (not ended by its owner): the chat is closed to view.
    private var groupModHidesChat: Bool {
        _ = muteLiftTick   // re-read when a timed hold runs out
        guard let conv = conversation, conv.isGroup, conv.groupMod.state != "ended" else { return false }
        return conv.groupMod.blocksSending()
    }

    // Extracted so the type-checker isn't overloaded (the inline `if` in the big chain broke the build).
    /// THE SAFETY-NUMBER NOTICE (owner 2026-08-14, the one real gap he asked to close first). The app
    /// could always show a safety number; nothing ever watched it. This says, in the chat where it
    /// matters, that the number is not the one we saw before.
    ///
    /// ⚠️ IT ACCUSES NOBODY, and that is deliberate. A reinstall or a new phone changes somebody's key
    /// too, and that is by far the commonest cause — so the line states the fact, offers the number,
    /// and blocks nothing. Tapping through to the verify screen counts as having seen it.
    @ViewBuilder private var keyChangeNotice: some View {
        // ⛔ ONE-TO-ONE CHATS ONLY (owner 2026-10-31: "remove that thing" over a channel's bar). Groups
        // and channels are not end-to-end encrypted, so a member's safety number says nothing about
        // them, and the bar sat over the pinned message.
        if keyChanged && !isGroup {
            Button {
                // A group dismisses every member's notice at once: the bar named them all, so
                // seeing it IS having seen all of them.
                for uid in keyChangedUids { SafetyKeyLog.acknowledge(uid) }
                keyChanged = false
                // A group has no single safety number, so there is nothing to open. The bar in a
                // group states the fact and stops there; the per-person number lives on each
                // member's own profile.
                if !isGroup { showEncryptionInfo = true }
            } label: {
                // ⛔ A SMALL GLASS CAPSULE, NOT A FULL-WIDTH BAR (owner 2026-11-01, his picture): the
                // icon and the line only. Tapping it is still the way to the verify screen.
                HStack(spacing: 8) {
                    Image(systemName: "lock.rotation").font(.system(size: 13, weight: .semibold))
                    Text(keyChangeText)
                        .font(.system(size: 13, weight: .medium)).lineLimit(1)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .liquidGlass(Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the safety number")
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16).padding(.top, 6)
        }
    }

    /// Who the pending notice is about. One person in a 1:1; in a group, every member whose key has
    /// been replaced since we last looked — ⚠️ a GROUP WAS PREVIOUSLY EXCLUDED ENTIRELY (`!isGroup`),
    /// so a member changing phone was silent, which is the one place it matters most: a group has
    /// more people in it and you know each of them less well.
    /// Recent voice notes whose file link has landed (see the `.task(id:)` that reads this).
    private var voiceFilesLanded: Int {
        repo.items.suffix(30).reduce(0) { $0 + ($1.isAudio && $1.audioUrl?.isEmpty == false ? 1 : 0) }
    }

    private var keyChangedUids: [String] {
        isGroup ? SafetyKeyLog.pendingAmong(groupMembers.filter { $0 != me })
                : (SafetyKeyLog.changedAt(otherUid) != nil ? [otherUid] : [])
    }

    /// ⚠️ IT ACCUSES NOBODY, and that is deliberate — see the note above. A reinstall or a new phone
    /// changes a key too, and that is by far the commonest cause.
    private var keyChangeText: String {
        guard isGroup else { return "\(title)'s safety number changed" }
        let names = conversation?.names ?? [:]
        let changed = keyChangedUids
        switch changed.count {
        case 0:  return "A safety number changed"
        case 1:  return "\(names[changed[0]] ?? "A member")'s safety number changed"
        default: return "\(changed.count) members' safety numbers changed"
        }
    }

    @ViewBuilder private var topPinArea: some View {
        // ⛔ NOT IN THE LONG-PRESS PREVIEW — owner, 2026-09-27, with the pinned bar ringed across the
        // top of the chat list's preview: "don't show pin bar". A preview is the messages only.
        if !searchActive && !quiet && !groupModHidesChat {   // search owns the top area — the pin bar hides while searching
            keyChangeNotice
            // ⛔ A LIVE CALL TAKES THE PIN BAR'S PLACE (owner 2026-10-20): the people in it, the
            // group's name, who has their mic on, and Join. The pins come back when it ends.
            CallBarOrPin(showCall: groupCallActive && CallFeatures.groupCalls && !notAMember,
                         title: title, video: groupCallVideo,
                         people: groupCallPeople.map { CallBarPerson(uid: $0, name: personName($0),
                                                                     photo: conversation?.photos[$0],
                                                                     mic: groupCallMicOn.contains($0)) },
                         onJoin: joinLiveGroupCall) { pinnedBar }
                // Measure the pin bar's height and feed it to the list so the floating date pill drops BELOW
                // it (the reference app behavior). 0 when nothing is pinned (pinnedBar is empty) → the pill stays put.
                .background {
                    GeometryReader { geo in
                        Color.clear.onChange(of: geo.size.height, initial: true) { _, h in
                            pinBarHeight = h
                        }
                    }
                }
        }
    }

    @ViewBuilder private func scrollStack(_ proxy: ScrollViewProxy) -> some View {
            // The message list runs edge-to-edge UNDER the nav bar so the native iOS 26
            // blur frosts the messages scrolling beneath it (seamless, no band). `.ignoresSafeArea(.top)`
            // lets the list extend under the header; the list's own inset logic (unchanged) still clears
            // the bars. The pinned-message bar floats as a top overlay, positioned below the header.
            // NOTE: this only changes ThreadView's layout — NativeMessageList's scroll/send/inset code
            // is untouched. The heavy modifier chain lives in messagesLayer() for the type-checker.
            messagesLayerErased(proxy)
            // Full-bleed under BOTH bars, SYMMETRICALLY. The top already ran under the nav (messages render
            // behind it, frosted) — the bottom must do the SAME so messages + wallpaper render UNDER the
            // composer instead of stopping above it (that gap = the plain white app background showing = the
            // "white composer" bug). The UIKit view still sees the real bottom safe area (composer safeAreaBar
            // + keyboard) exactly like it sees the top nav inset, so `.always` folds it and the newest message
            // still rests clear of the composer — same mechanism as the top, just mirrored.
            .ignoresSafeArea(.container, edges: [.top, .bottom])
            // NO custom edge blur. The hand-made gradient-masked bands (ef7b076) rendered as huge
            // frosted blocks through the MIDDLE of the chat on device (user screenshot, removed on
            // demand the same night) — the overlay alignment did not pin to the screen edges the way
            // it reasoned on paper. The progressive edge blur, if it comes, must be Apple's native
            // scroll edge effect, integrated properly — research first, prefer-native rule.
            // Jump-to-bottom chevron as a FLOATING OVERLAY (not inside the bar). It MUST NOT live in the
            // composer safeAreaBar: the bar now feeds the content inset, so a button that appears/disappears
            // there changed the bar height → changed the inset → the bottom gap "grew in stages" as you
            // scrolled (the reported bug). As an overlay it respects the bottom safe area (floats just above
            // the composer, rides the keyboard) and is fully tappable (padding, not offset).
            .overlay(alignment: .bottomTrailing) {
                LiftReader(box: composerLift) { lift, animated in
                    VStack(spacing: 10) {
                        if searchActive {
                            searchArrows   // the reference shows the search arrows here instead
                        } else {
                            reactionJumpButton   // sits ABOVE the arrow, like the reference
                            jumpToBottomButton
                        }
                    }
                    // ⛔ ABOVE THE COMPOSER, MEASURED WHERE THE COMPOSER IS PUT. This was a bare 10,
                    // which worked only while the bar was SwiftUI's `safeAreaBar` and grew the bottom
                    // safe area. The bar is UIKit's now, so the padding started at the keyboard and the
                    // arrow landed on the mic button (his screenshot, 2026-08-26).
                    .padding(.bottom, lift + 10)
                    // perf audit T2: on the keyboard's curve for a single move; a stream of moves (a
                    // finger dragging the keyboard) is followed 1:1 instead of restarting the curve
                    // every frame, which made the arrow trail and wobble behind the keyboard.
                    .animation(animated ? keyboard.systemAnimation : nil, value: lift)
                }
            }
            // Customize screenshot (owner 2026-11-13): offered for five seconds after a screenshot.
            // On the same layer and lift as the jump arrow, so it sits above the composer and rides
            // the keyboard with it (it was on the list's layer and came down over the bar).
            .overlay(alignment: .bottom) { screenshotOfferOverlay }
            // owner 2026-10-27: no "recording" bubble over the list any more; the header says
            // "recording…" where it says "typing…" (presenceSubtitle).
            // In-chat search as a list ("Show as List"): over the conversation, under the bars.
            .overlay {
                if searchActive && searchAsList && !searchMatches.isEmpty {
                    LiftReader(box: composerLift) { lift, _ in
                        InChatSearchList(rows: searchListRows,
                                         terms: ChatSearch.queryTerms(searchTerm),
                                         bottomInset: lift + 8,
                                         onSelect: openSearchResult)
                    }
                    .transition(.opacity)
                }
            }
            // Composer floats OVER the full-bleed list as a native iOS 26 blur bar (safeAreaBar); messages
            // scroll under it. The bar grows the bottom safe area; .always folds it into the content inset.
            .floatingBottomBar {
                // THE REFERENCE MODEL — NO background at all. The iOS-26 input toolbar is a
                // UIGlassContainerEffect: the container paints NOTHING across the bar; only the pill
                // controls themselves are Liquid Glass, blurring what passes directly under THEM.
                bottomBarContent
                    // Measure the composer bar's height and feed it to the list as extra bottom clearance.
                    // Because the list is full-bleed under the composer (.ignoresSafeArea(.container,.bottom)),
                    // the composer's own safe-area inset is NO LONGER folded in — so without this the newest
                    // message slides UNDER the bar. The keyboard still comes from the (un-ignored) keyboard
                    // safe area via .always, so this only adds the static bar height, no double-count.
                    .background {
                        GeometryReader { geo in
                            Color.clear.onChange(of: geo.size.height, initial: true) { _, h in
                                composerBarHeight = h
                            }
                        }
                    }
            }
            // ⛔ THE RECORDING PAUSE / CONTINUE BUTTON IS THE LIST'S NOW — its third home, and the
            // one where touches provably land (owner, builds 681 and 682: dead as a SwiftUI overlay
            // here, dead again as the bar's own subview above the bar's bounds). See
            // `MessageListController.setVoiceControl`; ThreadView only tells it what to be, via the
            // `voiceControl` parameters on the list.
            // A key that changes WHILE the chat is open (their reinstall lands mid-conversation) has
            // to say so there and then, not on the next open.
            .onReceive(NotificationCenter.default.publisher(for: .peerKeyChanged)) { note in
                // In a group the uid that changed is any MEMBER, not `otherUid` (which is empty
                // there) — the old test could therefore never pass for a group.
                guard let uid = note.object as? String, uid != me else { return }
                let mine = isGroup ? groupMembers.contains(uid) : uid == otherUid
                guard mine else { return }
                withAnimation(.easeInOut(duration: 0.2)) { keyChanged = true }
            }
            // Per-chat wallpaper behind the messages (extends under the bars). The anchor riding on
            // it is what the bubble slices measure themselves against — see WallpaperBlur.
            .background {
                // The picture solves against the WINDOW, not against this container — see the note
                // in `ChatWallpaperBackground`. This is the one call site that is full-screen, and
                // it is the one where the container's height changes underneath the photo (the
                // keyboard leaving as the attach panel arrives).
                ChatWallpaperBackground(cid: cid, pictureSize: WallpaperBlur.windowFrame.size)
                    .overlay { WallpaperAnchor(cid: cid) }
                    .ignoresSafeArea()
            }
    }

    /// Does this chat have a wallpaper? Handed to every bubble, which decides its own surface from it.
    ///
    /// The `version` touch is the same one `ChatWallpaperBackground` makes and it is load-bearing
    /// for the same reason: the store bumps it when the picker applies, so the bubbles and the
    /// picture they sit on re-render together. Without it the wallpaper could appear under bubbles
    /// still drawing themselves flat, until something else happened to invalidate them.
    private var chatHasWallpaper: Bool {
        let store = WallpaperStore.shared
        _ = store.version
        return store.hasWallpaper(for: cid)
    }

    /// The blurred picture of this chat's wallpaper that incoming bubbles show slices of — see
    /// `WallpaperBlur`. Nil with no wallpaper or under Reduce Transparency. Cached inside; the first
    /// read after a chat open, a theme flip or a wallpaper change is the one that renders.
    ///
    /// The window is the reference frame because the wallpaper is drawn `.ignoresSafeArea()` behind
    /// this whole screen. For the 0.35s of a push transition the screen is not yet at the window's
    /// origin and every slice is offset by the slide; at radius 20 under an 80% wash that is not a
    /// thing anyone can see, and theirs has the same moment.
    /// Where the loading skeleton starts: the status bar plus the navigation bar, read off the
    /// WINDOW because this screen ignores the safe area (see the skeleton's note).
    ///
    /// ⚠️ 44 IS THE INLINE BAR'S OWN HEIGHT, and it is a constant rather than a measurement because
    /// the bar is not in this view's hierarchy to measure. The chat header is always inline — it is
    /// `ChatNavigationItem`'s `titleView`, never a large title — so there is no second value it
    /// could take.
    private static var skeletonTopInset: CGFloat {
        let top = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.top }
            .max() ?? 59
        return top + 44
    }

    private var wallpaperBlur: WallpaperBlurState? {
        WallpaperBlur.state(for: cid, dark: dark, frame: WallpaperBlur.windowFrame)
    }

    // Type-erase the heavy messages chain at the scrollStack boundary: the chain's opaque type grew past
    // the type-checker's budget ("unable to type-check this expression in reasonable time") when another
    // onChange was added. AnyView resets the complexity scrollStack sees; one wrapper, no behavior change.
    private func messagesLayerErased(_ proxy: ScrollViewProxy) -> AnyView { AnyView(messagesLayer(proxy)) }

    // First half of the messages chain (list + reveal + arrival handling), extracted so each half's
    // type-check stays bounded. messagesLayer stacks the remaining handlers on the erased boundary.
    @ViewBuilder private func messagesLayerCore(_ proxy: ScrollViewProxy) -> some View {
            listContainer(proxy)
            // Appear fully-formed: the cache chunk lands DURING the push transition
            // and the pinned-bottom re-layout read as the whole chat jumping/wiggling.
            // The UIKit list opens at the exact bottom on its own, so it needs no reveal veil.
            .opacity(1)   // the UIKit list manages its own reveal (alpha until the first frame is final)
            // Reveal only once the FULL first page is loaded + laid out (didInitialLoad) — NOT on the
            // first single message. Revealing on the first message showed the chat while cache→live
            // chunks were still landing, so the pinned-bottom layout re-flowed DURING the push and the
            // chat visibly jumped. didInitialLoad means the initial page is decrypted and settled, so
            // it fades in stable. Demo chats set didInitialLoad synchronously — hence their smoothness.
            .onChange(of: repo.didInitialLoad) { _, done in
                if done, !revealed { revealAtOpenAnchor(proxy) }
            }
            .task {
                // Safety net: if didInitialLoad is slow (or the chat is genuinely empty), still reveal
                // so the composer / empty state shows.
                // The behind-cache hold on the first land lasts 1.5 s at most (`openCacheBehind`).
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    behindHoldSpent = true
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
                if !revealed { revealAtOpenAnchor(proxy) }
                await giveUpServerAwait(proxy)
            }
            .onAppear {
                // Cache-seeded chat: didInitialLoad is already true, so the reveal onChange never fires —
                // settle-under-veil here too (not a single scrollTo) so the cache path also never shows
                // the chat mid-scroll during the push transition.
                if repo.didInitialLoad { revealAtOpenAnchor(proxy, settlePasses: 3) }   // measured -> reveal fast (no blink)
            }
            // Interactive keyboard dismiss on drag is handled in UIKit (collectionView.keyboardDismissMode
            // = .interactive); the SwiftUI modifier here was a no-op on the representable.
            // Keyed on itemsVersion, not count (audit S6): a trim-neutral emission (new message + LRU
            // drop in one commit) left the count unchanged, so its arrival was invisible to receipts,
            // badges, and the own-send glide.
            .onChange(of: repo.itemsVersion) { _, _ in
                // PER-MESSAGE classification (audit S6): the old handler classified the whole batch by
                // its LAST author — their message + my echo in one Firestore commit read as "mine", so
                // the read receipt was skipped (a standing contributor to the tick complaints), and a
                // 3-message burst counted as "1" on the jump button. Fresh = genuinely newer than the
                // newest we'd seen (prepends of old history never count).
                // 2026-09-24 audit: the message being edited was deleted for everyone (tombstone) or
                // burned by its timer (gone from inside the window, not trimmed off its old end) —
                // leave edit mode instead of keeping an "Editing" banner over nothing.
                if let e = editingMessage {
                    let live = repo.items.first(where: { $0.id == e.id })
                    let inWindow = repo.items.first.map { $0.createdAt <= e.createdAt } ?? false
                    if live?.deleted == true || (live == nil && inWindow) { cancelEdit() }
                }
                let newestBefore = arrivalState.newestCreatedAt
                let seeded = arrivalState.seeded
                arrivalState.seeded = true
                // The high-water ratchets on DELIVERED messages only. My optimistic bubble carries a
                // LOCAL Date(), which runs ahead of the server stamp on a message the other person
                // composed a moment earlier — raising the mark past it meant their message was never
                // "fresh", so it got no read receipt and no jump count (my own regression: the two of
                // us typing at once). sendState != nil is exactly the not-yet-delivered case.
                if let newest = repo.items.last(where: { $0.sendState == nil })?.createdAt,
                   newest > arrivalState.newestCreatedAt {
                    arrivalState.newestCreatedAt = newest
                }
                if !settled {
                    // INITIAL LOAD (clean): pin to the OPEN ANCHOR as cache→live chunks land — invisible
                    // under the reveal veil. (proxy path retained from the pre-native list.)
                    let a = openAnchor
                    proxy.scrollTo(a.id, anchor: a.edge)
                    return
                }
                guard seeded else { return }   // first emission just seeds the high-water mark
                let fresh = repo.items.filter { $0.createdAt > newestBefore }
                guard !fresh.isEmpty else { return }
                let incoming = fresh.filter { $0.authorId != me }
                // My own send ALWAYS glides to the newest message — even when I was reading history.
                // sendState != nil = the OPTIMISTIC insert (the actual send action). The server echo
                // arrives with a slightly different timestamp and must not re-trigger the glide if the
                // user scrolled away in the meantime.
                if fresh.contains(where: { $0.authorId == me && $0.sendState != nil }) && !isAtBottom {
                    nativeScrollTarget = "BOTTOM"
                } else if !incoming.isEmpty && !isAtBottom {
                    newWhileAway += incoming.count   // per message, not per batch
                }
                // Read receipts: only for INCOMING messages the user can actually see (at the bottom) —
                // never while scrolled up reading history. Own sends in the same batch no longer mask them.
                // ACTIVE only (2026-09-24 audit): the listener keeps delivering while the app is in
                // the background (a voice note or a call keeps it awake), and those arrivals were
                // marked read with nobody looking. `didBecomeActive` below sends the receipt instead.
                if !incoming.isEmpty && isAtBottom && !repo.iBlocked && !quiet
                    && UIApplication.shared.applicationState == .active {
                    // owner audit 2026-10-06 chat #13: a sheet or cover over the chat hides the
                    // newest rows, and sheets fire no onDisappear. Hold the receipt until it closes.
                    if chatCovered {
                        armCoveredRead()
                    } else {
                        ChatService.markReadThrottled(cid)
                        // Keep the stored unread counter at 0 for live-read arrivals too — otherwise the
                        // badge goes stale if the app is killed while this chat is still open.
                        Task { await ChatService.resetUnread(cid) }
                    }
                }
            }
            // (chain continues in messagesLayer below — split at this erased boundary for the type-checker)
    }

    // Second half of the messages chain. messagesLayer grew past the compiler's type-check budget as ONE
    // expression; the erased AnyView boundary between the halves resets the opaque-type complexity.
    @ViewBuilder private func messagesLayer(_ proxy: ScrollViewProxy) -> some View {
        AnyView(messagesLayerCore(proxy))
            .onChange(of: repo.messages.count) { _, _ in anchorUnread(proxy) }
            // The window trim must never delete the rows the reader is currently viewing (that deletion
            // yanked the viewport while reading history) — pause it whenever they're away from the bottom.
            .onChange(of: isAtBottom) { _, atB in repo.readerAwayFromBottom = !atB }
            // Always default the pinned bar to the LAST (most recent) pin; tapping then cycles.
            // visiblePinIds, not repo.pinnedMessageIds: deleting a pin "for me" leaves the shared
            // list untouched, so watching the raw list never fired and the bar kept a stale index
            // (and, on the last pin, a stale height).
            .onChange(of: visiblePinIds) { _, ids in
                pinIndex = max(0, ids.count - 1)
                // The bar's height is reported by a GeometryReader ON the bar — when the last pin is
                // removed the bar unmounts and nothing reports 0, so the floating date pill stayed at
                // the lowered position forever (user report). Reset explicitly.
                if ids.isEmpty { pinBarHeight = 0 }
            }
            .onChange(of: unreadOnOpen) { _, _ in anchorUnread(proxy) }
            // A divider held back for the server's window (`openAwaitsServer`) is placed when it lands.
            .onChange(of: repo.serverWindowSettled) { _, _ in anchorUnread(proxy) }
            // A reaction changes no message text, so it arrives as a content-only update — this is the
            // one signal that sees it.
            .onChange(of: repo.itemsVersion) { _, _ in
                noteReactionChanges()
                dropDeletedReplyTarget()   // 2026-09-24 feature-audit (delete-message)
            }
            // Reaching the newest message means you have caught up; the badge has nothing left to say.
            .onChange(of: isAtBottom) { _, atBottom in
                if atBottom, reactionJumpId != nil {
                    withAnimation(.easeInOut(duration: 0.2)) { reactionJumpId = nil }
                }
            }
            // (Removed, audit: the typing auto-scroll "revealed" an in-list typing bubble that does
            // not exist — typing lives in the HEADER only — and the loose 44pt at-bottom test yanked
            // a near-bottom reader to exact bottom on every typing flip, revealing nothing.)
            // Keyboard opening: if I was already at the bottom, keep the newest messages pinned right
            // above the keyboard. The list's inset pin covers this at the UIKit level; this explicit
            // glide is the belt-and-suspenders for cases where focus lands before the keyboard frame —
            // and it too was a proxy.scrollTo NO-OP that never executed (the "tap input → conversation
            // doesn't move" report).
            .onChange(of: inputFocused) { _, focused in
                // Wake the Taptic Engine while the keyboard is coming up. `prepare()` has to run
                // BEFORE the interaction, not at the moment of it — called on the tap it is worth
                // nothing. Opening the composer is the earliest honest signal that a send is coming.
                if focused { Haptics.prepare(.light) }
                // ⛔ NO SCROLL FROM HERE. This used to fire a 0.05s-delayed animated scroll to the
                // bottom on focus, "belt and braces" for the inset pin. The reference app moves its
                // list ONLY through the inset update inside the keyboard's own animation, and so
                // does ours now: a reader at the bottom is kept there by `updateInsets` on the keys'
                // curve. A second, delayed scroll was a second clock, and the exact thing his
                // 2026-08-26 spec forbids ("no arbitrary delays, no scrollToBottom()").
            }
            // (Jump-to-bottom button moved: it's anchored ABOVE the composer bar in scrollStack — the list
            // is full-bleed now, so a list-anchored overlay landed at the raw screen bottom UNDER the bar.)
            // Float the composer OVER the messages (iOS 26 native via safeAreaBar):
            // the glass dims/blurs the messages scrolling under it like the native bars;
            // the scroll content auto-insets so the last message never hides.
            // Skeleton placeholder bubbles until the first page is ready (cold load only;
            // a cached chat flips didInitialLoad instantly, so this never flashes).
            .overlay {
                // Also while a thin history pages itself in with nothing to show yet (owner
                // 2026-11-08, a channel whose newest pages are all deleted posts): loading, not an
                // empty chat.
                if (!repo.didInitialLoad && repo.skeletonArmed) || (repo.historyTopUpRunning && repo.items.isEmpty) {
                    // ⛔ IT MUST NOT RUN UP UNDER THE HEADER — his report, 2026-09-16: "skeleton
                    // messages is looks wrong, entering inside the top", with the first placeholder
                    // bubble sitting behind the avatar and name.
                    //
                    // ⚠️ AN OVERLAY TAKES THE FRAME OF WHAT IT IS ON, and this list is full-bleed by
                    // design — it runs under the bar so the glass has something to blur, which is the
                    // whole point of the note above. The skeleton inherited that frame and started
                    // drawing at the physical top of the screen, where the real messages never do:
                    // they are held off it by the list's own content inset.
                    //
                    // ⛔ `safeAreaPadding` WAS THE FIX AND IT ADDED NOTHING — his report, 2026-09-16,
                    // the same screenshot again after 747 shipped. That modifier pads by the
                    // CURRENT safe-area inset, and this overlay sits inside
                    // `.ignoresSafeArea(.container, edges: [.top, .bottom])` — where that inset is
                    // ZERO by definition. It was asking the system for a number the system had
                    // already been told to forget.
                    //
                    // The window is the reference frame here, for the same reason the wallpaper
                    // takes it a few lines down: this screen is drawn ignoring the safe area, so the
                    // only place the real inset still exists is the window.
                    LiftReader(box: composerLift) { lift, _ in
                        ThreadSkeleton()
                            .padding(.top, Self.skeletonTopInset)
                            // 2026-10-27: the skeleton now fills from the bottom, so it stops above the
                            // composer (the same lift the jump arrow uses) instead of running under it.
                            .padding(.bottom, lift + 10)
                    }
                    .allowsHitTesting(false)
                }
            }
            // A chat with nothing in it yet says what it is. Every standard messenger does this: two of
            // the reference apps put a lock notice where the first message will go, a third fills the
            // same space with an empty-state line. Ours takes the lock notice, and states what is
            // actually protected (messages AND calls) rather than naming the app that protects it.
            .overlay(alignment: .center) { encryptionNotice }
            // Brief toast (e.g. reply to a deleted original), at the BOTTOM above the composer (owner
            // 2026-11-07: "make it bottom, not centre"), the same lift the jump arrow uses.
            .overlay(alignment: .bottom) {
                if let t = jumpToast {
                    LiftReader(box: composerLift) { lift, _ in
                        Text(t).font(.system(size: 14, weight: .medium)).foregroundStyle(.white)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.black.opacity(0.8), in: Capsule())
                            .padding(.bottom, lift + 12)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
                }
            }
    }

    // Floating jump-to-bottom button — appears when scrolled up, with a count of messages that arrived
    // while away. Anchored above the composer bar (see scrollStack).
    /// The new-reaction badge. Appears ONLY while there is an unseen reaction on one of my messages
    /// and I am not at the bottom; tapping scrolls to that message and flashes it, then it is gone.
    @ViewBuilder private var reactionJumpButton: some View {
        if let id = reactionJumpId, !recordingHeld, !recordLocked {
            Button {
                flashAndScroll(id)
                withAnimation(.easeInOut(duration: 0.2)) { reactionJumpId = nil }
            } label: {
                Text(reactionJumpEmoji)
                    .font(.system(size: 19))
                    .frame(width: 40, height: 40)
                    .liquidGlass(Circle(), interactive: true)
            }
            .buttonStyle(.plain)
            .padding(.trailing, composerSide)   // the composer's edge, reported by the controller that places it
            // On the keyboard's own curve, as the bar is: its side inset changes inside the keyboard
            // block in UIKit, and without this the button snapped 29 → 20 while the bar slid.
            .animation(keyboard.systemAnimation, value: composerSide)
            .transition(.scale.combined(with: .opacity))
        }
    }

    /// Watch my own messages for reactions that ARRIVED (not ones that were already there when the
    /// chat opened). The first pass only seeds the baseline — otherwise every existing reaction in the
    /// loaded window would fire the badge the moment you walk into a chat.
    private func noteReactionChanges() {
        var sigs: [String: String] = [:]
        var arrived: (id: String, emoji: String)?
        // 2026-09-24 feature-audit: a message whose reactions went to zero keeps an empty baseline
        // (""), so a reaction added back later is seen as new. Dropping it made that re-add look like
        // a never-seen message and the badge stayed quiet.
        for m in repo.items where m.authorId == me {
            let sig = m.reactions.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
            sigs[m.id] = sig
            // Changed since we last looked, and the change is someone ELSE's reaction. Diff against
            // the OLD map: only an entry that is NEW or CHANGED counts — the old "any non-mine
            // reaction exists" test fired on removals and could name the wrong emoji (audit).
            if let old = seenReactionSigs[m.id], old != sig {
                var oldMap: [String: String] = [:]
                for pair in old.split(separator: ",") {
                    let kv = pair.split(separator: "=", maxSplits: 1)
                    if kv.count == 2 { oldMap[String(kv[0])] = String(kv[1]) }
                }
                if let fresh = m.reactions.first(where: { $0.key != me && oldMap[$0.key] != $0.value }) {
                    arrived = (m.id, fresh.value)
                }
            }
        }
        let seeding = !reactionSigsSeeded
        seenReactionSigs = sigs
        reactionSigsSeeded = true
        guard !seeding, let a = arrived, !isAtBottom else { return }
        reactionJumpEmoji = a.emoji
        withAnimation(.spring(response: 0.35, dampingFraction: 0.7)) { reactionJumpId = a.id }
    }

    // Drawn only on a chat that genuinely has nothing in it, and only AFTER the first page has landed
    // (didInitialLoad) — otherwise it flashes over every cold open while the messages are still being
    // decrypted, which is the same mistake the skeleton above is written to avoid.
    //
    // An OVERLAY, not a list row. Same reason as the recording bubble: a transient row goes through the
    // inverted list's scroll machine, and this one would insert and remove itself at the exact moment
    // the first message arrives — the worst possible time to move that layout.
    /// ⛔ THE GROUP CARD STAYS — Kasim 2026-10-22 (reverses "gone at the first real message", owner
    /// 2026-10-19): once the group has real messages the card moves from the middle of the empty chat
    /// to the very start of the history, above the oldest message, and stays there. Only when the
    /// whole history is loaded (`!repo.canLoadOlder`), so it is never wedged between pages; scrolling
    /// up to the start shows it. The empty chat keeps the centred card (`encryptionNotice`).
    private var groupHistoryCard: (view: AnyView, key: String)? {
        // A channel's start (owner 2026-10-29): no privacy pill (it read as the reference app's; the
        // article is a row on the channel's page). Its owner and admins get the channel's card:
        // share it, edit it. A follower sees the posts from "Channel created" on.
        // ⛔ FROM THE FIRST FRAME WHEN THE WHOLE CHANNEL IS KNOWN TO BE HERE (owner 2026-11-01: the
        // card came late). A channel under a page of posts has nothing older to wait for, so it does
        // not wait for the rows or the server. An old channel's count may be short of its real
        // history; a full page then takes the card away again, so it never sits between pages.
        if let conv = conversation, conv.isChannel, !preview,
           (repo.didInitialLoad && repo.historyStartReached)
            || (repo.items.count < 20 && conv.postCount < 20) {
            if conv.admins.contains(me) || conv.isOwner(me) {
                let key = ["chadm", conv.title, conv.avatarUrl ?? "", conv.groupDescription, "\(conv.followerCount)",
                           conv.publicName, "\(conv.isPublic)", "\(dark)"].joined(separator: "|")
                return (AnyView(ChannelAdminCard(conv: conv, me: me).padding(.vertical, 14)), key)
            }
            // Everyone else gets the channel's own card (owner 2026-10-31).
            let key = ["chfol", conv.title, conv.avatarUrl ?? "", conv.groupDescription, conv.publicName,
                       "\(conv.isPublic)", "\(conv.showsGroupBadge)", "\(dark)"].joined(separator: "|")
            return (AnyView(ChannelFollowerCard(conv: conv).padding(.vertical, 14)), key)
        }
        // `cacheLooksWhole` (owner 2026-10-28): from the saved copy, before the server has answered.
        guard repo.didInitialLoad, isGroup, !notAMember, !preview, repo.historyStartReached,
              let conv = conversation, !repo.items.isEmpty else { return nil }
        let key = [conv.id, conv.title, conv.avatarUrl ?? "", "\(conv.users.count)", "\(conv.admins.count)",
                   conv.createdBy, "\(dark)", "\(conv.hashValue)"].joined(separator: "|")
        return (AnyView(GroupWelcomeCard(conv: conv, me: me, dark: dark).padding(.vertical, 20)), key)
    }

    @ViewBuilder private var encryptionNotice: some View {
        // A group with only its own notices in it (the "created the group" line) shows the group's
        // welcome card instead (owner 2026-10-19). Only while the chat is truly empty: once it holds
        // even system lines the card is a row above them (`groupHistoryCard`), because centred over
        // the list it covered them (owner 2026-10-26, "badges text is going under the card").
        if repo.loadFailed, repo.items.isEmpty, !preview {
            // The load failed: say so, never pass it off as an empty new chat.
            VStack(spacing: 8) {
                Text("Couldn't load messages")
                    .font(.subheadline.weight(.semibold))
                Text("Check your connection and try again.")
                Button("Try Again") { repo.retryLoad() }
                    .font(.subheadline.weight(.semibold))
                    .padding(.top, 2)
            }
            .modifier(EmptyChatNotice())
        } else if repo.didInitialLoad, isGroup, !notAMember, !preview, let conv = conversation,
           repo.items.isEmpty, !conv.isChannel, !repo.historyTopUpRunning {
            GroupWelcomeCard(conv: conv, me: me, dark: dark)
        } else if repo.didInitialLoad, repo.items.isEmpty, !notAMember, !isGroup {
            // Groups are NOT end-to-end encrypted (owner 2026-10-19 / 2026-10-23), so a group never
            // wears the lock line; and since 2026-10-28 no "not encrypted" line either (owner: it made
            // people doubt the group). 1:1 chats keep theirs word for word.
            let line = Text("\(Image(systemName: "lock.fill")) Messages and calls are end-to-end encrypted. Only people in this chat can read or listen to them.")
            // ⛔ LEARN MORE OPENS fariin.com/safety — owner 2026-10-15: the safety page sat where
            // nobody looks; every new chat shows this line, the way the reference app's notice
            // leads to its security page. It used to open the safety-number screen, which is a
            // check between two devices, not an explanation; that stays one tap away in the
            // contact's info (Verify Encryption) and on the key-changed bar. Groups get the link
            // too now, since the page is not about one person.
            Button { if let u = URL(string: "https://fariin.com/safety") { WebLink.open(u) } } label: {
                // Fixed brand blue, not accentColor — accentColor is WHITE in dark mode, which is
                // the bug that made the jump-button count invisible.
                (line + Text(" Learn more").foregroundStyle(Theme.defaultBubble(dark)))
                    .modifier(EmptyChatNotice())
            }
            .buttonStyle(.plain)
        }
    }

    // One exception to the list's distance test: anything that landed while the reader was away brings
    // the arrow back at once, count and all, however small the scroll was. `newWhileAway` zeroes itself
    // the moment the bottom is reached, so this never keeps the button up on its own.
    // ⛔ NOT IN THE LONG-PRESS PREVIEW — owner, 2026-09-27, composer and arrow ringed: "in preview
    // don't show the composer and the arrow button". A preview is the messages only.
    private var showsJumpButton: Bool { !preview && (showJumpButton || newWhileAway > 0) }

    @ViewBuilder private var jumpToBottomButton: some View {
        if showsJumpButton && !recordingHeld && !recordLocked {   // hide the down-arrow while recording
            Button {
                // Two-stage: if there are unread messages I haven't reached yet, jump
                // to the FIRST unread; otherwise glide to the newest message.
                // ⛔ AND ONLY IF THE DIVIDER IS ABOVE ME. Theirs walks the visible rows and takes the
                // unread tier only `if isScrolledAboveUnreadIndicator` — no visible row sits below the
                // indicator. Without that test a reader already BELOW the divider who taps a
                // down-arrow is scrolled UP, which reads as the button being broken rather than as a
                // feature. The lander's own guard ("don't move if the target is entirely on screen")
                // does not catch it, because an upward move to an off-screen row is a legal jump.
                // owner audit 2026-10-06 chat #10: any quote / pin / search jump still paging is
                // superseded by this tap, so it cannot pull the reader away once its pages land.
                jumpSeq += 1
                searchJumpSeq += 1
                // owner audit 2026-10-06 chat #11: the index comes from the same doc-id search as the
                // row. `indexById` is keyed by rowId (clientId ?? id), so looking the doc id up there
                // was nil for every modern message and this branch never ran.
                if !unreadJumpUsed, let unread = firstUnreadId,
                   let unreadIdx = repo.items.firstIndex(where: { $0.id == unread }),
                   !visibleRows.ids.isEmpty,
                   !repo.items.enumerated().contains(where: { i, m in
                       i > unreadIdx && visibleRows.ids.contains(m.id)
                   }) {
                    // rowId, not doc id — the native list keys rows by clientId ?? id, and every
                    // modern message has a clientId, so the untranslated id failed the lookup
                    // silently and the first tap did nothing (audit finding).
                    nativeScrollTarget = repo.items[unreadIdx].rowId
                    // Consumed → next press goes to the bottom. owner 2026-10-21: by a flag, not by
                    // clearing `firstUnreadId`, which took the 33pt divider out of the row being
                    // scrolled to. The divider stays put for the whole visit.
                    unreadJumpUsed = true
                } else {
                    // STRAIGHT TO THE LIST, NOT THROUGH FIVE LAYERS (owner, third report, still dead
                    // on 570 with all three earlier fixes in it). The binding below is one-shot, and
                    // between it and the scroll sit an updateUIView pass and an apply() with its own
                    // early returns; this wire has nothing in between. Both are fired: whichever
                    // arrives second finds the reader already at the target and returns.
                    NotificationCenter.default.post(name: .chatListJumpToNewest, object: nil)
                    nativeScrollTarget = "BOTTOM"
                    newWhileAway = 0
                }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 16, weight: .bold))
                    // Explicit per-mode color + a soft counter-shadow so the glyph stays readable in
                    // dark mode AND over a bright wallpaper.
                    .foregroundStyle(dark ? .white : .black)
                    .shadow(color: (dark ? Color.black : Color.white).opacity(0.35), radius: 2)
                    .frame(width: 40, height: 40)
                    // ⛔ NOT INTERACTIVE — owner, 2026-08-24: "when I click or hold the button it
                    // looks like a translucent background".
                    //
                    // ⚠️ `interactive()` IS THE PRESSED LOOK, NOT THE RESTING ONE. iOS 26's touch
                    // reactive glass brightens and swells while a finger is on it, which reads as
                    // depth over a plain background and as the disc DISSOLVING over a busy wallpaper
                    // — his shot is a blue nebula, and the pressed circle all but vanished into it.
                    // The resting glass is unchanged, so nothing about how it normally looks moves.
                    //
                    // ⚠️ It stays interactive nowhere else by accident: the composer's + and mic sit
                    // on the composer's own glass and are read against that, not against a picture.
                    .liquidGlass(Circle())
                    .overlay(alignment: .top) {
                        if newWhileAway > 0 {
                            Text("\(newWhileAway)").font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 1)
                                // Fixed brand blue — Color.accentColor is WHITE in dark mode, so a white
                                // number on it was invisible (the reported "can't see the count" bug).
                                // Owner 2026-10-23: Liquid Glass, tinted with that same blue, like
                                // the arrow it sits on (was a flat blue capsule).
                                .liquidGlass(Capsule(), tint: Theme.defaultBubble(dark))
                                .offset(y: -9)
                        }
                    }
            }
            .padding(.trailing, composerSide)   // the composer's edge, reported by the controller that places it
            // On the keyboard's own curve, as the bar is: its side inset changes inside the keyboard
            // block in UIKit, and without this the button snapped 29 → 20 while the bar slid.
            .animation(keyboard.systemAnimation, value: composerSide)
            .transition(.scale.combined(with: .opacity))
            .animation(.spring(response: 0.32, dampingFraction: 0.72), value: showsJumpButton)
        }
    }

    // The bottom bar (composer / selection / blocked etc.), extracted so scrollStack can apply it OUTSIDE
    // the full-bleed list (the list runs under it via .ignoresSafeArea(.bottom); its height is fed back as
    // the list's manual bottom inset). A native iOS 26 blur bar (safeAreaBar) that messages scroll under.
    /// Is the COMPOSER the active bottom bar?
    ///
    /// ⚠️ It is the negation of `bottomBarContent`'s chain, written once and read by both, because
    /// the two must never disagree: if this said yes while the chain drew a blocked bar, the phone
    /// would show two bars stacked — the controller's composer and SwiftUI's panel.
    ///
    /// This mirrors the reference's `shouldAttachToKeyboardLayoutGuide`: only the real composer
    /// hangs from the keyboard. Their blocking and error panels pin to the screen bottom, and ours
    /// stay in SwiftUI for the same reason — there is no keyboard when you cannot type.
    private var canShowComposer: Bool {
        // The UIKit bar lives in the list's controller, so the preview's empty `bottomBarContent`
        // never hid it: `nil` state here is what takes it out (`hideComposer`). See `showsJumpButton`.
        !quiet && !selecting && !searchActive && !notAMember && !groupModBlocked && !cannotSendAnnouncement && !iAmMuted
            && !repo.iBlocked && requestStance != .incoming
            // Owner 2026-10-23 (build 1016): a new person with requests off shows Delete / Accept
            // only, drawn by SwiftUI; the controller's composer stayed up under it, so the list kept
            // the composer's shorter clearance and the bar covered the last message.
            && !newPersonUnanswered
            // ⛔ A CORRECT CHAT KEY OPENS THE COMPOSER AT ONCE — owner, 2026-10-04: "don't show Chat
            // Key accepted, open the text bar automatically". The server has already accepted the
            // key when `keyAccepted` goes up (it writes `accepted`); only this phone's snapshot of
            // the chat lags, so the two locked states are lifted from that moment.
            && (requestStance != .awaitingReply || keyAccepted)
            && (!cannotMessageThem || keyAccepted)
            && !otherAccountDeleted   // 2026-09-24 decision D15
    }

    /// 2026-09-24 decision D-composer-5: the reasons in `canShowComposer` that mean "you cannot send
    /// here now" (not selection, search or the key notice, which are only a moment).
    /// `ChannelFollowerBar` is where the composer goes (the same test `bottomBarContent` makes).
    private var channelFollowerBarShown: Bool {
        guard let conv = conversation, conv.isChannel, !conv.users.contains(me), !groupModHidesChat else { return false }
        return !preview && guest == nil && !selecting && !searchActive
    }

    private var sendingClosed: Bool {
        notAMember || groupModBlocked || cannotSendAnnouncement || iAmMuted || repo.iBlocked
            || requestStance == .incoming || (requestStance == .awaitingReply && !keyAccepted)
            || (cannotMessageThem && !keyAccepted) || otherAccountDeleted
    }

    /// A stand-in bar's `composerLift`: from the SAFE-AREA LINE to its top, which is what the composer
    /// reports and what the arrow and the pills add their gap to (owner 2026-10-29, "the arrow
    /// position is wrong" over "You're following this channel": measured from the screen's bottom it
    /// counted the home-indicator band too, and the arrow floated that much higher).
    static func barLift(top: CGFloat) -> CGFloat? {
        let h = UIScreen.main.bounds.height
        guard top > 0, top < h else { return nil }
        let safe = (UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first { $0.isKeyWindow })?.safeAreaInsets.bottom ?? 0
        return max(0, h - safe - top)
    }

    @ViewBuilder private var bottomBarContent: some View {
        Group {
            if preview {
                // The reference's preview has no bottom bar at all.
                EmptyView()
            } else if let guest {
                // owner 2026-10-21: a public group seen from outside, Join where the composer goes.
                PublicJoinBar(guest: guest).transition(.opacity)
                    // No composer reports a lift here, so the floating arrow sat where a composer
                    // would be, far above the Join bar (owner 2026-10-23). The bar's own top is it.
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
                        if let lift = Self.barLift(top: top) { composerLift.set(lift) }
                    }
            } else if selecting {
                selectionActionBar.transition(.move(edge: .bottom).combined(with: .opacity))
            } else if searchActive {
                searchNavBar.transition(.opacity)
            } else if let conv = conversation, conv.isChannel, !conv.users.contains(me), !groupModHidesChat,
                      ChannelFollows.shared.follows(conv.id) {
                // ⛔ A FOLLOWER GETS MUTE HERE (owner 2026-10-31, from the reference app: Join turns
                // into Mute / Unmute). Replaces the empty bottom of 2026-10-29; the same bar as Follow,
                // so the tap morphs one into the other.
                ChannelFollowerBar(conv: conv).transition(.opacity)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
                        if let lift = Self.barLift(top: top) { composerLift.set(lift) }
                    }
            } else if let conv = conversation, conv.isChannel, !conv.users.contains(me), !groupModHidesChat {
                // Not following: Follow where the composer goes (`ChannelFollowerBar`).
                ChannelFollowerBar(conv: conv).transition(.opacity)
                    .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { top in
                        if let lift = Self.barLift(top: top) { composerLift.set(lift) }
                    }
            } else if conversation == nil, ChannelFollows.shared.follows(cid) {
                // A channel I follow whose doc has not loaded yet (owner 2026-10-29: a follower
                // got the composer in that gap, typed, and the post was refused). Nothing until it
                // loads; a follower never gets a composer.
                Color.clear.frame(height: 0)
            } else if notAMember {
                // A public group I left can be joined again from here (owner 2026-10-25).
                if conversation?.isPublic == true, !(conversation?.bannedUids.contains(me) ?? false) {
                    RejoinGroupBar(cid: cid).transition(.opacity)
                } else {
                    removedBar.transition(.opacity.combined(with: .move(edge: .bottom)))
                }
            } else if groupModHidesChat {
                EmptyView()   // nothing to write into: the reason is in the middle of the chat
            } else if groupModBlocked {
                groupModBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if cannotSendAnnouncement {
                announcementBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if iAmMuted {
                restrictedBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if repo.iBlocked {
                blockedBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if otherAccountDeleted {
                // 2026-09-24 decision D15: nobody left to receive, so no composer.
                deletedAccountBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if requestStance == .incoming {
                requestBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if requestStance == .awaitingReply && !keyAccepted {
                awaitingReplyBar.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else if cannotMessageThem && !keyAccepted {
                if otherKeyResolved || !MsgPolicy.shared.chatKeyVisible {
                    cannotMessageBar.transition(.opacity.combined(with: .move(edge: .bottom)))
                } else {
                    EmptyView()
                }
            } else if newPersonUnanswered {
                newPersonComposer.transition(.opacity.combined(with: .move(edge: .bottom)))
            } else {
                composerArea.transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(.easeInOut(duration: 0.25), value: repo.iBlocked)
        .animation(.easeInOut(duration: 0.25), value: newPersonUnanswered)
        // Leaving, being muted, announcement mode or a moderation hold swap the bar too; without
        // these it jumped in with no motion (owner 2026-10-20, after Leave Group).
        .animation(.easeInOut(duration: 0.25), value: notAMember)
        .animation(.easeInOut(duration: 0.25), value: iAmMuted)
        .animation(.easeInOut(duration: 0.25), value: cannotSendAnnouncement)
        .animation(.easeInOut(duration: 0.25), value: groupModBlocked)
    }

    // Split into several layers so each modifier chain stays under the type-checker limit.
    private var threadCovers: some View {
        threadScroll
        // Avatar + name installed as the native UINavigationItem.titleView (left-aligned after the back
        // button, slides with the native swipe-back). ChatNavigationItem clears the bar appearance overrides,
        // so there's no border — same native bar as the Chats list. RESTORED build-341 header on explicit
        // repeated user request ("completely go back build 341"). Known risk: setting titleView directly
        // fights SwiftUI's NavigationStack reconciler and can spin a CPU redisplay loop (0x8BADF00D hang);
        // the coalesced async re-assert in ChatNavigationItem is the mitigation.
        // ⛔ THE HEADER IS A UIKIT VIEW NOW, FED A MODEL — owner, 2026-08-25, "match [the reference]
        // 100%". The SwiftUI `headerLabel` that used to be hosted here is gone; `ChatHeaderView`
        // draws avatar, name, icons and subtitle with the reference app's own metrics. Selection mode
        // hides it the same way as before: `isActive` hands the title area to the `.principal` item.
        .background(ChatNavigationItem(model: headerModel, bar: navigationBar, onTap: {
            // A guest opens the group's public page (owner 2026-10-23, the reference app's way),
            // not the members' one (see the destination below).
            // Close the keyboard before pushing the profile, else it stays up behind the pushed screen
            // and is still there when you swipe back (the reported bug).
            // owner 2026-10-27: a group Fariin suspended or disabled opens nothing from its header.
            if conversation?.fariinLocked == true { return }
            inputFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            showContactInfo = true
        }, onPullDown: sheetPullDown))
        .toolbar(.hidden, for: .tabBar)
        .background(TabBarReturnsWithPop())   // back with the slide, not after it (owner 2026-11-12)
        // ⛔ THE CHAT NAMES ITS OWN BAR SCHEME — owner, 2026-09-29, phone switched to dark with a
        // chat open: Back and the call capsule stayed light-mode glass until the chat was reopened.
        // The bar's scheme came from the chat LIST under this page (`MainShell`, path.count <= 1),
        // and a page that is not on top does not re-send its toolbar preference when the
        // environment changes. This page is on top, so its own `scheme` redraws in the same pass as
        // the switch. Same value the list hands down, so nothing flips during a Back swipe.
        .toolbarColorScheme(scheme, for: .navigationBar)
        // And back from dark to light, which iOS 26 does not re-apply (owner 2026-10-17).
        .background(NavBarStyleSync().frame(width: 0, height: 0))
        // ⛔ NO BAR BACKGROUND IS DECLARED HERE ANY MORE — owner, 2026-09-24, screenshot of the chat
        // header: a full-width grey-to-purple wash over the wallpaper with a hard bottom edge. That
        // wash was `.toolbarBackground(.visible, for: .navigationBar)` on this line (added
        // 2026-09-23) together with the material `ChatNavigationItem` set on all three per-item
        // appearances (since 2026-09-16). Between them they told UIKit to draw the old opaque
        // material bar on every frame, which is not what the reference app shows.
        //
        // The reference app sets NOTHING at bar level on iOS 26: no appearance objects, no
        // background, no shadow, no tint. The system draws the bare glass bar and its soft
        // scroll-edge effect over the live list, and the app installs only the title view and the
        // two call items. This screen now does the same; `ChatNavigationItem` leaves the per-item
        // appearances nil on iOS 26, so there is nothing to declare here either.
        //
        // ⚠️ WHY THE 2026-09-16 REPORT ("the header opened transparent and snapped to glass late")
        // WILL NOT COME BACK WITH THIS. That report was real, but its cause was never the missing
        // material: the bar had no content scroll view to watch. The message list is a UIKit
        // collection view hosted in a representable, and UIKit's own discovery (first subview of
        // the page is a scroll view) does not see through SwiftUI's hosting view. With nothing to
        // watch, the bar sat in its transparent scroll-edge state and only re-decided later.
        // `MessageListController.registerAsContentScrollView()` now hands the collection view to
        // the bar for the top edge, on itself and on the page directly under the navigation
        // controller (the same shape `ChatListTable` uses), so the bar knows from the first frame
        // whether content sits under it. A chat short enough that nothing reaches the bar stays
        // clear; the reference behaves the same.
        .navigationBarTitleDisplayMode(.inline)
        // ⛔ NO `.toolbar` HERE — owner, 2026-08-25. The bar items are set on the navigationItem from
        // UIKit by `ChatNavigationItem`, the way the reference app sets them; see `navigationBar`.
        //
        // ⛔ BUT THE BACK BUTTON IS ALSO HIDDEN FROM HERE IN SELECTION MODE — owner, 2026-09-27, the
        // chevron ringed beside Delete All: "every time I tap to select, the back button appears for
        // a second, then disappears". SwiftUI writes the navigationItem on each of its updates and
        // puts `hidesBackButton` back to false; the bridge notices and hides it again, but only on
        // the NEXT pass (its re-assert is deferred on purpose, see that file). Every tap in selection
        // mode is a SwiftUI update, so every tap flashed the chevron. With SwiftUI asking for the
        // same thing, its own write already hides it and there is nothing left to flash.
        .navigationBarBackButtonHidden(selecting)
        // Leaving the chat (swipe-back to the list, or any pop) closes the keyboard so it never
        // lingers over the chat list.
        .onAppear { listenLive() }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { now in
            // Only while a live card can still be running here: a quiet chat never rebuilds for it.
            if repo.items.contains(where: { $0.liveCard.map { $0.until > now } ?? false }) { liveNow = now }
        }
        .onDisappear {
            liveListener?.remove(); liveListener = nil
            inputFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            // owner audit 2026-10-06 chat #44: the chat list shows the draft the moment you are back.
            Drafts.shared.flush()
            // ⛔ A LOCKED RECORDING USED TO KEEP RUNNING AFTER YOU WALKED AWAY — mic live, clock
            // running, nothing anywhere on screen saying so. There is no recording twin of the
            // floating playback bar, so leaving the chat left a take with no timer, no stop and no
            // send, running until something else happened to end it.
            //
            // Parked, not cancelled, and that distinction is the whole fix: `parkDraft` writes the
            // audio to Application Support, the chat list row says "Draft: 🎤 0:05", and coming back
            // adopts it into the recorder and lands on the review bar. Nothing lost, nothing running
            // unseen.
            //
            // ⚠️ Backgrounding already did exactly this (see the didEnterBackground handler). Leaving
            // the chat is the same moment for the same reason, and it was simply never wired.
            if recordLocked { parkRecordingDraft() }
        }
        .navigationDestination(isPresented: $showContactInfo) {
            if let guest {
                PublicGroupInfoView(guest: guest)
            } else if isGroup {
                if Flags.groupsEnabled { GroupInfoView(cid: cid, onSearch: { searchFromInfoPage() }) }
            } else {
                // The conversation already carries their tall crop, so the header can draw it on the
                // first frame instead of waiting for a fetch. Absent → falls back to the avatar.
                ContactInfoView(cid: cid, name: title, photoUrl: photoUrl,
                                posterUrl: conversation?.posterUrl(for: me), onSearch: { searchFromInfoPage() })
            }
        }
        .confirmationDialog("\(title) asked you to turn off Restricted chat",
                            isPresented: $showRestrictAnswer, titleVisibility: .visible) {
            Button("Turn Off") { Task { await ChatService.answerUnrestrict(cid, accept: true) } }
            Button("Keep On") { Task { await ChatService.answerUnrestrict(cid, accept: false) } }
            Button("Cancel", role: .cancel) {}
        }
        // The request card's answers, each confirmed first (owner, 2026-10-12, his wording for
        // Accept: "Enable Sharing / Are you sure you want to enable sharing? Cancel / Enable").
        .alert("Enable Sharing", isPresented: $confirmRestrictAccept) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") { Task { await ChatService.answerUnrestrict(cid, accept: true) } }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Are you sure you want to enable sharing? This turns off Restricted Chat.")
        }
        .alert("Keep Restricted Chat", isPresented: $confirmRestrictReject) {
            Button("Cancel", role: .cancel) {}
            Button("Keep On") { Task { await ChatService.answerUnrestrict(cid, accept: false) } }
                .keyboardShortcut(.defaultAction)
        } message: {
            Text("Are you sure you want to keep Restricted Chat on?")
        }
        // My own username or profile card tapped in a message (see `openProfileHandle`).
        .navigationDestination(isPresented: $showMyProfile) {
            GlowProfileView(uid: me,
                            initialName: ProfileStore.shared.me?.name ?? "",
                            initialPhoto: ProfileStore.shared.me?.photoUrl)
        }
        // "Learn more" on the empty-chat notice. The screen already exists and is already reachable
        // from Contact Info; this is a second door onto the same one, not a new screen.
        .navigationDestination(isPresented: $showEncryptionInfo) {
            VerifyEncryptionView(cid: cid, peerName: title, peerUid: otherUid, peerPhotoUrl: photoUrl)
        }
        .alert("Video calls", isPresented: $showVideoSoon) {
            Button("OK", role: .cancel) {}
        } message: { Text("Video calling is coming soon.") }
        .alert("Message not sent", isPresented: Binding(get: { sendError != nil },
                                                        set: { if !$0 { sendError = nil } })) {
            Button("OK", role: .cancel) {
                // 2026-09-24 fix-all #149: what was waiting behind this alert (the approval screen
                // for the items that did attach) opens once it is gone, a beat later so the sheet is
                // not presented in the same pass the alert is dismissed in.
                if let next = afterSendError {
                    afterSendError = nil
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { next() }
                }
            }
        } message: { Text(sendError ?? "") }
        // Hold-to-record with mic permission denied → deep-link to the app's Settings page.
        .alert("Microphone access is off", isPresented: $micDenied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow microphone access in Settings to record voice messages.") }
        .alert("Photos access is off", isPresented: $photosDenied) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow Fariin to add photos in Settings to save this photo.") }
        // ⛔ NO TITLE — owner, 2026-09-26, with the reference app's alert: the one sentence and OK.
        // SwiftUI's `.alert` always draws a title, so this is a UIKit alert with `title: nil`.
        .onChange(of: recordingBlockedByCall) { _, on in
            guard on else { return }
            recordingBlockedByCall = false
            guard let top = WebLink.topViewController() else { return }
            let a = UIAlertController(title: nil, message: "Can't record voice messages during a call.",
                                      preferredStyle: .alert)
            a.addAction(UIAlertAction(title: "OK", style: .cancel))
            top.present(a, animated: true)
        }
        // 2026-09-24 feature-audit: the sendVoice restriction, said before a note is recorded.
        .alert(restrictedNoticeTitle, isPresented: $voiceRestricted) {
            Button("OK", role: .cancel) {}
        } message: { Text(restrictedNoticeText) }   // owner 2026-10-18: voice or media
    }

    // Split into two halves at an erased boundary: this modifier chain (~28 covers/sheets/alerts on one
    // expression) blew the compiler's type-check budget ("unable to type-check in reasonable time",
    // Release build) once the delete-option alerts were added. AnyView between the halves resets the
    // opaque-type complexity — behavior unchanged.
    private var threadPickers: some View {
        AnyView(threadPickersD)
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { data in if let ui = UIImage(data: data) { editImage = EditImageWrap(image: ui) } }
                .ignoresSafeArea()
        }
        .fullScreenCover(item: $editImage) { wrap in
            ChatImageEditor(source: wrap.image) { data, caption, hd, viewOnce in
                // Caption travels INSIDE the image message (one bubble).
                Task { await sendPhoto(data, viewOnce: viewOnce, caption: caption, quality: PhotoQuality(hd: hd)) }
            }
        }
        .fullScreenCover(item: $mediaToApprove) { wrap in
            // Mixed approval pager (images + videos, per-item edit, one caption, one send). EVERYTHING
            // selected — photos AND videos, in order — is delivered as ONE album message group,
            // with one caption. A single lone image/video keeps its dedicated fast path.
            MediaApprovalView(items: wrap.items) { ordered, caption, hd in
                Task { await sendMixedGroup(ordered, caption: caption, hd: hd) }
            }
        }
        // ALL-video multi from the main picker → the multi-video editor (single-editor page + rail).
        .fullScreenCover(item: $multiVideoApprove) { wrap in
            VideoApprovalView(clips: wrap.clips, onSendMulti: { urls, caption, hd in
                Task {
                    var cap = caption
                    for u in urls { await sendVideo(from: u, caption: cap, hd: hd); cap = "" }
                }
            })
        }
    }

    // First half of the picker chain (story/image/video viewers, camera source, etc.).
    private var threadPickersA: some View {
        // Split point (see `SplitBody`): the covers and the navigation bar are built in their own update.
        SplitBody { threadCovers }
        // (No story cover here any more: a reply quote opens through `StoryDoor`, on the app's own
        // presentation, so the scroll-down close is the same gesture here as everywhere else. It was
        // the last of the six doors still running Apple's zoom.)
        .alert("Status no longer available", isPresented: $statusUnavailable) {
            Button("OK", role: .cancel) {}
        } message: { Text("This status has expired.") }
        .fullScreenCover(item: $viewerImage, onDismiss: {
            // A view-once photo is consumed the moment the viewer closes: bubble flips to "Viewed".
            if let m = pendingViewOnceConsume, m.type == "image", !ViewedOnce.wasShown(m.id) {
                // Closed before the picture ever appeared: nothing was seen, so nothing is spent.
                ViewedOnce.unmark(m.id)
                pendingViewOnceConsume = nil
                viewedOnceTick += 1
            } else if let m = pendingViewOnceConsume {
                ViewedOnce.mark(m.id)
                // 2026-09-24 decision D12: view-once photos are burned on the server like voice.
                // Same fire-and-forget shape as OneTimeVoicePage's consumeOnceVoice call; the
                // function refuses groups and anything not a view-once image from someone else.
                // Voice is left out here because its page already makes its own call.
                // The viewer already burned it when the picture loaded; this is the second,
                // harmless call for a viewer that closed before its load finished.
                if m.type == "image" { ViewedOnce.burnImage(cid: cid, messageId: m.id) }
                pendingViewOnceConsume = nil
                viewedOnceTick += 1
            }
        }) { msg in
            // CLOSE = only the PHOTO follows the finger and the black backdrop fades (system photo
            // viewer), NOT the whole page. The native .zoom transition's own drag moved the WHOLE card
            // (and .interactiveDismissDisabled did NOT suppress it), so it's removed — the in-viewer
            // image-only pan (suppressDismissPan: false) owns the drag-down close, like the album viewer.
            Group {
                if msg.viewOnce, msg.isAudio {
                    // ONE-TIME VOICE opens as a PAGE — his order, the reference's model, and the
                    // exact shape of the view-once photo below: replay freely while the page is
                    // up, and closing it is what spends the listen (the same onDismiss mark).
                    OneTimeVoicePage(message: msg, cid: cid, dark: dark)
                        .onAppear { if msg.authorId != me { pendingViewOnceConsume = msg } }
                } else if msg.viewOnce {
                    // View-once opens ALONE, on its own page (owner 2026-11-07): no gallery, no drag
                    // close, no menu; X only, zoom allowed, the photo inside the capture shield.
                    ViewOncePhotoPage(message: msg, cid: cid)
                        .onAppear { if msg.authorId != me { pendingViewOnceConsume = msg } }
                } else {
                    // A SINGLE PHOTO OPENS ALONE (user spec 2026-07-29: "when i send only one image then
                    // i click i see multi image… bottom thumbnails is only group images, not single
                    // image"). This used to hand the viewer EVERY photo in the conversation so you could
                    // page between unrelated messages, which meant one photo arrived with a filmstrip of
                    // other people's pictures under it and swiped away to them. Albums still open as a
                    // group — that gallery comes from the album's own items, further down.
                    ImageViewerView(message: msg, cid: cid,
                                    onSendEdited: { data, caption, viewOnce in
                                        Task { await sendPhoto(data, viewOnce: viewOnce, caption: caption) }
                                    },
                                    onDeleteForMe: { m in deleteForMe(m) },
                                    onDeleteForEveryone: { m in deleteForEveryoneFromViewer(m) },
                                    clipProvider: { MediaOpenRects.clipRect })
                }
            }
            // The keyboard never lays this page out: if the keys are still leaving as it lands, the
            // bottom bar must not ride them down (build 1150, the jump after the open).
            .ignoresSafeArea(.keyboard)
            // No transition modifier: MediaOpen flies the media BEFORE this cover presents, and
            // MediaDismissHost owns the drag-down close. The disabled ConditionalZoomTransition that
            // used to sit here was the last trace of the system zoom for chat media.
        }
        .photosPicker(isPresented: $showLibrary, selection: $photoItems, maxSelectionCount: Limits.mediaPerMessage, matching: .any(of: [.images, .videos]))
    }

    // Third slice of the picker chain (album/video viewers onward), joined to threadPickersA via an
    // erased boundary so neither half exceeds the type-check budget.
    private var threadPickersB: some View {
        AnyView(threadPickersA)
        // Album gallery: swipe between all the album's photos, starting on the tapped one. SAME native
        // zoom hero as single photos (user spec): each album CELL is a matchedTransitionSource with the
        // synthetic per-item id, so the viewer grows out of the tapped tile and the button-close shrinks
        // back into it. The drag-down close stays media-only via MediaDismissHost.
        // The album list. Its viewers are presented from INSIDE it, so closing a photo returns to the
        // group instead of dropping you back out to the chat (explicit user requirement).
        //
        // A SHEET, not a fullScreenCover, so you can leave it by SWIPING DOWN with your thumb (user
        // request). That interactive dismissal is native: it follows the finger, springs back if you
        // change your mind, and knows to only start when the list is scrolled to the top - none of
        // which a hand-rolled drag would get right.
        .sheet(item: $albumScreen) { m in
            AlbumScreenView(message: m, cid: cid,
                            senderName: m.authorId == me ? "You" : personName(m.authorId),
                            onSave: { img in Task { await saveImageToPhotos(img) } })
        }
        .fullScreenCover(item: $albumViewer) { wrap in
            ImageViewerView(message: wrap.gallery.first { $0.id == wrap.startId } ?? wrap.gallery[0],
                            in: wrap.gallery, cid: cid,
                            onSendEdited: { data, caption, viewOnce in
                                Task { await sendPhoto(data, viewOnce: viewOnce, caption: caption) }
                            },
                            onDeleteForMe: { m in deleteForMe(m) },
                            clipProvider: { MediaOpenRects.clipRect })
            .ignoresSafeArea(.keyboard)   // as the single-photo cover: the keys never lay it out
            // NO `.navigationTransition(.zoom)` here any more. The album viewer was the last place the
            // SYSTEM zoom transition still ran for chat media, and it is a third pipeline: it scales the
            // entire presented cover — backdrop, header, thumb strip, toolbar — out of the tapped tile,
            // while single photos and videos fly only the media through MediaOpen. Now that album
            // tiles fly too, leaving this on would run both animations over each other.
        }
        .sheet(item: $stickerSheet) { item in
            StickerInfoSheet(sticker: item.sticker, message: item.message, cid: cid) { picked in
                StickerSend.send(picked, cid: cid, replyTo: nil)
            }
        }
        .fullScreenCover(item: $viewerVideo) { msg in
            VideoPlayerScreen(message: msg, cid: cid,
                              clipProvider: { MediaOpenRects.clipRect },
                              onDeleteForMe: { m in deleteForMe(m) })   // 2026-09-24 decision D16
                .ignoresSafeArea(.keyboard)   // as the photo covers: the keys never lay it out
                // No transition modifier: the poster flies via MediaOpen before this presents,
                // exactly like photos. One pipeline, both directions.
        }
        // Picked video → approval page (caption) before sending, like the image editor (not auto-send).
        .fullScreenCover(item: $videoToApprove) { wrap in
            VideoApprovalView(url: wrap.url) { finalURL, caption, hd in
                Task { await sendVideo(from: finalURL, caption: caption, hd: hd) }
            }
        }
        // `attachShowAlbums` and `attachInAlbum` are reset with the rest: the sheet reopens on the
        // photo grid, never on the album list or inside the album you happened to leave it in.
        // ⛔ OUR OWN CONTAINER — owner, 2026-09-28, build 789: "+ sometimes does not open, sometimes
        // does not close, lags after many times; copy the reference app". `AttachSheetController`
        // grows out of the "+" and shrinks back into it on the reference app's own springs, owns
        // its 62%/full drag, and a tap mid-animation reverses it. Why `.sheet` + zoom had to go is
        // at the top of that file. The solid system background and the 62% rest are unchanged.
        // The panel covers (editor after Send etc.) are cleared here too: the container takes them
        // down with it, and a stale item would re-present on the next open.
        .attachSheet(isPresented: $showAttachPanel, expandTick: attachExpandTick,
                     onExpanded: { attachSheetFull = $0 },
                     onDismiss: {
            recentsHasSelection = false; attachShowAlbums = false; attachInAlbum = false
            attachLocation = false; attachGif = false; attachFiles = false
            attachSheetFull = false; attachGridScrolled = false
            panelEditImage = nil; panelVideoApprove = nil; panelMediaApprove = nil; panelMultiVideo = nil
            if let next = attachAfterClose { attachAfterClose = nil; next() }
            // Nothing took the words (the sheet was just closed): they stop waiting, unless a tile
            // of the sheet has opened an editor after it, which is still using them.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                if editImage == nil && mediaToApprove == nil && videoToApprove == nil { AttachDraftCaption.text = "" }
            }
        }) {
            attachPanel
                // (History, the `.sheet` era.) NO ZOOM TRANSITION, AND THAT IS NOW TWICE. Built again on his word 2026-08-24
                // and pulled the same day on his verdict: it "caused the bugs" in that build. The
                // note below is from the FIRST removal, July, and it named the reason both times —
                // the morph fights the detent snap, and the detents are the part he will not give
                // up. A third attempt needs a different shape entirely (a custom container that owns
                // its own drag, which is what the reference app actually does), not this two-line one.
                //
                // THE REFERENCE APP MODEL (user request 2026-07-14, replacing the brief zoom-from-+ experiment):
                // the reference app's attachment menu is a spring bottom sheet — it slides up from the bottom
                // edge with a quick spring, drags between part/full height, and a downward drag or flick
                // dismisses it. That is EXACTLY the native sheet-with-detents behavior, so the system
                // presentation owns it: no transition override. (The zoom morph fought the detent snap.)
        }
        .sheet(item: $comingSoon) { c in comingSoonSheet(c).presentationDetents([.fraction(0.6)]) }
        // Somebody else's Chat PIN. On success the server has already marked this conversation
        // accepted; the snapshot lands, `requestStance` reads `.open`, and the composer takes the
        // bar on its own. Nothing to do here but close.
        .sheet(isPresented: $showPinEntry) {
            // ⛔ SUCCESS SAYS SO — audit U4. This was `{ _ in }` on the reasoning that the snapshot
            // would arrive and unlock the composer by itself. It does, when the network is quick;
            // on a slow or dropped connection the sheet simply closed onto the same locked bar, and
            // a correct key that appears to do nothing is indistinguishable from a wrong one.
            //
            // The banner is the acknowledgement, and it is deliberately not an optimistic unlock:
            // the composer's gate is the conversation's own `accepted`, and faking that locally
            // would let somebody type into a chat the rules have not opened yet.
            // ⛔ NO "ACCEPTED" BANNER — owner, 2026-10-04. The composer opens and takes the keyboard
            // as the sheet closes; `keyAccepted` stays up, the snapshot catches up behind it.
            ChatPinEntrySheet(uid: otherUid, name: title) { _ in
                keyAccepted = true
                Task {
                    try? await Task.sleep(nanoseconds: 450_000_000)   // the sheet's own exit
                    inputFocused = true
                }
            }
        }
        // The question itself — the reference's "Not Now / Use" pair, the same shape the profile
        // asks with. Not Now closes it and the request simply waits.
        .darkAlert("Know \(title)’s Chat Key?",
                   message: "Your message request is sent. If you know their Chat Key, you can message them now instead of waiting.",
                   isPresented: $showKeyAsk,
                   actions: [
                    .cancel("Not Now"),
                    // ⛔ THE NEXT RUNLOOP TURN — audit U2. `darkAlert` lowers `isPresented` and runs
                    // the action in the same turn, and a sheet asked for while an alert is still
                    // dismissing is silently dropped by UIKit. The tap then did nothing at all,
                    // which on the one affordance that opens this feature reads as it being broken.
                    .plain("Use Chat Key") { DispatchQueue.main.async { showPinEntry = true } },
                   ])
        // Call-back confirm: tapping a call-history row asks first (never dials on a stray tap).
        .alert(pendingCallBack == .video ? "Video call" : "Voice call",
               isPresented: Binding(get: { pendingCallBack != nil }, set: { if !$0 { pendingCallBack = nil } }),
               presenting: pendingCallBack) { kind in
            Button("Cancel", role: .cancel) { }
            Button("Call") {
                CallService.shared.startCall(to: otherUid, name: title, photo: photoUrl, video: kind == .video)
            }
        } message: { kind in
            Text("\(kind == .video ? "Video call" : "Call") \(title)?")
        }
        // ⚠️ THE REFUSAL HAS TO BE SHOWN WHERE THE CALL WAS ATTEMPTED.
        //
        // His report: tapping call on somebody who restricts calls does NOTHING, and then the
        // "Can't Call" alert turns up on the chat LIST after he swipes back. That is exactly what
        // it was: the alert was declared only on ChatsView, and a SwiftUI alert cannot present from
        // a view that is not on screen. The state was set the instant he tapped, and the alert
        // waited for its view to come back.
        //
        // The same state, bound again here, so whichever screen is in front says it. The two can
        // never disagree because there is only one `restrictedCallee` and dismissing either clears
        // it — and a screen that is not on top has nothing to present anyway.
        .alert("Can't Call",
               isPresented: Binding(get: { CallService.shared.restrictedCallee != nil },
                                    set: { if !$0 { CallService.shared.restrictedCallee = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This person restricts who can call them.")
        }
    }

    // Fourth slice of the picker chain (location onward), joined via an erased boundary.
    private var threadPickersC: some View {
        AnyView(threadPickersB)
        // "Select Location" map (user design): permission → GPS/pan/search → Send Location outputs the
        // coordinates, delivered as an encrypted location-card message.
        .sheet(isPresented: $showLocationShare) {
            LocationPickerSheet { lat, lon, label in
                // ⛔ AND THE CHAT GOES TO IT — owner, 2026-08-24: "when I send a message the chat
                // scrolls up, but when I send a location it does nothing".
                //
                // ⚠️ THE GLIDE IS TRIGGERED BY THE OPTIMISTIC ROW, NOT BY THE SEND. `refreshItems`
                // watches for a fresh item of mine with `sendState != nil` — that is the local
                // insert a normal send makes before the server hears anything, and it is what tells
                // the list to travel. This path called `sendText` straight through, so nothing
                // appeared until the server echo came back, by which time the batch held only rows
                // with `sendState == nil` and the test could never pass.
                //
                // Asking for the bottom directly is the smaller fix than inventing an optimistic
                // location row: the marker is one short string, so the echo lands almost at once,
                // and this is the same wire the down-arrow uses.
                sendLocationShare(lat: lat, lon: lon, label: label)
            }
        }
        // DELETED HERE: the Share Contact picker sheet, with the attach tile that opened it. Contact
        // cards already SENT still render — Message.contactMarkerText and the card bubble are
        // untouched, so nobody's history changes.
        // New-poll composer (groups): sends the poll as an encrypted "fariin-poll:" marker message.
        // ⛔ SENT ONCE THE SHEET IS GONE — owner 2026-10-21: "after sending a poll an empty gap shows
        // under it for a few seconds, then it snaps". The list hears EVERY keyboard in the app, the
        // sheet's included (NativeMessageList `rideKeyboard`), so while the poll form was typed into,
        // the chat behind it sat raised by the keyboard's height. Sending from inside the sheet landed
        // the poll and started the glide to the newest row against that raised bottom; the keys then
        // went down with the sheet mid-glide, and the list only caught up at a later settle. Sending
        // in `onDismiss` lands the row after the keys are down, at the real bottom.
        .sheet(isPresented: $showPollComposer, onDismiss: {
            guard let marker = pollAwaitingDismiss else { return }
            pollAwaitingDismiss = nil
            sendMarker(marker)   // 2026-09-24 decision D-composer-1: same pipeline as text
        }) {
            PollComposerSheet(cid: cid, group: isGroup ? groupMembers : nil) { marker in
                showAttachPanel = false
                pollAwaitingDismiss = marker
            }
        }
        // One picker, one presentation: its own full page, which is what it was before tonight and
        // what he asked to have back. Both doors — the composer's button and the attach panel's GIF
        // tile — hand the pick to `sendGif`.
        .sheet(isPresented: $showGifPicker, onDismiss: { gifPickerSearching = false }) {
            // ⛔ THE PHONE'S SCHEME, NOT THE CHAT'S — owner, 2026-09-02: "the GIF bar is always
            // using dark mode, make it both".
            //
            // ⚠️ IT WAS INHERITING THE WALLPAPER RULE. This screen pins `\.colorScheme` to `.dark`
            // whenever the chat has a wallpaper — his own standing rule, because light chrome on a
            // lit photograph washes out — and a sheet inherits the environment of the view that
            // presented it. So the GIF picker, which has no wallpaper behind it at all, was drawing
            // its glass bar for a dark room while its own page stayed light. That is the grey strip
            // on white he photographed.
            //
            // `scheme` is the device's own value, read before this screen overrides it, so the sheet
            // simply gets what the phone is set to.
            // ⛔ THE NEW DESIGN FROM THE FIELD TOO — owner 2026-10-15: "when I tap the GIF icon in the
            // input, also use my new design". Same page the attach sheet opens (X, Choose GIF,
            // search, glass mood bar); the X closes. No edge-swipe back: there is no attach sheet
            // behind this one to go back to.
            GifPickerView(onPick: { gif in
                              sendGif(gif)
                              showGifPicker = false
                          },
                          embedded: true,
                          onBack: { showGifPicker = false },
                          startSearching: gifPickerSearching)
                .presentationDragIndicator(.visible)
                .environment(\.colorScheme, scheme)
        }
        .sheet(isPresented: $attachLocation, onDismiss: reopenAttachIfAsked) {
            LocationPickerSheet(onSend: { lat, lon, label in
                                    sendLocationShare(lat: lat, lon: lon, label: label)
                                    attachLocation = false
                                },
                                onShareLive: {
                                    attachLocation = false
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showLiveShare = true }
                                },
                                embedded: true,
                                onBack: { attachLocation = false })   // the X just closes (owner)
                .modifier(EdgeSwipeBack { attachReopen = true; attachLocation = false })
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showLiveShare) {
            LiveShareSheet { minutes, note, here in startLiveShare(minutes: minutes, note: note, here: here) }
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog("Live location", isPresented: $liveOwnAsk, titleVisibility: .hidden) {
            Button("Stop", role: .destructive) { LiveLocationSharer.shared.stop(cid: cid) }
            Button("Open Live Map") { liveMapOpen = true }
            Button("Cancel", role: .cancel) {}
        }
        .fullScreenCover(isPresented: $liveMapOpen) {
            LiveMapPage(cid: cid, me: me, title: "Live Location", name: { personName($0) },
                        photo: { $0 == me ? ProfileStore.shared.me?.photoUrl : conversation?.photos[$0] },
                        onShareMine: {
                            liveMapOpen = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { showLiveShare = true }
                        })
        }
        .sheet(isPresented: $attachGif, onDismiss: reopenAttachIfAsked) {
            GifPickerView(onPick: { gif in
                              sendGif(gif)
                              attachGif = false
                          },
                          embedded: true,
                          onBack: { attachGif = false })   // the X just closes (owner)
                .modifier(EdgeSwipeBack { attachReopen = true; attachGif = false })
                .presentationDragIndicator(.visible)
                .environment(\.colorScheme, scheme)
        }
        .sheet(isPresented: $attachFiles, onDismiss: reopenAttachIfAsked) {
            AttachFilesPage(onBack: { attachFiles = false },   // the X just closes (owner)
                            onSendRecent: { url in
                                Task { await sendDocument(url) }
                                attachFiles = false
                            },
                            onImported: { result in
                                guard case .success = result else { return }
                                handlePickedFile(result)
                                attachFiles = false
                            },
                            onPickedPhotos: { assets in
                                attachFiles = false
                                sendPhotosAsFiles(assets)
                            })
                .modifier(EdgeSwipeBack { attachReopen = true; attachFiles = false })
                .presentationDragIndicator(.visible)
        }
        .fileImporter(isPresented: $showFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: false) { result in
            handlePickedFile(result)
        }
        // Full SHEET page (user spec): rounded top + grabber + a real close button. The old
        // .ignoresSafeArea stretched the preview edge-to-edge, hiding the grabber and any Done chrome —
        // and since file content scrolls, swipe-down scrolled the text instead of dismissing ("can't
        // close it"). PDFs get the same sheet look instead of a bare full page.
        .sheet(item: $filePreview) { FilePreviewSheet(url: $0.url, canShare: savingAllowed) }
    }

    // Fifth slice of the picker chain (link/not-found/pdf/reaction/forward/group/info), erased boundary.
    private var threadPickersD: some View {
        // Split point (see `SplitBody`): pickers C, B and A are built in their own update.
        AnyView(SplitBody { threadPickersC })
        // ONE link-confirm + one not-found alert for the whole conversation (hoisted out of every bubble:
        // ~40 live cells each carried their own presentation machinery, anchored inside recyclable cells).
        .confirmationDialog("Open link?",
                            isPresented: Binding(get: { tappedLink != nil },
                                                 set: { if !$0 { tappedLink = nil } }),
                            titleVisibility: .visible, presenting: tappedLink) { url in
            // The confirm stays — a link somebody else typed still gets a second look before it
            // opens. What changes is where it lands: a sheet over the chat, not Safari.
            Button("Open") { WebLink.open(url) }
            Button("Cancel", role: .cancel) {}
        } message: { url in Text(url.absoluteString) }
        // 2026-09-24 decision D14: a failed message offers Resend and Delete, one dialog for the
        // whole conversation like the link confirm above. Delete goes through deleteForMe, which
        // for an unsent message drops its queue entry, any upload in flight, and the bubble. The
        // message line: a server refusal (SendQueue.isRefused) first, else "no connection".
        .confirmationDialog("Message not sent",
                            isPresented: Binding(get: { failedActionTarget != nil },
                                                 set: { if !$0 { failedActionTarget = nil } }),
                            titleVisibility: .visible, presenting: failedActionTarget) { m in
            Button("Resend") { resend(m) }
            Button("Delete", role: .destructive) { deleteForMe(m) }
            Button("Cancel", role: .cancel) {}
        } message: { m in
            // 2026-09-24 feature-audit: a send the server refused says why, ahead of the network
            // line (it was silent while online). The reason is read from what this screen knows now.
            if SendQueue.isRefused(clientId: m.clientId ?? "") {
                Text(refusedReason(for: m))
            } else if !NetworkState.shared.isOnline {
                Text("No internet connection. Check your connection and try again.")
            }
        }
        .alert("Sorry, this user doesn't seem to exist.", isPresented: $tappedUserNotFound) {
            Button("OK", role: .cancel) {}
        }
        .fullScreenCover(item: $pdfDoc) { PDFViewerSheet(url: $0.url, title: $0.title) }
        // Customize screenshot (owner 2026-11-13): a sheet over the chat; a send reports back here.
        .sheet(item: $screenshotEditor) { ScreenshotEditorView(snapshot: $0, onSent: { showJumpToast($0) }) }
        // A forward staged onto this chat while it is on screen (owner 2026-11-15). Here, in this
        // short chain, not on body's or threadContent's, which are at the type-checker's limit.
        .onReceive(NotificationCenter.default.publisher(for: .forwardStaged)) { _ in takePendingForward() }
    }

    private var threadContent: some View {
        threadPickers
        // the reference app's flow for the bar's "…": the sheet presents OVER the still-open menu blur, and
        // its resolution — pick OR cancel — is what closes the overlay (no overlay = no-op; the
        // old native-menu React… path reaches this same sheet with no overlay up).
        .sheet(item: $morePickerTarget, onDismiss: { CMOverlay.current?.dismiss(animated: true) }) { m in
            EmojiMorePicker { emoji in react(m, emoji) }
        }
        // The report sheet (owner 2026-11-08) for a channel post or a group message.
        .sheet(item: $reportSheet) { ReportSheet(target: $0) }
        .sheet(item: $channelReactTarget, onDismiss: { CMOverlay.current?.dismiss(animated: true) }) { m in
            let live = repo.items.first(where: { $0.id == m.id }) ?? m
            ChannelReactSheet(offered: channelOffered, counts: channelCounts(live), mine: myReaction(live),
                              canReact: canReact(live), allowMore: conversation?.reactMode != "some",
                              onPick: { e in react(live, e) },
                              onMore: { DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { morePickerTarget = live } })
        }
        .sheet(item: $reactorsTarget) { ref in
          if let m = repo.items.first(where: { $0.id == ref.id }) {
            // 2026-09-24 feature-audit: the live row, so a reaction added or taken back while the
            // sheet is open shows (the Edit History sheet below reads it the same way).
            // ⛔ MY OWN ROW SAYS MY NAME — owner, 2026-09-28: "when I react it says You; make it my
            // name". This list only: reply quotes and the rest keep "You" (`personName`).
            ReactorsSheet(reactions: (repo.items.first(where: { $0.id == m.id }) ?? m).reactions,
                          nameFor: { uid in
                              guard uid == me else { return personName(uid) }
                              let mine = ProfileStore.shared.me?.name.trimmingCharacters(in: .whitespaces) ?? ""
                              return mine.isEmpty ? "You" : mine
                          },
                          // The chat's own photo mirror, the one Message Info reads; my profile's
                          // photo when the mirror has none of mine yet.
                          photoFor: { uid in
                              conversation?.photos[uid] ?? (uid == me ? ProfileStore.shared.me?.photoUrl : nil)
                          },
                          me: me,
                          onRemoveMine: {
                              let live = repo.items.first(where: { $0.id == m.id }) ?? m
                              guard live.reactions[me] != nil, !live.deleted else { return }   // taking one back is always allowed
                              sendReaction(messageId: live.id, emoji: nil, toAuthor: live.authorId)
                          })
          }
        }
        // 2026-09-24 feature-audit: a message's earlier versions, in the Reactions sheet's style.
        .sheet(item: $editHistoryTarget) { ref in
            if let m = repo.items.first(where: { $0.id == ref.id }) {
                EditHistorySheet(cid: cid, message: m)
            }
        }
        .sheet(item: $forwardTarget) { m in
            // Quote (owner 2026-11-06) shares this sheet, in its pick-one mode: no new modifier on a
            // chain that is at the type-checker's limit.
            if forwardIsQuote {
                ForwardPicker(pickOne: { dest in startQuote(m, into: dest) })
            } else {
                ForwardPicker(message: m, sourceCid: cid,
                              onQueued: { showJumpToast($0) },
                              onFailed: { showJumpToast("Couldn't forward some messages. Check your connection and try again.") })
            }
        }
        .sheet(isPresented: $showGroupAdd) {
            AddMembersSheet(cid: cid, existing: Set(groupMembers))
        }
        .sheet(item: $infoTarget) { ref in
            if let m = repo.items.first(where: { $0.id == ref.id }) {
                MessageInfoView(message: m, members: groupMembers.filter { $0 != me },
                                lastRead: repo.memberLastRead,
                                nameFor: { personName($0) }, photoFor: { conversation?.photos[$0] })
            }
        }
        .sheet(isPresented: Binding(get: { bulkForward != nil }, set: { if !$0 { bulkForward = nil } })) {
            if let msgs = bulkForward {
                // The app's own Share with sheet (owner 2026-10-21), forwarding the selection.
                SendContactSheet(contactText: "", forwardMessages: msgs, sourceCid: cid,
                                 onSent: { exitSelection(); showJumpToast($0) })
            }
        }
        .sheet(item: $sharePost) { m in postShareSheet(m) }
        .sheet(isPresented: $showPinnedSheet) {
            PinnedMessagesSheet(
                // items, not messages — same hidden-filter reason as the pin bar above, and the same
                // fetched-by-id fallback: this list had the identical hole, so "See All" quietly
                // showed you only the pins that happened to be on screen.
                pinned: visiblePinIds.compactMap { id in
                    repo.items.first { $0.id == id } ?? repo.pinnedPreviews[id]
                }
                .sorted { $0.createdAt < $1.createdAt },
                me: me, cid: cid, title: title,
                nameFor: { personName($0) },
                canUnpin: !isGroup || (conversation?.adminCan(me, .pinMessages) ?? false),
                onUnpin: { id in unpin(id) },
                onTap: { id in
                    showPinnedSheet = false
                    // owner audit 2026-10-06 chat #10 / #75: superseded by a newer jump or the down
                    // arrow, and says so when the message cannot be reached instead of doing nothing.
                    jumpSeq += 1
                    let seq = jumpSeq
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                        Task {
                            await repo.ensureLoaded(id)
                            await MainActor.run {
                                guard seq == jumpSeq else { return }
                                if repo.items.contains(where: { $0.id == id }) { flashAndScroll(id) }
                                else { showJumpToast("That message isn't available") }
                            }
                        }
                    }
                })
        }
        .alert("Delete \(liveSelection.count) \(conversation?.isChannel == true ? "post" : "message")\(liveSelection.count == 1 ? "" : "s")?",
               isPresented: $showBulkDeleteConfirm) {
            // Same options as the single-message delete (user report: bulk delete offered only one
            // option). "Delete for Everyone" shows when the selection contains any of my own messages
            // (it removes mine for everyone and hides the rest locally); "Delete for Me" hides all locally.
            if selectionHasMine {
                Button("Delete for Everyone", role: .destructive) { bulkDelete(everyone: true) }
            }
            if !isGroup {
                Button("Delete for Me", role: .destructive) { bulkDelete(everyone: false) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            // 2026-09-24 feature-audit (delete-message): a MIXED selection says what each button does
            // to which messages. "Delete for Everyone" only reaches the ones I may delete for
            // everyone; the rest are removed from my side, and the dialog said nothing about that.
            let split = selectionDeleteSplit
            if selectionHasMine && split.onlyMe > 0 {
                Text(isGroup
                     ? "Delete for Everyone removes \(split.everyone) of these for everyone. You can't delete the other \(split.onlyMe)."
                     : "Delete for Everyone removes \(split.everyone) of these for everyone. The other \(split.onlyMe) will only be removed from your side.")
            }
        }
        // The header's Delete All. Theirs is a separate sheet with its own body text, because it is a
        // separate and much larger action than deleting a selection — and it offers one destructive
        // choice, not two: clearing the thread is always for you alone.
        .alert("Delete all messages in this chat?", isPresented: $showDeleteAllConfirm) {
            Button("Delete All", role: .destructive) { deleteAllMessages() }
            Button("Cancel", role: .cancel) {}
        } message: {
            // Never "the other person" in a group: that is the sentence someone reads to decide
            // whether this is safe to tap, and in a forty-member group it names somebody who does
            // not exist.
            Text(isGroup
                 ? "Every message here will be removed from your side. Everyone else keeps their copy."
                 : "Every message here will be removed from your side. The other person keeps their copy.")
        }
        // Pinned-message bar: docked at the top via safeAreaInset (the SAME reliable mechanism the search
        // bar uses) so it ALWAYS sits right below the nav bar — never mid-screen. The old approach placed it
        // as an overlay padded by a controller-reported navBarHeight, which repeatedly came back wrong and
        // dropped the bar into the middle of the conversation.
        .safeAreaInset(edge: .top) { topPinArea }
        // In-chat search: a top bar replaces the nav bar; the ↑/↓ nav bar (searchNavBar) replaces the
        // composer above the keyboard.
        .safeAreaInset(edge: .top) { if searchActive { searchBar } }
        // Media auto-download policies: prefetch this chat's videos/voice per setting +
        // network, so tapping them later plays instantly (files skipped over 200 MB).
        //
        // ⚠️ KEYED ON THE MESSAGE COUNT, NOT JUST THE CHAT — this used to be `.task(id: cid)`, which
        // meant it ran ONCE, on open, over whatever happened to be loaded at that second. So the case
        // that matters most was never covered: a note that ARRIVES while you are sitting in the chat.
        // She sends one, you tap it, and it spins, because the only sweep this chat will ever do already
        // happened. Older history you scrolled back to was missed for the same reason.
        //
        // The count also gives the debounce for free. `.task(id:)` cancels and restarts when the id
        // changes, so a burst of five arriving messages does not start five sweeps — the first four are
        // cancelled inside the sleep and one sweep runs 1.2s after the last one lands. The sweep itself
        // is already idempotent: it skips anything cached and anything in flight.
        // The attach grid's recents, warmed before the sheet is ever opened (a no-op once warm;
        // see RecentsCache.prewarm and the same call on the chat list).
        .onAppear { RecentsCache.prewarm() }
        // ⛔ AND ON A VOICE NOTE'S FILE LINK (owner 2026-11-01: a received note always showed loading on
        // play). A note's bubble arrives before its upload ends, so the first look finds no url, and
        // the url lands on the same row: the count never moved, so nothing looked again and the
        // file waited for the tap.
        .task(id: "\(cid)-\(repo.items.count)-\(voiceFilesLanded)") {
            // ⛔ VOICE NOTES DO NOT WAIT FOR THE DEBOUNCE — his report, 2026-08-27, and the reference
            // app's own trigger: their file node calls `fetch(false)` as the bubble lays out, with no
            // delay and no viewport test. A note arriving while he watched used to sit here for 1.2
            // seconds before its download even started, and it cannot play until the bytes are all
            // in, because they do not stream voice either. See `sweepVoiceNotes`.
            //
            // ⚠️ BEFORE THE SLEEP AND BEFORE THE CANCELLATION CHECK, deliberately. This `.task(id:)`
            // restarts on every arrival, so anything after the sleep is skipped for all but the last
            // message of a burst — which is exactly the case where several notes arrive together and
            // all of them should already be downloading.
            // Around the visible rows only (2026-10-23); the list reports them on every settle
            // (`onViewportRows` below), and a note arriving while the reader sits at the newest
            // counts as visible.
            MediaAutoDownloader.sweepVoiceNotes(repo.items, cid: cid) { repo.indexById[$0] }
            await fillGuestNames()   // a public group seen from outside (owner 2026-10-21)
            try? await Task.sleep(nanoseconds: 1_200_000_000)   // let the open settle first
            guard !Task.isCancelled else { return }
            MediaAutoDownloader.sweep(repo.items, cid: cid)
        }
        // LAND ON THE NOTE, not just in its chat. Tapping the floating voice bar used to open the
        // conversation wherever it normally opens, leaving you to hunt for the one bubble that was
        // moving. `initialScrollId` above covers the note already being loaded; this covers the rest by
        // paging back to it, which is the same `ensureLoaded` + `flashAndScroll` pair a tap on a reply
        // quote has always used.
        //
        // ⚠️ CONSUMED IMMEDIATELY, BEFORE THE AWAIT. If it were cleared afterwards, walking into a
        // different chat while this was still paging would let THAT chat pick the id up and go looking
        // for a message that was never in it.
        .task(id: cid) {
            await openPendingReplies()
            guard let target = AppRouter.shared.pendingMessageId else { return }
            AppRouter.shared.pendingMessageId = nil
            // The repository starts loading with the view, so give the first page a moment to land
            // rather than paging backwards from an empty list.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            if !repo.items.contains(where: { $0.id == target }) {
                await repo.ensureLoaded(target)
            }
            // Not in this chat at all, or too far back to reach: leave the chat where it opened rather
            // than scrolling somewhere arbitrary.
            guard repo.items.contains(where: { $0.id == target }) else { return }
            flashAndScroll(target)
        }
        // ⛔ PAGE THE SAVED READING POSITION BACK IN BEFORE THE FIRST REVEAL. The bug is described at
        // `savedRowNeedsPaging`. While this runs the list's first land is held (`holdFirstLand`), so
        // the chat is revealed once, already on the saved row at its saved offset, with nothing seen
        // moving. Bounded both ways: the walk's 12-page cap and a deadline, so a slow line opens at
        // the newest, as before, rather than keeping the chat blank. `defer` drops the hold on EVERY
        // exit, cancellation included: a hold with no release would be a chat that never appears.
        .task(id: cid) {
            defer { savedRowPagingDone = true }
            guard !savedRowPagingDone, savedRowNeedsPaging,
                  let saved = ChatScrollStore.shared.position(for: cid) else { return }
            await repo.ensureLoaded(rowId: saved.rowId, deadline: Date().addingTimeInterval(3))
        }
        // Here, not in `body` (2026-11-06): one more modifier on body's chain made the compiler give
        // up type-checking it ("unable to type-check this expression in reasonable time").
        .onReceive(NotificationCenter.default.publisher(for: .groupCardsChanged)) { _ in groupCardTick += 1 }
        .onReceive(NotificationCenter.default.publisher(for: .openPendingReplies)) { _ in pendingRepliesArrived() }
        .toolbar(searchActive ? .hidden : .automatic, for: .navigationBar)
    }

    var body: some View {
        // READ-RECEIPT LIVE FIX: read otherLastReadMillis DIRECTLY in the body so a live read update re-runs
        // the view. It's otherwise only read inside the rowSignatures helper — and unlike pins/reactions
        // (read directly in the body), that wasn't enough to refresh the tick, so my ✓ stayed single until a
        // full reload. This body-level read makes the tick flip to ✓✓ the moment the other person reads.
        let _ = repo.otherLastReadMillis
        let _ = repo.otherDeliveredMillis   // 2026-09-25: two grey ticks arrive live too
        threadContent
        // ⛔ THE SECOND OF THE THREE DARK-MODE LEVERS — see the long note on `dark`.
        //
        // `dark` answers for everything this view passes a `dark:` argument to. It cannot answer for
        // a CHILD view that reads `\.colorScheme` for itself, and there are many of those: the
        // header, the composer's SwiftUI parts, every `.primary` and `Color(.systemBackground)`
        // below here. Overriding the environment is what reaches them.
        //
        // ⚠️ `\.colorScheme`, NOT `.preferredColorScheme`. The latter sets the WINDOW's style and
        // `KulanApp` already sets one outside `RootView`, where it wins — the same trap that left
        // five dead pins in the auth flow. This is the subtree, which is all that is wanted here.
        // The house pattern: `CallView`, `ContactInfoView` and `StoryEditorView` all pin this way.
        //
        // ⚠️ IT DOES NOT REACH THIS VIEW'S OWN `scheme`. A view cannot read an environment value it
        // sets on its own body, which is exactly why `dark` has to test `chatHasWallpaper` itself
        // rather than trusting this line to cover it.
        // ⛔ LIFTED 2026-09-29 (see `dark`): the phone's own appearance, wallpaper or not.
        .environment(\.colorScheme, scheme)
        // Chat wallpaper picker. ContactInfoView's "Change Wallpaper" pops back to this chat and
        // posts this notification, so the picker opens here (over the live chat, previewing behind).
        // owner 2026-10-18: in a group the picker sets the GROUP's wallpaper for everyone, and only
        // someone who may change group info gets to open it (GroupInfoView hides the menu row too).
        .sheet(isPresented: $showWallpaper) { wallpaperSheet }
        .onReceive(NotificationCenter.default.publisher(for: .openChatWallpaper)) { note in
            guard (note.object as? String) == cid else { return }
            if isGroup, let conv = conversation,
               !(conv.adminCan(me, .changeInfo) || conv.membersCanEditInfo) { return }
            showWallpaper = true
        }
        // "Go to Chat" from the media gallery: pop the profile/gallery push back to this chat, then
        // scroll to + flash the message.
        // Voice-note auto-advance: when a note finishes naturally, chain into the NEXT voice
        // message below it (scroll it into view + play), voicemail-style. Stops at the last one.
        .onReceive(NotificationCenter.default.publisher(for: .voiceNoteFinished)) { note in
            guard let id = note.object as? String,
                  let idx = repo.items.firstIndex(where: { $0.id == id }) else { return }
            // THE VERY NEXT MESSAGE, and only if it is a voice note (his 2026-08-13 screenshot: two
            // notes, a text, a third note — the run ends at the text). `first(where:)` searched PAST
            // whatever sat between them and chained into a note further down the chat, which is not
            // a run, it is a jump. The engine's off-screen chain takes the same rule.
            //
            // Never chain INTO a one-time note either: auto-advance would spend its single listen on
            // somebody who never chose to open it.
            // Notices are stepped over rather than treated as the end of the run — see handOff:
            // nobody sent them, so they are not the gap he means.
            guard let next = repo.items.dropFirst(idx + 1)
                .first(where: { !$0.isSystem && $0.pinNotice == nil }),
                  next.isAudio, !next.viewOnce else { return }
            nativeScrollTarget = next.rowId
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(name: .voiceNotePlay, object: next.id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .goToMessage)) { note in
            guard let p = note.object as? GoToMessage, p.cid == cid else { return }
            // Collapse the whole profile→gallery branch with animations DISABLED. SwiftUI's nested
            // boolean navigation pops one level at a time (gallery→profile→chat), so an animated pop
            // FLASHES the profile. Disabling the animation cuts straight to the conversation — the
            // profile is never rendered. (ContactInfoView clears showAllMedia the same way.)
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { showContactInfo = false }
            // owner audit 2026-10-06 chat #75: a message out of reach (older than the paging limit,
            // or gone) said nothing at all, with the gallery already popped. Same toast as the other
            // jumps. #10: superseded by a newer jump or the down arrow.
            goToMessageJump(p.messageId)
        }
        .sheet(item: repliesBinding, onDismiss: repliesDismissed) { t in
            postThreadSheet(t.id)   // a function: body's chain is at the type-checker's limit
        }
        .sheet(item: $pollResultsFor) { t in
            if let m = repo.items.first(where: { $0.id == t.id }), let poll = m.poll {
                PollResultsSheet(poll: poll, cid: cid, messageId: m.id, closed: m.pollClosed,
                                 isCreator: m.authorId == me,
                                 names: conversation?.names ?? [:], meName: "You")
            } else {
                // Deleted or paged out while open (audit): say so, never a blank sheet.
                ContentUnavailableView("Poll unavailable", systemImage: "chart.bar",
                                       description: Text("This poll is no longer in the chat."))
                    .presentationDetents([.medium])
            }
        }
        .sheet(item: $tappedMember) { m in
            GroupMemberSheet(cid: cid, member: m,
                             iAmAdmin: conversation?.isAdmin(me) ?? false,
                             ownerUid: conversation?.createdBy ?? "",
                             canManageAdmins: conversation?.canManageAdmin(me, m.id) ?? false,
                             canRestrict: conversation?.adminCan(me, .banUsers) ?? false,
                             currentRights: conversation?.adminRights[m.id],
                             grantable: conversation?.adminRightsOf(me).map(\.rawValue) ?? [],
                             mutedUntil: conversation?.restrictedUntil[m.id] ?? 0,
                             role: conversation?.roles[m.id],
                             canEditRole: conversation?.canSetRole(me, m.id) ?? false,
                             onInfo: { uid in
                                 let name = conversation?.names[uid] ?? m.name
                                 // After the card has gone, so the page slides in over the chat.
                                 DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                     memberProfile = GroupInfoView.MemberAction(id: uid, name: name, isAdmin: false)
                                 }
                             },
                             onRemoved: { name in showJumpToast("\(name) was removed from \(title).") },
                             photoHint: conversation?.photos[m.id])
        }
        .navigationDestination(item: $memberProfile) { m in
            ContactInfoView(cid: ChatService.convId(me, m.id), name: m.name,
                            photoUrl: conversation?.photos[m.id], source: .member)
        }
        .fullScreenCover(isPresented: $showGroupCall) { GroupCallView() }
        .task(id: groupCallActive && !notAMember && !preview) { await followGroupCallPeople() }
        // A group I just chose to leave closes this chat too, not only the info page (owner 2026-10-25).
        .onChange(of: LeaveGroupUndo.shared.hiddenIds.contains(cid)) { _, hidden in
            if hidden { dismiss() }
        }
        .modifier(MessageActionDialogs(cid: cid, title: title, me: me,
                                       pendingDelete: $pendingDelete,
                                       onDeleteForMe: { m in deleteForMe(m) },
                                       onMarkDeleted: { m in repo.markDeletedLocally(m.id) },
                                       onRestoreDeleted: { m in repo.restoreAfterFailedDelete(m.id) },
                                       canDeleteForEveryone: { m in canDeleteForEveryone(m) },
                                       // owner 2026-10-18: the admin delete sheet (AdminDeleteSheet).
                                       adminDeleteRequest: $adminDeleteRequest,
                                       adminRequestFor: { ms in adminDeleteRequestFor(ms) },
                                       conversation: conversation,
                                       loadedByAuthor: { ms in loadedDeletable(by: ms.map(\.authorId)) },
                                       onAdminProceed: { o in applyAdminDelete(o) }))
        // ⛔ THIS CHAT'S ROW OF THE LIST, NOT THE WHOLE LIST (perf audit T5). Reading the list here made
        // every change to ANY chat (someone typing elsewhere, a message in another group) re-run this
        // whole screen. A small watcher reads the list instead and calls back only when this chat's
        // own row, its title or its photo changes.
        .background(OneConversationWatch(cid: cid) { v in
            if v.conv != listHead.conv { conversationsChanged(v.conv) }
            if v != listHead { listHead = v }
        })
        // ⛔ ASK FOR THE KEY THE MOMENT THE REQUEST IS SENT — owner, 2026-09-11 ("Everyone: new
        // user → 1 message → Message Request → ask for Chat Key → correct key → main chat"). Once
        // per chat, remembered on this phone; the awaiting-reply bar keeps the button for after.
        //
        // ⚠️ ASKED WHETHER OR NOT THEY HAVE A KEY. His words were "if I have a Chat Key enabled",
        // but who has one is private by his own earlier spec (§34), and the app cannot know without
        // publishing that fact on every profile. One question with a Not Now costs less than that.
        // Owner decision 2026-10-10: ask the server once per chat whether they have a Chat Key (a
        // cached answer paints at once). 1:1 only; a group has no key.
        .task(id: cid) {
            guard !isGroup, !otherUid.isEmpty else { otherKeyKnown = false; otherKeyResolved = true; return }
            if let cached = ChatPin.cachedKeyExists(uid: otherUid) {
                otherKeyKnown = cached
                otherKeyResolved = true
            }
            otherKeyKnown = await ChatPin.keyExists(uid: otherUid) ?? false
            otherKeyResolved = true
        }
        .onChange(of: requestStance) { old, new in
            // ⛔ THE KEYBOARD GOES WITH THE COMPOSER — owner, 2026-09-25: after the first message the
            // box became the "Message request sent" card, but the hidden field kept the keyboard,
            // which then sat over the card. A notice has nothing to type into.
            if new == .awaitingReply || new == .incoming { Self.dismissKeyboard() }
            guard old == .firstMessage, new == .awaitingReply else { return }
            let asked = "chatKeyAsked.\(cid)"
            guard !UserDefaults.standard.bool(forKey: asked) else { return }
            // Owner decision 2026-10-10: only asked when they HAVE a key. Not remembered as asked
            // otherwise, so a key they set later is still offered here.
            guard otherHasKey else { return }
            UserDefaults.standard.set(true, forKey: asked)
            showKeyAsk = true
        }
        // 2026-09-24 decision D-composer-5: sending became impossible mid-recording (blocked,
        // removed, muted, admins-only, account gone): the bar swaps to a notice that has no
        // recording controls, so the mic kept running with nothing on screen to stop it. The note
        // could not be sent here anyway, so it is cancelled and the partial discarded.
        .onChange(of: sendingClosed) { _, closed in
            if closed { Self.dismissKeyboard() }   // the notice replacing the box has no field
            guard closed, recordLocked || holdStarted || reviewingNote || recorder.isRecording || recorder.isStarting else { return }
            cancelRecording()
        }
        // Both retry triggers, as ONE modifier taking two method references — see `RetrySweep`.
        .modifier(RetrySweep(itemCount: repo.items.count,
                             onNetworkBack: signalReturned,
                             onFirstLoad: sweepOnFirstLoad,
                             onClientSwap: firestoreSwapped))
        // Owner, 2026-10-14: arriving from the No answer page's "Record voice message", the recorder
        // starts at once, locked hands-free, the same state a hold dragged up to the lock leaves.
        .task {
            takePendingQuote()   // a function, not inline: body's chain is at the type-checker's limit
            guard !quiet, AppRouter.shared.pendingVoiceNoteCid == cid else { return }
            AppRouter.shared.pendingVoiceNoteCid = nil
            beginHoldRecording()
            if holdStarted { lockRecording() }
        }
        .onAppear {
            cachedConv = openingConversation()
            startOwnGroupDoc()
            noteHistoryStart()
            // A preview owns its repository; a real chat shares the live one (`forChat`), so it
            // counts itself in and out rather than stopping a run another screen may be using.
            repo.moderationLocked = groupModHidesChat
            // ⛔ A GROUP FARIIN SUSPENDED LOADS NOTHING (owner 2026-10-27: "the suspended group opens
            // with lag"). Its page is opaque and says why, yet the open still seeded every cached
            // message, poll cards included, under it: the work behind the lag and behind the build
            // 1036 crash. The `groupModHidesChat` onChange above starts the chat if the hold lifts.
            if !groupModHidesChat {
                // Counted in once per screen (audit L16): a second onAppear without a disappear in
                // between re-attaches instead, or the extra count would keep the listeners running
                // after the chat is left. Same rule as the moderation onChange and `becameMember`.
                if !quiet && !repoOpened { repo.open(); repoOpened = true } else { repo.start() }
            }
            // PAY THE GIF KEY'S ROUND TRIP NOW, quietly, instead of on the first tap of the button.
            // Opening a chat is the moment we learn a GIF might be sent, and it is a moment with
            // nothing else competing for the network. No-op once the key is on the phone, which is
            // now permanent — so in practice this runs once, ever, per install.
            Task { await GiphyService.shared.warmKey() }
            // ONE drain per chat open (audit S5): onAppear also fires returning from an in-chat push,
            // and a re-drive racing the still-in-flight original produced a duplicate server doc and
            // over-counted the recipient's unread badge.
            if !drainGate.done {
                drainGate.done = true
                Task { await drainSendQueue() }          // re-drive any text send lost to an app kill
            }
            // No unconditional recorder.prepare() here: it triggered the mic-permission prompt the
            // moment ANY chat opened. Permission is asked on the first real hold (requestAndStart),
            // and the session re-warms itself after each record (AudioRecorder.reset → prepare).
            //
            // …but when permission is ALREADY GRANTED there is no prompt to fear, and NOT warming
            // was his "sometimes the tap says hold to record, tap again works" bug: the first hold
            // in a fresh chat hit a recorder still assembling itself (async permission callback +
            // session setup on a background queue), so `isRecording` was still false when a real
            // tap's finger lifted, and the tap-to-lock guard read that as nothing recording. The
            // second tap found the recorder the first one's cleanup had warmed. Warm it up front
            // instead — prepare() prompts nothing when permission is granted and no-ops when a
            // recorder already stands.
            if AVAudioApplication.shared.recordPermission == .granted { recorder.prepare() }
            // Call/Siri/alarm mid-record: the recording is PRESERVED (paused, file kept) — flip to the
            // locked bar so the user can send or cancel the partial note (was: recording discarded).
            recorder.onInterrupt = {
                recordDrag = .zero
                holdStarted = false   // recordingHeld is computed (holdStarted && !recordLocked) → goes false
                recordLocked = true
            }
            // TEN MINUTES AND IT STOPS ITSELF. Same landing as an interruption on purpose: the take
            // is not thrown away, it goes to the review bar with everything said so far, so hitting
            // the ceiling is a full stop rather than a loss. See AudioRecorder.maxDuration.
            recorder.onReachedLimit = {
                recordDrag = .zero
                holdStarted = false
                recordLocked = true
                // ⛔ LAND ON THE REVIEW BAR, WHICH IS WHAT THE CAP PROMISES. `maxDuration`'s own note
                // says the ceiling "does NOT throw the take away — it lands it on the review bar with
                // everything said so far".
                //
                // This used to call `pauseForReview()` and discard the result. `beginPreview()` is
                // the only thing that sets `reviewingNote`, the URL and the waveform, so the recorder
                // stopped and the bar carried on rendering as live: a frozen 10:00, a waveform that
                // had stopped moving, no play button and no scrubber. The audio was all there and
                // Send still worked, so nothing was lost — it simply looked like the app had hung at
                // the exact moment it was meant to explain itself.
                beginPreview()
            }
            // A parked note from last time — leaving the chat, or the whole app, mid-recording —
            // is adopted back and the bar lands on the review: listen, continue with the red mic,
            // send or bin. His order, the reference's model: nothing recorded is silently gone.
            if !quiet, !recordLocked, AudioRecorder.hasDraft(cid), recorder.adoptDraft(cid: cid) {
                recordLocked = true
                beginPreview()
            }
            // Restore an unsent draft (local-only). Never clobber text already being typed.
            // SILENTLY (audit M6): the programmatic set used to fire the typing broadcast — opening a
            // chat with a parked draft showed "typing…" to the other person with zero keystrokes.
            if input.isEmpty { setInputSilently(Drafts.shared.text(cid)) }
            // Unread count from the cached conversation. It places the unread-divider marker AND, since
            // the 2026-07-13 landing change, the first open lands on that row (`initialScrollId`).
            unreadOnOpen = cachedConv?.unread(me) ?? 0
            // Gate animated auto-scroll until the push transition + first chunked load settle,
            // so the conversation opens cleanly at the bottom with no jump (defaultScrollAnchor).
            // `settled` gates the message-row slide-in transition. It is flipped true AFTER the reveal
            // (see the didInitialLoad/safety-net handlers), NOT on a fixed timer from here — a timer
            // that expired before a slow chat finished loading let the WHOLE opening batch slide/fade in
            // ("the chat animates open"). Tied to the reveal, the opening batch always just appears.
            settled = false
            // A preview is a glance, not an open: none of what follows (the call listener, banner
            // suppression, clearing notifications, the unread reset and the read receipt) may happen
            // from it.
            if !quiet { memberOpenPass() }
        }
        .onDisappear {
            // A preview only stops what it started listening to; it never opened anything else.
            if quiet {
                repo.stop()
                groupCallListener?.remove(); groupCallListener = nil
                return
            }
            // HAND THE REST OF THE RUN TO THE ENGINE BEFORE ANYTHING ELSE HERE. The auto-advance chain
            // is an `.onReceive` on this view and reads `repo.items`, so both die with it: a run of four
            // notes finished the one in your ear and stopped. This is the last moment the list still
            // exists, and it is before `repo.stop()` on purpose. The engine ignores it whenever the
            // playing note is not from this chat, and drops it again the moment the person picks a note
            // themselves.
            VoiceNotePlayer.shared.handOff(followOn: repo.items,
                                           after: VoiceNotePlayer.shared.messageId)
            // Only what this screen opened (a suspended group opens nothing; see onAppear).
            if repoOpened { repo.close(); repoOpened = false }
            groupCallListener?.remove(); groupCallListener = nil
            // Only when it is still ours: a chat pushed over this one has already claimed it.
            if AppRouter.shared.activeChatId == cid { AppRouter.shared.activeChatId = nil }
            broadcastTyping(false)
            // Keep the local flag in step with the broadcast we just sent — leaving it true meant a
            // quick return from an in-chat push never re-broadcast typing for the whole next burst
            // (the now != typingSent gate never tripped) (audit).
            typingSent = false
            // The RunLoop retains a live Timer past the view's death — without this, a locked
            // recording carried through navigation would re-broadcast "recording" forever.
            // Same for the typing keep-alive.
            typingBox.recordingRefresh?.invalidate(); typingBox.recordingRefresh = nil
            typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
            // Messages that arrived while the chat was OPEN were read live but only onAppear reset
            // the stored counter — leaving showed a stale unread badge. Reset on the way out too.
            // owner audit 2026-10-06 chat #12: only when the reader IS at the newest. Scrolled up in
            // history (or still above the first unread the open landed on), the arrivals were never
            // seen and no receipt was sent, so zeroing here made the list say "read" while the
            // sender still saw one grey tick. Same for arrivals held under a sheet (chat #13).
            if isAtBottom, !coveredReadPending { Task { await ChatService.resetUnread(cid) } }
            // Leaving with a recording: a HELD (unlocked) one dies with the finger — the gesture
            // is gone. A LOCKED session (recording or reviewing) PARKS instead — his order, the
            // reference's model: the note stops, its stretches move to a per-chat draft on disk,
            // and the chat's next appearance lands on the review bar. Nothing recorded is lost
            // until the person sends or bins it. (This replaces "a locked recording survives
            // navigation": an in-chat push parks too now — a pause, not the destruction that
            // comment guarded against — and popping back adopts the draft straight away.)
            if recordLocked {
                parkRecordingDraft()
            } else if recorder.isRecording || recorder.isStarting {   // a take whose session is still coming up too (perf T7)
                recorder.cancel()
                recordDrag = .zero; holdStarted = false
                recordCancelArmed = false   // audit: a stale armed flag silently discarded the NEXT
                                            // stationary-hold voice note on release
            }
        }
        // Closing the app mid-recording parks the note exactly like leaving the chat — his spec
        // from the reference: kill the app, come back, the chat opens onto the review bar with
        // everything you said still there. Background IS the park point because a killed app gets
        // no goodbye at all; parking on the way to background is the last reliable moment.
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            if recordLocked { parkRecordingDraft() }
            // Stop "typing…" on the way out (2026-09-24 audit). The 3s idle stop is a main-queue
            // asyncAfter that a suspended app never runs, and the 10s keep-alive kept re-sending
            // "typing" for as long as iOS let the app run in the background.
            typingIdleStop?.cancel()
            typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
            if typingSent { typingSent = false; broadcastTyping(false) }
        }
        // Back in front with the newest message on screen: send the read receipt the background
        // arrivals were denied above (2026-09-24 audit).
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            // ⛔ THE NOTE PARKED ON THE WAY OUT COMES BACK ON THE WAY IN (owner 2026-10-27: the chat
            // list said "Draft: 0:04", the chat showed nothing). Going to the background parks a
            // locked recording (above) and clears the bar; only `onAppear` adopted it again, and
            // staying in the chat never fires that. Same adoption, on coming back.
            if !quiet, !recordLocked, AppRouter.shared.activeChatId == cid,
               AudioRecorder.hasDraft(cid), recorder.adoptDraft(cid: cid) {
                recordLocked = true
                beginPreview()
            }
            guard !quiet, isAtBottom, !repo.iBlocked, AppRouter.shared.activeChatId == cid else { return }
            if chatCovered { armCoveredRead(); return }   // owner audit 2026-10-06 chat #13
            ChatService.markReadThrottled(cid)
            Task { await ChatService.resetUnread(cid) }
        }
        // A hide from anywhere (the image viewer, the gallery, the row itself) reaches the signature
        // through this tick. See `hiddenTick`.
        .onReceive(NotificationCenter.default.publisher(for: .hiddenMessagesChanged)) { _ in hiddenTick += 1 }
        // Scrubbing the review knob right-to-left runs along the HOME INDICATOR's strip, and iOS
        // read it as the app-switch swipe (his report: "the app thinks I am swiping to leave").
        // While the locked bar owns the bottom edge, the system gesture goes soft: the first swipe
        // is ours, and leaving the app takes the deliberate second swipe. Off the moment the bar
        // closes — nobody wants a sticky home indicator in a chat.
        .defersSystemGestures(on: recordLocked ? .bottom : [])
        // Voice-note recording indicator, sender side: isRecording is the single source of truth —
        // it flips for every path (hold, lock, send, cancel, too-short, interruption), so no per-path
        // wiring. While ON, refresh every 10s: receivers self-clear at 15s and a note runs longer.
        // ⚠️ `isCapturing`, NOT `isRecording`. The two differ for exactly one case and it is the one
        // that matters here: a phone call pauses the mic but keeps the session alive so the take can
        // be resumed. `isRecording` stays true through that, so this told the other person we were
        // recording for the whole call and re-asserted it every ten seconds.
        .onChange(of: recorder.isCapturing) { _, rec in
            typingBox.recordingRefresh?.invalidate(); typingBox.recordingRefresh = nil
            broadcastRecording(rec)
            if rec {
                typingBox.recordingRefresh = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
                    broadcastRecording(true)
                }
            }
        }
        .onChange(of: photoItems) { _, items in Task { await sendPickedMulti(items) } }
        // Draft follows every edit (so the chat list is correct the moment you leave), but
        // NOT while inline-editing a sent message — that text is the message, not a draft.
        // (The draft follows every edit from `inputChanged` now, perf audit T1.)
        // owner audit 2026-10-06 chat #73: midnight (and a carrier time fix or DST), a time zone change
        // and a locale or 12/24-hour change move every day label and time on the page while nothing
        // in the data does. One tick re-keys the grouping, signature and row-model caches.
        .modifier(DayTickWatcher(tick: $dayTick))
        // 2026-10-19: a timed member mute ends by the clock, not by a document change, so nothing
        // redrew the composer when it ran out. Sleep until `restrictedUntil[me]`, then bump a tick
        // `iAmMuted` reads. A new value (lifted early, extended) restarts the wait.
        // Named, not inline: this body sits at the type checker's limit (compile 39280078061).
        .task(id: muteLiftKey) { await waitForMuteLift() }
    }

    /// ⛔ THE GROUP'S OWN DOC, FOR ITS RULES (audit 2026-10-20). The chat list's feed is windowed:
    /// a group below the window kept its old copy here, so a new send switch, slow mode or
    /// admins-only went unseen and sends were refused with no notice. Only a change to what the
    /// composer obeys is taken, so ordinary messages (which touch the doc) do not redraw the chat.
    /// A class box in @State: a pointer on the stack (the build 990 stack note).
    @State private var ownGroupDoc = ListenerBox()
    /// A channel post quoted into this chat (owner 2026-11-06): above the composer, keyboard up.
    private func takePendingQuote() {
        takePendingForward()   // the same moment: this chat was just opened for it
        guard let q = AppRouter.shared.pendingQuote, q.cid == cid else { return }
        AppRouter.shared.pendingQuote = nil
        replyingTo = nil
        quoting = QuoteDraft(qid: "", card: q.card, token: q.token, picture: q.picture)
        resolveQuote(q.token)
        // ⛔ THE KEYBOARD AFTER THE PUSH, NOT DURING IT (owner 2026-11-06: it slid in from the right
        // with the chat). This chat was just pushed; focusing at once raised the keyboard inside the
        // sliding screen. Once the push has landed it rises from the bottom as usual.
        // ⛔ WAIT FOR THE SLIDE ITSELF, NOT A FIXED TIME (owner 2026-11-07, "still you are not fixed"):
        // quoting from another channel goes back to the list and pushes this chat, longer than the
        // 0.4 s that was here, so the keyboard still came in from the right. Now: no navigation
        // transition running anywhere in the window, checked every 50 ms, at most 2 s.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 150_000_000)
            for _ in 0..<40 where Self.navigationIsMoving() {
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            inputFocused = true
        }
    }

    /// Messages tapped onto this chat in the Forward sheet (owner 2026-11-15): staged above the
    /// composer, keyboard left as it is, nothing sent until Send. From `.task` when the sheet opened
    /// this chat, and from `.forwardStaged` when this chat was already on screen. A hand-off older
    /// than a minute never reached its chat (a failed open) and is dropped, not shown later.
    private func takePendingForward() {
        guard !quiet, let f = AppRouter.shared.pendingForward, f.cid == cid else { return }
        AppRouter.shared.pendingForward = nil
        guard Date().timeIntervalSince(f.at) < 60, !f.messages.isEmpty else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            replyingTo = nil   // one card above the field, as a quote does
            quoting = nil
            stagedForward = f
        }
    }

    /// The staged forward's card: "Forward message" / "Forward N messages", then the first one's
    /// sender and a line of it (or its picture), in the reply card's look.
    private func forwardBanner(_ f: StagedForward) -> ChatComposerBanner {
        let first = f.messages.min { $0.createdAt < $1.createdAt }
        let n = f.messages.count
        let title = f.isShare ? "Share" : (n == 1 ? "Forward message" : "Forward \(n) messages")
        let who = f.isShare || f.senderName.isEmpty ? "" : "\(f.senderName): "
        var detail = ChatComposerBanner.Detail.text("")
        var thumb: ChatComposerBanner.Thumb? = nil
        if let m = first {
            thumb = replyThumb(m)
            switch replyDetail(m) {
            case .text(let t): detail = .text(who + t)
            case .labelled(let symbol, let t): detail = .labelled(symbol: symbol, text: who + t)
            case .voice: detail = .labelled(symbol: "mic.fill", text: who + "Voice message")
            }
        }
        return ChatComposerBanner(id: "forward:\(f.at.timeIntervalSince1970)", style: .forward, title: title,
                                  detail: detail, thumb: thumb, footnote: nil)
    }

    /// Send with a staged forward: the forwards go first, exactly as from the sheet (`ForwardRun`),
    /// then what was typed as its own message(s), the picker comment's rule.
    private func sendStagedForward(_ f: StagedForward, text: String) {
        if !text.isEmpty {
            if LinkPreviewService.firstURL(in: text) != nil || text.range(of: "www.", options: .caseInsensitive) != nil,
               sendHeldBack(.sendLinks, .links) { return }
            // Words after a forward are a second message: a slowed group would remove one of them.
            if isGroup, conversation?.slowsMember(me) == true {
                showSlowNotice("Slow mode is on. Send the forward without a message, or send the message later.")
                return
            }
        }
        if slowModeHeldBack() { return }
        // The No Forwarding switch may have come on in the source chat since the tap.
        if !f.isShare && ChatRestrictions.isOn(.noForwarding, cid: f.sourceCid) {
            withAnimation(.easeInOut(duration: 0.2)) { stagedForward = nil }
            showJumpToast("Forwarding is off for these messages.")
            return
        }
        sendTick &+= 1   // as a text send: the list holds still while the bar shrinks
        lastSendAt = Date()
        let notes = text.isEmpty ? [] : Self.splitForBubbles(text)
        mentionMap = [:]
        input = ""
        typingSent = false
        withAnimation(.easeInOut(duration: 0.2)) { stagedForward = nil }
        ForwardRun.start(messages: f.messages, sourceCid: f.sourceCid, targets: [cid], notes: notes,
                         isShare: f.isShare,
                         onFailed: { showJumpToast("Couldn't forward some messages. Check your connection and try again.") })
    }

    /// What a member's open does beyond a visitor's: the call listener, banners, notifications and
    /// the read pass. Run from `onAppear`, and from `becameMember` when a visitor follows or joins.
    private func memberOpenPass() {
        if isGroup || !cid.contains("_") { startGroupCallListener() }
        AppRouter.shared.activeChatId = cid          // suppress this chat's own banners
        // The tapped message is ours now (`openMid`, read in init); spent once.
        if AppRouter.shared.pendingOpenMid?.cid == cid { AppRouter.shared.pendingOpenMid = nil }
        keyChanged = !keyChangedUids.isEmpty   // groups included now, one member is enough
        // A note of THIS chat's that is sitting paused on the bar has nothing to say once you are
        // in here looking at its bubble, see chatOpened. One that is still playing is left alone.
        VoiceNotePlayer.shared.chatOpened(cid)
        NotificationCleaner.clear(cid: cid)          // clear its notifications + fix the badge
        // The media sheet's first thumbs, before + is tapped. ⛔ AFTER THE OPEN, NOT DURING IT:
        // 2026-09-27: the first call after launch connects to the Photos service on the main
        // thread (`PHPhotoLibrary.shared()`), inside the push of the first chat opened.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { RecentsCache.prewarm() }
        // owner audit 2026-10-06 chat #13: whatever is already presented when the chat appears
        // (normally nothing) is the baseline; anything above it later is a sheet over the chat.
        baseCoverDepth = Self.presentationDepth()
        // Body moved to `openReadPass` (type-check budget of `body`, 2026-10-06).
        Task { await openReadPass() }
    }

    /// ⛔ FOLLOW KEEPS THE CHAT IN PLACE (owner 2026-11-07, VE3 recording): following swapped in a new
    /// screen with a new repository, so every post animated in again and the channel card waited
    /// on paging. The visitor's screen and repository now go on as the member's: the rows stay,
    /// and only what a visitor may not do starts here.
    private func becameMember() {
        repo.previewOnly = false
        ThreadRepository.adoptAsLive(repo)
        if let c = openingConversation() { cachedConv = c }
        startOwnGroupDoc()
        noteHistoryStart()
        // start() keeps the rows it holds; it adds the group document listener a visitor had not.
        if !groupModHidesChat && !repoOpened { repo.open(); repoOpened = true }
        memberOpenPass()
    }

    private func startOwnGroupDoc() {
        // A channel hides its notices from followers and visitors (owner 2026-11-06); the repository
        // needs to know it is one even when the chat is not in my lists (a visitor). Here, not in the
        // onAppear closure: body's chain is at the type-checker's limit (TF 42229671102 failed on it).
        repo.channelHint = cachedConv?.isChannel == true
        // A guest may not read the group's document (owner 2026-10-21); a refused listener would
        // only count as a refusal in SessionRecovery.
        // ⛔ NOT KNOWN YET IS NOT "A 1:1" (owner 2026-10-25, a major bug: "the group became like a user
        // profile and sending did not work"). A group the chat list had not loaded (just joined, opened
        // from a link, below the list's window) opened with no conversation at all, so `isGroup` read
        // false: no sender names, the person profile, sends down the 1:1 path. Its own doc is read now
        // and fills the conversation in. A 1:1 chat's id is "uidA_uidB"; a group's never has "_".
        let unknownGroup = cachedConv == nil && !cid.contains("_")
        guard ownGroupDoc.reg == nil, guest == nil, (cachedConv?.isGroup ?? false) || unknownGroup else { return }
        ownGroupDoc.reg = FirestoreHub.db.collection("conversations").document(cid)
            .addSnapshotListener { snap, _ in
                guard let snap, snap.exists, let data = snap.data() else { return }
                let fresh = Conversation(id: snap.documentID, data: data)
                guard fresh.isGroup else { return }
                // Nothing yet, or the join page's stand-in (it has no `updatedAt`): the real one wins.
                guard let old = cachedConv, old.updatedAtMillis > 0 else {
                    cachedConv = fresh
                    noteHistoryStart()
                    return
                }
                let changed = fresh.memberSend != old.memberSend || fresh.slowModeSeconds != old.slowModeSeconds
                    || fresh.onlyAdminsSend != old.onlyAdminsSend || fresh.admins != old.admins
                    || fresh.users != old.users || fresh.restrictedFlags != old.restrictedFlags
                    || fresh.restrictedUntil != old.restrictedUntil
                    || fresh.groupMod.blocksSending() != old.groupMod.blocksSending()
                    || fresh.hideHistoryAt != old.hideHistoryAt || fresh.memberSince != old.memberSince
                // owner 2026-10-25: who owns the group and each admin's rights, too. A transfer to
                // someone already an admin changes neither `admins` nor `users`, so the member card
                // opened from this chat still drew me as the owner (Transfer Ownership, Add admins).
                // Its own line: one long `||` chain is slow for the type checker.
                let ownerOrRightsChanged: Bool = fresh.createdBy != old.createdBy
                    || fresh.adminRights != old.adminRights || fresh.adminBy != old.adminBy
                if changed || ownerOrRightsChanged { cachedConv = fresh; noteHistoryStart() }
            }
    }

    /// No side effect on the server: the long-press preview, or a public group seen from outside.
    private var quiet: Bool { preview || guest != nil }

    /// The conversation the chat opens with (moved out of `onAppear`, the body's type-check budget).
    /// A public group seen from outside has none on this phone and may not read the group document
    /// (it carries invite codes and unread maps), so it gets a stand-in from the join page's
    /// preview: a group with nobody in `users`, which keeps every member-only path closed
    /// (`notAMember`: no calls, no composer, no welcome card). owner 2026-10-21.
    private func openingConversation() -> Conversation? {
        if let c = ConversationsRepository.shared.conversations.first(where: { $0.id == cid }) { return c }
        if let c = FormerGroups.removed[cid] { return c }   // a group I was removed from earlier this session
        // ⛔ JUST JOINED (owner 2026-10-25: "after Join the avatars disappear and the messages move
        // left"). The member's chat replaces the guest one before the chat list has the group, so it
        // opened with no conversation and drew as a 1:1. The join page's preview (its members, names
        // and photos) stands in, with me in it, until the group's own doc lands (`startOwnGroupDoc`
        // takes the real one over any stand-in: no `updatedAt`).
        if guest == nil, !cid.contains("_"), let p = GroupDirectory.cachedPreview(name: nil, cid: cid) {
            var users = p.members.map(\.uid)
            // A channel I just followed: I am a follower, never one of its members (2026-10-28).
            if !users.contains(me), !p.isChannel { users.append(me) }
            var data: [String: Any] = [
                "type": "group", "title": p.title, "e2ee": false, "users": users,
                "admins": p.members.filter { $0.role != "member" }.map(\.uid),
                "createdBy": p.members.first(where: { $0.role == "owner" })?.uid ?? "",
                "names": Dictionary(p.members.map { ($0.uid, $0.name) }, uniquingKeysWith: { a, _ in a }),
                "photos": Dictionary(p.members.compactMap { m in m.photoUrl.map { (m.uid, $0) } },
                                     uniquingKeysWith: { a, _ in a }),
            ]
            if let photo = p.photoUrl { data["avatarUrl"] = photo }
            if p.isChannel {
                data["channel"] = true; data["followerCount"] = p.memberCount; data["isPublic"] = true
                addChannelCard(p, to: &data)
            }
            return Conversation(id: cid, data: data)
        }
        guard let g = guest?.preview else { return nil }
        var data: [String: Any] = ["type": "group", "title": g.title, "e2ee": false]
        if let p = g.photoUrl { data["avatarUrl"] = p }
        // A channel seen from outside draws its posts as the channel's (2026-10-28).
        if g.isChannel {
            data["channel"] = true; data["followerCount"] = g.memberCount; data["isPublic"] = true
            addChannelCard(g, to: &data)
        }
        return Conversation(id: cid, data: data)
    }

    /// ⛔ ONE CHANNEL CARD BEFORE AND AFTER FOLLOWING (owner 2026-11-02). `ChannelFollowerCard` draws
    /// what the conversation holds, and the stand-in held only the name and photo, so a visitor got a
    /// bare card. Everything else the card shows is already in the join page's preview.
    private func addChannelCard(_ p: PublicGroupPreview, to data: inout [String: Any]) {
        data["desc"] = p.description
        data["username"] = p.username
        data["verified"] = p.verified
        if p.createdAt > 0 { data["createdAt"] = Timestamp(date: Date(timeIntervalSince1970: p.createdAt / 1000)) }
    }

    /// A guest's senders' names (owner 2026-10-21). The members' names live on the group document,
    /// which a guest may not read, so each sender's own profile gives the name, a few per pass,
    /// into the stand-in conversation (its `names` key the row cache, so the rows redraw).
    private func fillGuestNames() async {
        guard guest != nil, let known = cachedConv?.names else { return }
        var missing: [String] = []
        for m in repo.items where !m.isSystem && m.authorId != me && !m.authorId.isEmpty
            && known[m.authorId] == nil && !missing.contains(m.authorId) {
            missing.append(m.authorId)
            if missing.count >= 20 { break }
        }
        guard !missing.isEmpty else { return }
        var found: [String: String] = [:]
        for uid in missing {
            let name = await ProfileStore.shared.fetch(uid)?.name ?? ""
            found[uid] = name.isEmpty ? "User" : name
        }
        guard cachedConv != nil else { return }
        cachedConv?.names.merge(found) { _, new in new }
    }

    /// Chat history hidden from new members: where this chat starts for me, for the repository.
    private func noteHistoryStart() {
        let start = cachedConv?.historyStart(for: me)
        let joined = cachedConv?.memberSince[me].map { Date(timeIntervalSince1970: $0 / 1000) }
        // Changed while open (the server stamps my join a moment after I come in, or an admin
        // switches it): the list is drawn again with it now, not at the next message (audit).
        if ThreadRepository.setCuts(cid: cid, historyStart: start, joinedAt: joined) { repo.reapplyCuts() }
    }

    private func conversationsChanged(_ resolved: Conversation?) {
        // 2026-10-19: a group that leaves the list while I'm in it. Removed from it, or just
        // pushed below the list's window? Ask the server once; removed keeps the group page
        // with me out of `users`, so the "no longer a member" bar shows instead of a 1:1 composer.
        if resolved == nil, let old = cachedConv, old.isGroup {
            if old.users.contains(me) { Task { await confirmRemovedFromGroup(old) } }
        } else if var r = resolved, let c = cachedConv, r.updatedAtMillis < c.updatedAtMillis {
            // An older list copy is still taken (owner 2026-10-20: a group photo wallpaper vanished a
            // second after it was set, because the copy carrying it was skipped), but it does not
            // undo the group RULES the group's own doc already brought in (`startOwnGroupDoc`).
            r.memberSend = c.memberSend; r.slowModeSeconds = c.slowModeSeconds
            r.onlyAdminsSend = c.onlyAdminsSend; r.admins = c.admins; r.users = c.users
            r.restrictedFlags = c.restrictedFlags; r.restrictedUntil = c.restrictedUntil
            r.groupMod = c.groupMod; r.hideHistoryAt = c.hideHistoryAt; r.memberSince = c.memberSince
            r.createdBy = c.createdBy; r.adminRights = c.adminRights; r.adminBy = c.adminBy   // owner 2026-10-25
            if r != c { cachedConv = r }
        } else if resolved != cachedConv { cachedConv = resolved }
        // A chat opened before its group was in the list starts the group's own doc now (audit).
        startOwnGroupDoc()
        noteHistoryStart()
    }

    private var muteLiftKey: Double { isGroup ? (conversation?.restrictedUntil[me] ?? 0) : 0 }

    private func waitForMuteLift() async {
        let wait = muteLiftKey / 1000 - ServerClock.now.timeIntervalSince1970
        guard wait > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64((wait + 0.5) * 1_000_000_000))
        guard !Task.isCancelled else { return }
        muteLiftTick += 1
    }

    /// The open-time read pass, moved out of `body` unchanged (owner audit 2026-10-06 chat #2/#14;
    /// `body` had passed the type-checker's budget).
    private func openReadPass() async {
        // owner audit 2026-10-06 chat #14: ask the server EVERY time, not only when the chat
        // was missing from the cached list. After a push or a long background the cached row
        // can be present but old (0, or a smaller N), and the divider was placed from it once
        // and never corrected. Only a positive answer that differs is adopted: a failed read
        // also says 0, and a live arrival read at the bottom has already zeroed it legitimately.
        let n = await ChatService.myUnread(cid)
        await MainActor.run {
            // ⛔ ONLY BEFORE THE REVEAL — owner 2026-10-21. The divider is a 33pt header INSIDE a row;
            // moving it after the chat is on screen took it off one row and put it on another, a
            // visible jump of both. It is placed once, before the reader sees the chat, and stays
            // where it is for the rest of the visit. A server answer that comes later is ignored.
            // Except a divider that has not been placed at all because the rows were behind the chat
            // (`dividerWaited`): nothing on screen moves off a row it never sat on.
            guard !revealed || (dividerWaited && !didAnchorUnread) else { return }
            if cachedConv == nil {
                unreadOnOpen = n
            } else if n > 0, n != unreadOnOpen {
                firstUnreadId = nil
                didAnchorUnread = false   // the onChange(of: unreadOnOpen) re-anchors the divider
                unreadOnOpen = n
            }
        }
        // Wait for the REAL block state before stamping a read receipt (audit M8): iBlocked
        // defaults to false and the conv listener has only just attached — a blocked contact
        // received a receipt on open despite every other call site gating on iBlocked.
        //
        // owner audit 2026-10-06 chat #2: …and for the list to LAND. This stamped everything
        // read the moment the chat opened, written when every open landed at the bottom. Since
        // the open lands on the first unread, the newest messages can be below the screen, and
        // the sender saw blue ticks (and the list lost its badge) for messages never shown.
        // Now: landed with the newest on screen → exactly as before. Landed above it → nothing
        // here; scrolling down to the newest flips `isAtBottom`, which sends the receipt and
        // clears the counter. `settled` flips 0.35s after the reveal (the same moment the
        // jump-arrow badge reads `isAtBottom`); capped at 5s so a slow or returning open
        // still stamps on its best-known state.
        var waited = 0
        while !repo.convLoaded || !repo.didInitialLoad || !settled, waited < 50 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            waited += 1
        }
        // The list publishes `isAtBottom` on a 0.1s debounce after its landing scroll.
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard isAtBottom else { return }
        if chatCovered { armCoveredRead(); return }   // chat #13
        await ChatService.resetUnread(cid)
        if !repo.iBlocked { await ChatService.markRead(cid) }
    }

    /// The `.goToMessage` jump, moved out of `body` unchanged (chat #75, #10).
    private func goToMessageJump(_ messageId: String) {
        jumpSeq += 1
        let seq = jumpSeq
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            Task {
                await repo.ensureLoaded(messageId)
                await MainActor.run {
                    guard seq == jumpSeq else { return }
                    if repo.items.contains(where: { $0.id == messageId }) { flashAndScroll(messageId) }
                    else { showJumpToast("That message isn't available") }
                }
            }
        }
    }

    private var hasText: Bool {
        !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // Resolving Calendar.current re-reads the user's locale/calendar each call; these helpers run
    // ~4-5x per row per render, so cache one instance.
    /// ⛔ `autoupdatingCurrent`, NOT `current`. `Calendar.current` is a VALUE-TYPE SNAPSHOT of the
    /// locale, calendar and time zone at the moment it is read — and as a `static let` it was read
    /// once, at the first chat open, and never again.
    ///
    /// Every date decision on this page reads it: the day separator, both cluster tests and the day
    /// label. So flying from New York to Nairobi left the separators splitting at New York midnight
    /// until the app was force-killed, with this morning's messages filed under "Yesterday". Same for
    /// a DST boundary and any region or calendar change in Settings.
    ///
    /// `autoupdatingCurrent` tracks the device instead of snapshotting it, so the cache stays (the
    /// reason it exists — these run per row) and the answers follow the phone. Theirs sidesteps it by
    /// re-reading `Calendar.current` inside every function.
    private static let cal = Calendar.autoupdatingCurrent

    private func shouldShowDate(at index: Int) -> Bool {
        let rows = rowGeometry
        guard index >= 0, index < rows.count else { return true }
        return rows[index].showDate
    }

    // Grouping: tight (2pt) inside a same-sender cluster, standard (14pt) on a new
    // cluster. The date separator carries its own gap.
    private func topGap(at index: Int) -> CGFloat {
        let rows = rowGeometry
        guard index >= 0, index < rows.count else { return 0 }
        return rows[index].gap
    }

    private static let clusterGap: TimeInterval = 300   // 5 min breaks a cluster

    // A new cluster starts on a date change, a sender change, or a >5min time gap.
    private func isFirstInCluster(at index: Int) -> Bool {
        let rows = rowGeometry
        guard index >= 0, index < rows.count else { return true }
        return rows[index].first
    }

    // A cluster ends at the last message, a sender change, a date change, or a >5min gap.
    private func isLastInCluster(at index: Int) -> Bool {
        let rows = rowGeometry
        guard index >= 0, index < rows.count else { return true }
        return rows[index].last
    }

    /// The day separator's text for the row at `index`, or nil when it has none. Same date the
    /// separator decision used (see `rowGeometry`), so the label and the pill can never disagree.
    private func dateLabel(at index: Int) -> String? {
        let rows = rowGeometry
        guard index >= 0, index < rows.count else { return nil }
        return rows[index].dateLabel
    }

    /// owner audit 2026-10-06 chat #45. One row's grouping and date facts, worked out ONCE per data
    /// change in a single pass over adjacent pairs. They used to be four index helpers that each
    /// re-read `repo.items` and re-asked the calendar, called two or three times per row by BOTH the
    /// signature build and the row-model build: in a 500-800 row window that was thousands of
    /// calendar calls on the main thread every time a message or a read tick landed.
    struct RowGeometry: Equatable {
        var showDate: Bool
        var first: Bool
        var last: Bool
        var gap: CGFloat
        var dateLabel: String?
    }
    /// A plain class box, like the two caches below: not observed state, so filling it never re-runs
    /// the body.
    private final class GeometryCache {
        var key = ""
        var rows: [RowGeometry] = []
        /// Message id -> index. `repo.indexById` is keyed by ROW id (`clientId ?? id`), which is not
        /// what a reply quote names, so the quote lookup kept its own O(n) scan per reply row.
        var indexByMessageId: [String: Int] = [:]
    }
    @State private var geoCache = GeometryCache()
    /// owner audit 2026-10-06 chat #73: bumped at midnight, on a time zone change and on a locale or
    /// 12/24-hour change. Nothing else re-runs the caches while a chat sits open, so "Today" stayed
    /// "Today" past midnight until the next message happened to land.
    @State private var dayTick = 0
    /// 2026-10-19: bumped when my timed group mute runs out (see the `.task` beside DayTickWatcher).
    @State private var muteLiftTick = 0

    /// owner audit 2026-10-06 chat #47. A notice is not a bubble: a pin notice, a call row, a group
    /// system row and the "update the app" card carry the ACTOR as their author, so the plain
    /// same-sender test glued them into that person's cluster. Their text before the notice lost its
    /// avatar and tail, and the text after it lost its sender name and sat 2pt under a pill.
    /// Mirrors the routing in `rowView` and `MessageRowModelBuilder.model`.
    private static func breaksCluster(_ m: Message) -> Bool {
        if m.isCall || m.isSystem { return true }
        // Every marker starts with this; the cheap prefix test keeps the regex below off plain text.
        guard m.text.hasPrefix("fariin-") else { return false }
        if m.pinNotice != nil { return true }
        return m.isFeatureMarker && m.contactCard == nil && m.locationCard == nil && m.poll == nil && m.liveCard == nil
    }

    private var rowGeometry: [RowGeometry] {
        let items = repo.items
        let channel = conversation?.isChannel == true
        let unreadId = firstUnreadId
        let key = "\(repo.itemsVersion)|\(items.count)|\(dayTick)|\(channel)|\(unreadId ?? "-")"
        if geoCache.key == key { return geoCache.rows }

        // owner audit 2026-10-06 chat #48. A row the server has not stamped yet carries THIS phone's
        // clock. With the clock a few minutes fast near midnight, my pending bubble drew a separator
        // for tomorrow and lost it a second later when the echo brought the server time (and the same
        // flicker on the 5 minute cluster gap). The ordering already projects an unstamped row by
        // its author's measured clock offset (`ThreadRepository.assignOrderKeys`, rule 3); the date
        // and cluster tests now use the same projection, measured the same way (median of
        // server stamp minus tap time per author). Stamped rows use the server time, unchanged.
        var offsets: [String: TimeInterval] = [:]
        if items.contains(where: { !$0.hasServerTime }) {
            var samples: [String: [TimeInterval]] = [:]
            for m in items where m.hasServerTime {
                if let tap = m.clientTs { samples[m.authorId, default: []].append(m.createdAt.timeIntervalSince(tap)) }
            }
            offsets = samples.compactMapValues { list in
                let s = list.sorted()
                return s.isEmpty ? nil : s[s.count / 2]
            }
        }
        let when: [Date] = items.map { m in
            m.hasServerTime ? m.createdAt : m.createdAt.addingTimeInterval(offsets[m.authorId] ?? 0)
        }
        let breaks: [Bool] = items.map { Self.breaksCluster($0) }
        // Location cards (a cheap prefix test, once per row).
        let isLoc: [Bool] = items.map { $0.text.hasPrefix(Message.locationMarker) }

        let n = items.count
        // joins[i]: row i continues the cluster of row i-1 (same day, same sender, both bubbles,
        // within 5 min). sameDay[i]: row i is on the same day as row i-1.
        var sameDay = [Bool](repeating: false, count: n)
        var joins = [Bool](repeating: false, count: n)
        if n > 1 {
            for i in 1..<n {
                sameDay[i] = Self.cal.isDate(when[i - 1], inSameDayAs: when[i])
                // Learnt from the reference app's grouping code (2026-10-29): a channel's posts all
                // come from the channel, so which admin wrote one never splits a run; the "unread"
                // line splits it (a bubble's tail never runs across it); and a forwarded message
                // does not join one of the sender's own.
                joins[i] = sameDay[i]
                    && (channel || items[i - 1].authorId == items[i].authorId)
                    && !breaks[i - 1] && !breaks[i]
                    && items[i].id != unreadId
                    && items[i - 1].forwarded == items[i].forwarded
                    && when[i].timeIntervalSince(when[i - 1]) <= Self.clusterGap
            }
        }
        var out: [RowGeometry] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            let showDate = i == 0 || !sameDay[i]
            let first = !joins[i]                       // index 0: joins is false
            let last = i == n - 1 || !joins[i + 1]
            out.append(RowGeometry(
                showDate: showDate, first: first, last: last,
                // ⛔ 6, NOT 2, NEXT TO A LOCATION CARD — owner 2026-10-15: "the space between location
                // bubbles is too small". 2pt suits a run of text; two map cards that close read as
                // one block. Only where a location card meets its neighbour in a cluster.
                gap: showDate ? 0 : (first ? 14 : ((isLoc[i] || (i > 0 && isLoc[i - 1])) ? 6 : 2)),
                dateLabel: showDate ? dayLabel(when[i]) : nil))
        }
        geoCache.key = key
        geoCache.rows = out
        geoCache.indexByMessageId = Dictionary(items.enumerated().map { ($0.element.id, $0.offset) },
                                               uniquingKeysWith: { a, _ in a })   // first wins, as `first(where:)` did
        return out
    }

    /// The message this reply quotes is known to be deleted for everyone (audit H5), loaded or not.
    /// A function so the bubble's long argument list stays easy on the type checker.
    private func quotedOriginalGone(_ m: Message) -> Bool {
        guard let r = m.replyTo, !r.isStatus else { return false }
        return repo.quoteOriginalDeleted(r.id)
    }

    /// The loaded message a reply quote points at (owner audit 2026-10-06 chat #45: a dictionary hit
    /// instead of a scan of the whole window per reply row).
    private func loadedMessage(id: String) -> Message? {
        _ = rowGeometry   // makes sure the index is for the current items
        guard let i = geoCache.indexByMessageId[id] else { return nil }   // not in the loaded window
        guard i < repo.items.count, repo.items[i].id == id else {
            return repo.items.first { $0.id == id }   // cannot happen with a current index; stay correct anyway
        }
        return repo.items[i]
    }

    /// ⛔ TWO FIXES HERE, AND THEY PULL IN OPPOSITE DIRECTIONS, so both are stated.
    ///
    /// "Today" and "Yesterday" were HARDCODED ENGLISH inside a label whose fallback was locale
    /// formatted — a French or Somali reader got a stack reading "Today", "Yesterday", then
    /// "mer. 3 mars". `doesRelativeDateFormatting` is the one flag that makes the OS supply both the
    /// localized relative words and the localized date underneath them, from a single formatter. It
    /// is what theirs uses for exactly this.
    ///
    /// And a separator carried NO YEAR, so a message from 2019 read "Sun, Mar 3" — the same shape as
    /// one from six weeks ago, with nothing anywhere on the page naming a year. Theirs branches on
    /// age and switches to a year-bearing format past six months; the two formatters below are that
    /// rule, and the cutoff is the same six months.
    ///
    /// ⚠️ Both formatters are cached. `DateFormatter` construction is one of the genuinely expensive
    /// things on this page and this runs per row — the same reason the calendar above is cached.
    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = cal
        f.doesRelativeDateFormatting = true     // localized "Today" / "Yesterday", localized fallback
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()
    private static let oldDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = cal
        f.dateStyle = .long                     // carries the year
        f.timeStyle = .none
        return f
    }()

    private func dayLabel(_ d: Date) -> String {
        let months = Self.cal.dateComponents([.month], from: d, to: Date()).month ?? 0
        return months >= 6 ? Self.oldDayFormatter.string(from: d) : Self.dayFormatter.string(from: d)
    }

    /// Pins minus the ones I deleted "for me".
    ///
    /// `deleteMessage` (Delete for Everyone) drops the id from `pinnedMessageIds`, so that half
    /// already unpins itself. Delete for Me only hides the message on THIS device, and the pin is
    /// shared state — removing it there would yank the other person's pin too, which is the one
    /// thing Delete for Me must never do. So the local half is filtered here instead, and the bar
    /// disappears for me while their bar keeps working.
    ///
    /// Merely-unloaded ids are NOT dropped: `repo.pinnedPreviews` fetches those by id, so a pin
    /// older than the loaded window has a real name and a real snippet like any other.
    ///
    /// Ids the repository has PROVEN are gone are dropped, which is the reference app's rule — their banner
    /// shows nothing rather than a placeholder for a message it cannot resolve. Proven means a read
    /// came back saying the document does not exist, never a read that merely failed.
    private var visiblePinIds: [String] {
        // 2026-09-24 fix-all #206: also skip a pin whose live copy is a tombstone. The by-id fetch
        // already treats a deleted message as gone, but the window copy wins in the bar, so a pin
        // whose unpin lost a race with the delete (or a burned disappearing message) showed here.
        repo.pinnedMessageIds.filter { id in
            !HiddenMessages.isHidden(id) && !repo.pinnedGone.contains(id)
                && repo.items.first(where: { $0.id == id })?.deleted != true
                && repo.pinnedPreviews[id]?.deleted != true
                && !(repo.pinnedPreviews[id].map(repo.isClearedForMe) ?? false)   // Clear Chat
                && !pinPredatesThisDevice(id)
        }
    }

    /// A pin to a message sealed before this phone's keys (owner 2026-11-10): the chat leaves it
    /// out, so the bar does too. Its own function so the filter above stays easy on the type checker.
    private func pinPredatesThisDevice(_ id: String) -> Bool {
        if repo.isFromBeforeThisDevice(id: id) { return true }
        return repo.pinnedPreviews[id]?.predatesThisDevice ?? false
    }

    /// Unpin: gone from the bar at once, the shared write behind it, and a refusal said out loud.
    private func unpin(_ id: String) {
        repo.unpinLocally(id)
        Task {
            do { try await ChatService.unpin(cid, id) }
            // A toast, not an alert inside the bar: the bar has already gone (unpinLocally), and an
            // alert hung on it went with it, so a refusal was never seen.
            catch { await MainActor.run { showJumpToast("Couldn't unpin: \(error.localizedDescription)") } }
        }
    }

    // Liquid-Glass pinned-message bar below the nav (tap to scroll to it; pin.slash to unpin).
    /// ⛔ THE BAR SLIDES, IT DOES NOT POP (owner 2026-10-31: "no animation when it appears or
    /// disappears; use the reference app's"). Theirs moves the pinned panel in from behind the header
    /// (its height above, sliding down) on a 0.4 s spring and back up the same way on the last unpin,
    /// the messages riding with it. Clipped to its own band so it never draws over the header.
    @ViewBuilder private var pinnedBar: some View {
        VStack(spacing: 0) {
            if !visiblePinIds.isEmpty {
                pinnedBarContent
                    // ⛔ FADES WHERE IT IS, NOT UP (owner 2026-11-05: on Unpin the bar slid up under
                    // the header and sat there behind the back button). A glass bar is not cut by
                    // `.clipped()`, so the move to the top edge showed through the header.
                    .transition(.opacity.combined(with: .scale(scale: 0.96, anchor: .top)))
            }
        }
        .clipped()
        .animation(.spring(duration: 0.4, bounce: 0), value: visiblePinIds.isEmpty)
    }

    @ViewBuilder private var pinnedBarContent: some View {
        if !visiblePinIds.isEmpty {
            let ids = visiblePinIds
            let idx = min(pinIndex, ids.count - 1)
            let pid = ids[idx]
            // repo.ITEMS, not repo.messages (audit): items is the hidden-filtered list the chat
            // renders, so a pin the user deleted "for me" kept showing its author, snippet and photo
            // here while tapping it correctly said the message was gone.
            //
            // …then `pinnedPreviews`, which is the pin fetched by its own id. The window is what is on
            // SCREEN and a pin is usually older than that, so the window alone is why this bar has
            // been reading "Pinned Message / Tap to view". The window still goes first: it holds the
            // live copy, so an edit or a reaction shows here without a second fetch.
            let msg = repo.items.first { $0.id == pid } ?? repo.pinnedPreviews[pid]
            // Groups and channels say "Pinned Message", not who wrote it (owner 2026-11-14, the
            // reference app's way); a 1:1 keeps the author's name.
            let author = isGroup ? "Pinned Message" : (msg.map { personName($0.authorId) } ?? "Pinned Message")
            HStack(spacing: 10) {
                // Vertical count indicator (one bar per pin, current highlighted).
                if ids.count > 1 {
                    VStack(spacing: 2) {
                        ForEach(0..<ids.count, id: \.self) { i in
                            Capsule().fill(i == idx ? Color.fariinAction : Color.secondary.opacity(0.4))
                                .frame(width: 2.5, height: i == idx ? 16 : 7)
                        }
                    }
                }
                // ⛔ THE NEXT PIN SLIDES IN — owner, 2026-10-08, with the reference app's screenshot.
                // Read from its banner (`animatePinnedMessageTransition`): the old thumbnail + text
                // slide UP by the banner height while the new ones slide up into place from below,
                // both at once, a 0.3 s critically damped spring, clipped to the banner. The count
                // indicator and the pin button stay where they are.
                ZStack(alignment: .leading) {
                HStack(spacing: 10) {
                if let m = msg, m.isImage, let url = m.imageUrl {
                    SecureImageView(imageUrl: url, enc: m.enc, cid: cid)
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let m = msg, m.isAlbum, let first = m.album.first {
                    // ⛔ ONE PICTURE, AS IT WAS — owner, 2026-10-04: "make it how it looked before when I
                    // pinned multiple images, always use one image preview". The two-photo stack
                    // (10-03) is gone; an album shows its first photo, like a single photo does.
                    SecureImageView(imageUrl: first.imageUrl, enc: first.enc, cid: cid)
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let m = msg, m.isGif, let url = m.imageUrl {
                    AnimatedGifView(url: url)
                        .frame(width: 32, height: 32)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if let m = msg, m.isFile {
                    // A pinned FILE showed a blank bar (owner screenshot): no branch here and its
                    // snippet is empty text. The document preview (PDF page 1 / image pixels) rides
                    // thumbUrl exactly as the bubble draws it; other file types keep the doc glyph.
                    if let t = m.thumbUrl, !t.isEmpty {
                        SecureImageView(imageUrl: t, enc: m.thumbEnc, cid: cid)
                            .frame(width: 26, height: 32)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                    } else {
                        Image(systemName: "doc.fill").font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .frame(width: 26, height: 32)
                    }
                }
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(author).font(.system(size: 15, weight: .semibold)).foregroundStyle(.primary).lineLimit(1)
                        if ids.count > 1 {
                            Text("\(idx + 1)/\(ids.count)").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    Text(msg.map { m in
                        m.isAlbum ? (m.text.isEmpty ? "\(m.album.count) Photos" : m.text)
                        : (m.isGif ? "GIF" : (m.isImage ? (m.viewOnce ? "View-once photo" : "Photo") : (m.isVideo ? "Video" : (m.isAudio ? "Voice message" : (m.isFile ? (m.fileName ?? "File") : m.safeText)))))
                    } ?? "Tap to view")
                        .font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .id(pid)
                .transition(.asymmetric(insertion: .move(edge: .bottom), removal: .move(edge: .top)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                .clipped()
                // ⛔ THE JUMP TAP IS ON THE TEXT, NOT THE WHOLE BAR — owner 2026-10-13: Unpin from the pin
                // button's menu did nothing (See All's worked). The tap that jumps to the pin (paging older
                // history, or opening See All when it cannot be reached) covered the pin button too, so
                // opening the menu could also start a jump and move the bar under it.
                .contentShape(Rectangle())
                .onTapGesture {
                    // Three outcomes, and only one of them used to exist.
                    //
                    // `ensureLoaded` pages older history looking for the message and gives up after 12
                    // pages, about 480 messages. Everything past that was reported as "Pinned message was
                    // deleted", which is not true and was never likely to be: delete-for-everyone already
                    // drops the pin (ChatService.removePinnedMessage), so a pin that still exists is
                    // almost never a deleted message. It is simply too old to reach by paging.
                    //
                    // So: jump to it when we can reach it. Say deleted only when the repository has PROVEN
                    // it is gone. Otherwise the message is real and out of reach, and the pinned list can
                    // show it to him — which is the one thing that beats a sentence explaining why not.
                    // owner audit 2026-10-06 chat #10: a newer jump or the down arrow supersedes this one.
                    jumpSeq += 1
                    let seq = jumpSeq
                    Task {
                        await repo.ensureLoaded(pid)
                        await MainActor.run {
                            guard seq == jumpSeq else { return }
                            if repo.items.contains(where: { $0.id == pid }) {
                                flashAndScroll(pid)
                                // owner audit 2026-10-06 chat #75: advance only once the jump really
                                // landed. Moving on after a failed jump (toast or the pinned sheet) left
                                // the bar naming a pin the reader never reached. The index test skips the
                                // advance if the pin list changed (and reset the index) while this paged.
                                if ids.count > 1, min(pinIndex, ids.count - 1) == idx {
                                    // The reference banner's spring: 0.3 s, damping 1 (no bounce).
                                    withAnimation(.spring(response: 0.3, dampingFraction: 1)) {
                                        pinIndex = (idx + 1) % ids.count   // next tap shows the next pin
                                    }
                                }
                            }
                            else if repo.pinnedGone.contains(pid) { showJumpToast("Pinned message was deleted") }
                            else { showPinnedSheet = true }
                        }
                    }
                }
                // 20pt = the nav bar's own button inset on iOS 26 (the glass back-button circle's leading
                // edge). scenePadding resolved to 16pt here, leaving the bar poking 4pt past the back button;
                // this lines the bar's edges up exactly under the back button and the call/video pill.
                // Pin icon → menu: Unpin (admin/1:1 only) + See All (full pinned-messages sheet).
                // ⛔ A UIKIT MENU, NOT SwiftUI's `Menu` — owner 2026-10-13: "Unpin from this menu does
                // not work well; See All works". The sheet's Unpin and this one call the same `unpin`,
                // so the write was never the difference: the SwiftUI menu, inside a bar that carries its
                // own tap gesture and interactive glass, dropped its item's action. A `UIButton` with a
                // `UIMenu` runs its actions itself (the chat's long-press menus are UIKit for the same
                // reason). Drawn exactly as before; the UIKit button is a clear layer over the circle.
                Image("ic_pin_bar").renderingMode(.template).resizable().scaledToFit()
                    .frame(width: MenuIcon.standard, height: MenuIcon.standard)
                    .foregroundStyle(.primary)
                    .frame(width: 36, height: 36)
                    // ⛔ LIQUID GLASS, NOT A DRAWN RING — owner, 2026-10-03, the button ringed:
                    // "make it liquid glass like the reference app". 22 in 36 is the reference app's
                    // own proportion for this button.
                    .liquidGlass(Circle(), interactive: true)
                    .contentShape(Circle())
                    .overlay {
                        PinBarMenuButton(
                            canUnpin: !isGroup || (conversation?.adminCan(me, .pinMessages) ?? false),
                            onUnpin: {
                                unpin(pid)
                                if pinIndex > 0 { pinIndex -= 1 }   // keep index valid after removal
                            },
                            onSeeAll: { showPinnedSheet = true })
                    }
            }
            .padding(.leading, 14).padding(.trailing, 8)
            .frame(height: 48)
            .liquidGlass(RoundedRectangle(cornerRadius: 24, style: .continuous), interactive: true)
            .contentShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.horizontal, 20)
            .padding(.top, 6).padding(.bottom, 2)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// Is the header's subtitle currently showing a live "typing…" — the ONE condition its accent
    /// tint is allowed to mean. Deliberately the same set of tests `presenceSubtitle` uses to decide
    /// whether to say the words, so the colour can never disclose what the words withhold.
    private var showsLiveTyping: Bool {
        guard typingPref, repo.otherTyping || repo.otherRecording || repo.otherSending else { return false }
        if isGroup { return !repo.typingNames.isEmpty || !repo.recordingNames.isEmpty || !repo.sendingNames.isEmpty }
        return !repo.iBlocked
    }

    private var presenceSubtitle: String? {
        // A guest's count comes from the join page's preview (the stand-in has nobody in `users`).
        if let g = guest?.preview {
            // A channel's follow tapped here shows at once (owner 2026-10-30, `pendingDelta`).
            return g.isChannel ? GroupDirectory.followersLine(ChannelCountBias.visitorCount(g.cid, memberCount: g.memberCount, followerCount: g.followerCount))
                               : GroupDirectory.membersLine(g.memberCount)
        }
        // A channel: its followers, never who is typing (only admins write, 2026-10-28).
        if conversation?.isChannel == true { return conversation?.fariinLocked == true ? nil : conversation?.memberCountLabel }
        if isGroup {
            // owner 2026-10-27: no member count on a suspended or disabled group.
            if conversation?.fariinLocked == true { return nil }
            // Show who's typing in the group; otherwise the member count.
            if typingPref, repo.otherTyping, !repo.typingNames.isEmpty {
                let first = repo.typingNames.first ?? "Someone"
                return repo.typingNames.count == 1 ? "\(first) is typing…" : "\(repo.typingNames.count) people typing…"
            }
            // owner 2026-10-27: recording a voice note shows here too, in place of the old bubble.
            if typingPref, repo.otherRecording, !repo.recordingNames.isEmpty {
                let first = repo.recordingNames.first ?? "Someone"
                return repo.recordingNames.count == 1 ? "\(first) is recording…" : "\(repo.recordingNames.count) people recording…"
            }
            // owner 2026-11-14: "Ali is sending a photo…", after typing and recording.
            if typingPref, repo.otherSending, !repo.sendingNames.isEmpty {
                let firsts = repo.sendingNames.map { $0.split(separator: " ").first.map(String.init) ?? $0 }
                return firsts.count == 1 ? "\(firsts[0]) is sending \(repo.sendingWhat)…"
                    : "\(firsts.joined(separator: ", ")) are sending \(repo.sendingWhat)…"
            }
            return conversation?.memberCountLabel
        }
        if repo.iBlocked { return nil }   // blocked: don't reveal their typing/online/last-seen
        if typingPref && repo.otherTyping { return "typing…" }   // reciprocal: only if I share typing
        if typingPref && repo.otherRecording { return "recording…" }
        if typingPref && repo.otherSending { return "sending \(repo.sendingWhat)…" }
        // Reciprocal (my audience isn't "No One") AND their audience allows me (in a chat
        // together we're contacts, so only their "No One" hides it — defense in depth on
        // top of their client not publishing at all).
        // contactOfMine was hardcoded true — "we're in a chat together" — but an EMPTY chat opened
        // from an @handle search is also a chat, so a stranger saw a My-Friends-only last-seen in
        // the header (audit). Ask the same message-history rule the profile page uses.
        if PrivacyPrefs.mine("lastSeen") != .nobody && lastSeenPref,
           PrivacyPrefs.allows(repo.otherPrivacy, "lastSeen",
                               contactOfMine: PrivacyPrefs.isContact(otherUid)) {
            if repo.otherOnline { return "online" }
            if let la = repo.otherLastActive {
                let f = RelativeDateTimeFormatter(); f.unitsStyle = .short
                return "last seen " + f.localizedString(for: la, relativeTo: Date())
            }
        }
        return nil
    }

    private var otherUid: String {
        // Only a 1:1 id ("uidA_uidB") names another person. A group's id has no "_", and it used to
        // come back whole as "the other person": a group just created, opened before its document
        // arrived, showed the 1:1 call buttons for a moment (owner 2026-10-18, build 973).
        let parts = cid.split(separator: "_").map(String.init)
        // App Store screenshot mode: a demo 1:1 ("demo-hooyo") draws its call buttons too.
        if DemoMode.storeShots, DemoMode.isDemoConversation(cid), conversation?.isGroup != true {
            return conversation?.users.first { $0 != me } ?? ""
        }
        guard parts.count == 2 else { return "" }
        return parts.first { $0 != me } ?? ""
    }

    // Cached conversation: resolved once + refreshed only when it changes (onAppear + onChange
    // below), so reading it per render is O(1) instead of an O(n) scan of the whole conversations
    // singleton on every body pass (and a body re-eval on unrelated chats stays cheap).
    /// The "Enter Chat Key" sheet, from the cannot-message and awaiting-reply bars.
    @State private var showPinEntry = false
    /// The one-time "know their Chat Key?" question, the moment a request is sent.
    @State private var showKeyAsk = false
    /// A correct key has just been accepted — see the sheet's success handler (audit U4). Clears
    /// itself; the composer still waits on the conversation's own `accepted`.
    @State private var keyAccepted = false
    /// Owner decision 2026-10-10: they HAVE a Chat Key (server `chatKeyExists`). Only then is "Use
    /// Chat Key" offered anywhere in this chat; false until the server says yes.
    @State private var otherKeyKnown = false
    /// Whether the Chat Key answer is in (cache or server). Until it is, the can't-message bar
    /// waits rather than showing the no-key words and then swapping (owner 2026-10-23).
    @State private var otherKeyResolved = false
    /// owner 2026-10-18: and the admin panel has not hidden the Chat Key (MsgPolicy). Every "Use Chat
    /// Key" door in this chat reads this one value, so hiding the key closes all of them at once.
    private var otherHasKey: Bool { otherKeyKnown && MsgPolicy.shared.chatKeyVisible }
    @HeapState private var cachedConv: Conversation? = nil
    private var conversation: Conversation? { cachedConv }
    // A 1:1 id is two uids joined by "_"; anything else is a group or a channel, even when its
    // conversation is gone from the list (owner 2026-10-29: an unfollowed channel drew as a 1:1).
    private var isGroup: Bool { conversation?.isGroup ?? (!cid.contains("_") && !OfficialChannel.isOfficial(cid)) }
    private var groupMembers: [String] { conversation?.users ?? [] }

    // Extracted from `body` so the type-checker can handle the screen (the inline ForEach
    // with all its closures was too complex as one expression after the header refactor).
    @ViewBuilder
    // Intro card at the top of a group: avatar, name, members,
    // "you created this group", and an Add Members CTA (admins).
    private var groupIntroCard: some View {
        VStack(spacing: 8) {
            AvatarView(name: conversation?.title ?? "Group", photoUrl: conversation?.avatarUrl, size: 72)
            Text(conversation?.title ?? "Group").font(.headline)
            Text(conversation?.memberCountLabel ?? "").font(.caption).foregroundStyle(.secondary)
            if conversation?.createdBy == me {
                Text("You created this group").font(.caption).foregroundStyle(.secondary)
            }
            if (conversation?.adminCan(me, .inviteUsers) ?? false) || (conversation?.membersCanAdd ?? false) {
                Button { showGroupAdd = true } label: {
                    Label("Add Members", systemImage: "person.badge.plus")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 18).padding(.vertical, 9)
                        .background(Color.fariinAction.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 22).padding(.horizontal, 18)
        .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, 36).padding(.top, 14).padding(.bottom, 6)
    }

    // (The old SwiftUI fallback list was deleted 2026-07-11 — the UIKit list is THE list.
    // Its ForEach(Array(repo.items.enumerated())) copied every Message per render and watchdogged
    // build 280 on the main thread.)

    // ONE row builder used by the UIKit list for every row (date/divider/bubble), proxy-free.
    // The per-chat custom bubble colour (local). Reading `.version` registers observation so bubbles
    // re-render live when the colour is changed in the wallpaper sheet.
    private var chatColorSpec: ChatColorSpec? {
        _ = ChatColorStore.shared.version
        // A chat on Auto takes its colour from the wallpaper (2026-09-27), so a wallpaper change must
        // re-render the bubbles too.
        _ = WallpaperStore.shared.version
        return ChatColorStore.shared.color(for: cid)
    }

    @ViewBuilder
    private func rowView(at index: Int, _ msg: Message, jumpTo: @escaping (String) -> Void) -> some View {
        if shouldShowDate(at: index) {
            // Inline day separator: translucent pill. NOT Liquid Glass (user clarified 2026-07-14:
            // only the TOP floating "Today" pill is glass — the in-chat separators keep this look).
            // owner audit 2026-10-06 chat #48: the label comes from the same projected date the
            // separator decision used.
            Text(dateLabel(at: index) ?? dayLabel(msg.createdAt))
                .modifier(ChatNoticePill(dark: dark, onWallpaper: chatHasWallpaper, blur: wallpaperBlur))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
        }
        if msg.id == firstUnreadId { unreadDivider }
        if let pin = msg.pinNotice {
            // reference-style "X pinned …" notice: centered capsule, tap jumps to the pinned message.
            pinNoticeRow(msg, pin, jumpTo: jumpTo).id(msg.id)
        } else if msg.isFeatureMarker && msg.contactCard == nil && msg.locationCard == nil && msg.poll == nil && msg.liveCard == nil {
            // A reserved kulan-…: payload we can't render as a card — either a newer app version's
            // feature OR a malformed known marker. Either way show the system notice, NEVER the raw
            // marker text.
            unsupportedRow(msg).id(msg.id)
        } else if msg.isSystem {
            systemRow(msg).id(msg.id)
        } else if msg.isCall {
            callRow(msg).padding(.top, 8).id(msg.id)
        } else {
            MessageBubble(
                message: msg, isMe: msg.authorId == me, dark: dark, cid: cid,
                onWallpaper: chatHasWallpaper, wallpaperBlur: wallpaperBlur,
                nameFor: { personName($0) },
                avatarFor: { conversation?.photos[$0] },
                onReply: { m in beginReply(to: m) },
                onDelete: { pendingDelete = $0 },   // confirm dialog, not instant
                onCancelSending: { m in cancelMediaSend(m) },
                onTapContact: { uid, name, photo in
                    // "message" on a shared-contact card → open (or create) the chat with that user.
                    guard uid != me else { return }           // your own card → no self-chat
                    guard ChatService.convId(me, uid) != cid else { return }   // already in this chat
                    AppRouter.shared.pendingChatName = name    // so a brand-new chat shows the name/photo,
                    AppRouter.shared.pendingChatPhoto = photo   // not the "Chat" placeholder
                    AppRouter.shared.pendingChatId = ChatService.convId(me, uid)
                    Task { await ChatService.openConversation(uid: uid) }   // 2026-09-24 audit: create it properly
                },
                // OPEN LIKE THE REFERENCE APP: fly only the MEDIA out of its bubble, then reveal the viewer.
                // `.navigationTransition(.zoom)` scaled the ENTIRE cover - black backdrop, header, thumb
                // strip, toolbar - out of the bubble, which is the one thing that never matched the reference app
                // no matter how the timing was tuned. Falls straight through to the plain presentation
                // when there is no live rect or no decoded image to fly, so opening can never be blocked.
                // THE OPEN AND THE CLOSE MUST READ THE SAME GEOMETRY. The close already lands on the
                // bubble's REAL corner radius (MediaDismiss reads MediaOpenRects.cornerRadius);
                // the open was leaving `sourceCornerRadius` at its 14pt default, so media whose bubble
                // has a different radius started the flight at one shape and finished at another. Two
                // directions, two radii, from one registry that already had the right number in it.
                onTapImage: { m in
                    // Scoped key (.chat): All Media and the profile strip register the SAME ids.
                    // Through the gate so a fast re-open right after a close is never swallowed.
                    let key = MediaOpenRects.key(.chat, m.id)
                    MediaOpen.flyOrPresent(
                        imageUrl: m.imageUrl, rectKey: key, clip: MediaOpenRects.clipRect,
                        present: { openChatPhoto(m) })
                    lowerKeysForMedia()
                },
                // ALBUM IMAGES FLY TOO — this was the last media kind opening with no transition at all
                // (user: "make it sure image video multiple swipe swipe images"). It was never a broken
                // animation, it was a missing one: single photos and videos already called `fly`, and
                // album VIDEO tiles reach it through onTapVideo, but album IMAGE tiles went straight to
                // the pager. The geometry was already there and unused — a tile's rect is registered under
                // `"<messageId>-<index>"`, which is exactly the `startId` handed to us here.
                onTapAlbum: { gallery, startId in
                    let key = MediaOpenRects.key(.chat, startId)
                    MediaOpen.flyOrPresent(
                        imageUrl: gallery.first(where: { $0.id == startId })?.imageUrl,
                        rectKey: key, clip: MediaOpenRects.clipRect,
                        present: {
                            MediaPresentGate.present { albumViewer = AlbumViewerWrap(gallery: gallery, startId: startId) }
                        })
                    lowerKeysForMedia()
                },
                onOpenAlbum: { m in albumScreen = m },
                // Video takes the SAME path with its poster - one pipeline for all media, which is also
                // how the reference app does it (they fly a still frame for video, never a layer).
                onTapVideo: { m in
                    let key = MediaOpenRects.key(.chat, m.id)
                    MediaOpen.flyOrPresent(
                        imageUrl: m.thumbUrl, rectKey: key, clip: MediaOpenRects.clipRect,
                        present: { MediaPresentGate.present { viewerVideo = m } })
                    lowerKeysForMedia()
                },
                // 2026-09-24 feature-audit: the bubble's double-tap asks the same `canReact` as the bar.
                onReact: { emoji in
                    guard canReact(repo.items.first(where: { $0.id == msg.id }) ?? msg) else { return }
                    if conversation?.isChannel == true { channelReactTarget = msg; return }   // the channel's picker
                    sendReaction(messageId: msg.id, emoji: emoji, toAuthor: msg.authorId)
                },
                onPin: { m in togglePin(m) },
                onForward: { forwardIsQuote = false; forwardTarget = $0 },
                // THE SELECTION BLUR, THIRD PASS — the first two were real but incomplete. Entering
                // selection reloads every visible cell; a context menu dismisses by animating its lifted
                // preview back INTO the source cell; reload that cell mid-flight and the system's
                // full-screen blur backdrop is stranded (user screenshot: sharp preview at top, blur
                // everywhere, selection chrome up). The UIKit-menu path waits on its animator. SwiftUI
                // menus give no animator, and the previous fix here — a blind 0.35s delay before the
                // flip — was both too short for a big album preview's dismissal spring AND ungated: at
                // 0.35s the reload landed no matter what was still animating.
                //
                // Now the action ARMS A GATE instead of guessing a delay: menuActionTick tells the list
                // controller "a SwiftUI menu is dismissing right now", canLandLoad holds every reload
                // inside that window, and the deferred selection flip lands through settleFlush the
                // moment it closes. The state flip itself is immediate again, so the selection toolbar
                // appears instantly — only the CELL reload waits, which is exactly the UIKit path's order.
                onSelect: { m in
                    menuActionTick += 1
                    setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
                },
                onInfo: { infoTarget = MessageRef(id: $0.id) },
                onEdit: { m in
                    withAnimation(.easeInOut(duration: 0.2)) { editingMessage = m; replyingTo = nil }
                    ComposerFormat.setPrefill(m.text, bold: m.boldRanges)   // the post's bold comes with it
                    input = m.text
                    mentionMap = [:]   // a stale pick from before must not resurface (audit)
                    inputFocused = true
                },
                onReactMore: { morePickerTarget = $0 },
                onConfirmLink: { WebLink.open($0) },   // owner 2026-10-13: no "Open link?", straight in
                onUserNotFound: { tappedUserNotFound = true },
                isGroup: isGroup,
                onTapReactions: {
                    if conversation?.isChannel == true { channelReactTarget = msg } else { reactorsTarget = MessageRef(id: msg.id) }
                },
                onTapSender: { uid in
                    if uid == cid { return }   // the channel's own name: nothing (owner 2026-11-07)
                    tappedMember = GroupInfoView.MemberAction(
                        id: uid, name: personName(uid), isAdmin: conversation?.isAdmin(uid) ?? false)
                },
                onOpenFile: { m in openFile(m) },
                onSaveImage: { m in Task { await saveImageToPhotos(m) } },
                canPin: !isGroup || (conversation?.adminCan(me, .pinMessages) ?? false),
                isPinned: repo.pinnedMessageIds.contains(msg.id),
                restricted: iAmMuted,
                onResend: { m in failedActionTarget = m },   // 2026-09-24 decision D14: ask first
                onJumpTo: { id in jumpTo(id) },
                resolveReplyOriginal: { id in loadedMessage(id: id) },   // owner audit 2026-10-06 chat #45
                replyOriginalGone: quotedOriginalGone(msg),   // audit H5
                onTapStory: { id, author, anchor in openStory(id, author, anchorId: anchor) },
                storyQuoteOpens: true,
                isHighlighted: msg.id == highlightId,
                searchTerm: searchActive ? searchTerm : "",
                isFirstInCluster: isFirstInCluster(at: index),
                isLastInCluster: isLastInCluster(at: index),
                // A message their block held keeps one tick (`Message.held`).
                otherLastRead: (msg.authorId == me && !repo.iBlocked && !msg.held) ? repo.otherLastReadMillis : 0,
                otherDelivered: (msg.authorId == me && !repo.iBlocked && !msg.held) ? repo.otherDeliveredMillis : 0,
                chatColor: chatColorSpec,
                isViewedOnce: msg.viewOnce && (viewedOnceTick >= 0) && ViewedOnce.contains(msg.id),
                editPending: editPendingIds.contains(msg.id)   // 2026-09-24 feature-audit
            )
            .equatable()
            .padding(.top, topGap(at: index))
            .id(msg.id)
            // NOT a bare `.onAppear`: the off-screen sizer renders this same view to measure it, and
            // SwiftUI fires onAppear there too — so measuring a row used to tell the app it was on
            // screen, and the persisted "where I left off" became a row nobody was looking at. See
            // `RowVisibilityReporter`.
            .modifier(RowVisibilityReporter(
                onVisible: { visibleRows.ids.insert(msg.id); schedulePersistScrollPosition() },
                onHidden: { visibleRows.ids.remove(msg.id) }))
            .transition(.identity)
            .modifier(SelectableRow(selecting: selecting, wasSelecting: wasSelecting,
                                    selected: selectedIds.contains(msg.id),
                                    incoming: msg.authorId != me || conversation?.isChannel == true,
                                    tint: selectionTint, onWallpaper: chatHasWallpaper,
                                    onToggle: { toggleSelect(msg.id) }))
        }
    }

    // The scrolling list itself — the UIKit list when the flag is on, else the
    // SwiftUI ScrollView. Extracted so threadScroll's builder stays under the type-checker limit.
    @ViewBuilder
    private func listContainer(_ proxy: ScrollViewProxy) -> some View {
        // The floating date pill is drawn + updated inside the UIKit list now (no SwiftUI overlay, no
        // topVisibleId round-trip). listContainer is just the list body.
        listBody(proxy)
    }

    // The UIKit list is THE list (user decision 2026-07-11: "completely use this").
    // The old SwiftUI fallback — and its main-thread Message-array copy that watchdogged build 280 —
    // is gone along with the Settings toggle.
    @ViewBuilder private func listBody(_ proxy: ScrollViewProxy) -> some View {
        nativeList
            .contentShape(Rectangle())
            // Tap anywhere on the conversation → dismiss the keyboard. This gesture
            // lived on the deleted SwiftUI fallback list; simultaneous so bubble taps still work.
            //
            // …but SIMULTANEOUS means it also fires when the tap was meant for something inside a
            // bubble, which is why tapping a reply quote with the keyboard up both jumped AND closed
            // the keyboard (user: it must work and not close the keyboard, like the reference app). The dismissal
            // is therefore DEFERRED by one runloop turn and cancellable: anything that handles a tap
            // itself and wants the keyboard kept (the quote jump) clears the flag in the same event,
            // and because the cancel and the dismissal cannot race — the dismissal runs strictly after
            // both gestures have fired — the order SwiftUI happens to deliver them in does not matter.
            //
            // RESTORED VERBATIM FROM 399 (owner's A/B verdict, builds 408-411): the UIKit backgroundTap
            // replacement made the keyboard feel wrong even with its instant-close gate. This is the
            // version whose feel he calls good; do not swap it out again without a device A/B.
            .simultaneousGesture(
                TapGesture().onEnded {
                    pendingKeyboardDismiss = true
                    DispatchQueue.main.async {
                        guard pendingKeyboardDismiss else { return }
                        pendingKeyboardDismiss = false
                        // ⛔ A TAP ON THE COMPOSER IS NOT A TAP ON THE CONVERSATION — his report,
                        // 2026-08-27: tapping the field to get Paste closed the keyboard. This
                        // gesture hears the whole screen, bar included; the SwiftUI bar used to eat
                        // its own taps before this fired, and the UIKit bar does not. The bar
                        // stamps `composerTouch` from `hitTest` on every touch it receives, so a
                        // fresh stamp here means the tap was the bar's, and the conversation was
                        // never tapped at all.
                        guard Date().timeIntervalSince(composerTouch.last) > 0.4 else { return }
                        // ⛔ AND A TAP ON A VOICE NOTE'S CONTROLS IS NOT A TAP ON THE CONVERSATION
                        // EITHER — his report: keyboard up, tap Play or the 1× pill, keyboard closes.
                        // Same shape as the composer above, same remedy, and see the note on
                        // `VoiceBubbleView.controlTouch` for why it is neither the audio session nor
                        // the player that was closing it.
                        guard Date().timeIntervalSince(VoiceBubbleView.controlTouch.last) > 0.4 else { return }
                        // ⛔ AND THE FINGER LIFTING OFF A LONG PRESS IS NOT A TAP EITHER — owner,
                        // 2026-09-29: "keyboard open, I try to react, the keyboard closes by itself".
                        // The menu opens above the keyboard and keeps it (build 793), but this gesture
                        // also ends when the finger that long-pressed lets go, with the menu already
                        // on screen, and it closed the keyboard under the reaction bar. While a
                        // message menu is showing, nothing here counts as a tap on the conversation.
                        guard CMOverlay.current == nil else { return }
                        // …and the lift of a press that did NOT open a menu (let go during the 0.2s
                        // squeeze) is still a press, not a tap: stamped by the press itself.
                        guard Date().timeIntervalSince(MessagePressStamp.last) > 0.4 else { return }
                        // …and a tap ON a bubble, mine or theirs, keeps the keyboard (owner,
                        // 2026-09-29): only the empty area, or dragging the list down, closes it.
                        guard Date().timeIntervalSince(MessageBubbleTouch.last) > 0.4 else { return }
                        inputFocused = false
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                        to: nil, from: nil, for: nil)
                    }
                }
            )
            // Scrolled back down to the newest message → the missed messages are now seen: clear the
            // away-counter and send the (throttled) read receipt.
            .onChange(of: isAtBottom) { _, atBottom in
                if atBottom {
                    let hadNew = newWhileAway > 0
                    newWhileAway = 0
                    if !repo.iBlocked, !quiet {
                        ChatService.markReadThrottled(cid)
                        // Mirror the arrival path: zero the stored counter the moment these are seen,
                        // so the badge is right even if the app dies before onDisappear.
                        // owner audit 2026-10-06 chat #74: but not as a billed write on every flip
                        // when there is nothing to clear. Skipped only when nothing arrived while away
                        // AND the list's own copy of the counter is already 0 with no unread mark;
                        // a chat missing from the list still writes, as before.
                        if hadNew || cachedConv?.hasUnreadMark(me) != false {
                            Task { await ChatService.resetUnread(cid) }
                        }
                    }
                }
            }
            // ⛔ NO "WHO IS ASKING" CARD UNDER THE HEADER — owner 2026-10-12: on a message request it
            // drew the name and avatar a second time under the header (its avatar slid up beneath
            // the bar) and its top inset left a black band over the conversation. Removed with its
            // inset; the header already names the person and the bottom bar asks Accept / Delete.
    }

    // Per-row CONTENT signature (what a bubble actually renders): text, edited, send state, reactions,
    // read tick, pinned, album count. The native list reconfigures a visible row ONLY when its signature
    // changes — so the constant presence/typing/read re-renders of ThreadView's body don't reconfigure
    // (re-render) every visible bubble = no flashing.
    // Per-emission signature cache (the reference app's one-producer discipline): the BASE signatures are computed
    // once per repo emission / read-cutoff / pin change and reused across every SwiftUI body re-run —
    // the old computed property re-hashed every message's text on EVERY body run (typing flags, presence
    // dots, keyboard focus…), pure churn during exactly the moments that need main-thread headroom.
    // A plain class box: not observed state, mutating it never re-runs the body.
    private final class SignatureCache {
        var key = ""
        var base: [String: String] = [:]
        // The DECORATED set (selection + highlight suffixes) memoised on its own key. Without this, the
        // slow path below rebuilt a full copy of the dictionary — one string concatenation per loaded
        // message — on EVERY body run for as long as selection mode was open or a jump flash was up.
        // The body re-runs on typing flags, presence, read receipts and keyboard focus, so in a long
        // conversation that was thousands of pointless string builds a second during exactly the two
        // interactions that need the main thread most: dragging through selection, and the moment after
        // a jump lands.
        var decoratedKey = ""
        var decorated: [String: String] = [:]
    }
    @State private var sigCache = SignatureCache()

    private var rowSignatures: [String: String] {
        let readCutoff = repo.otherLastReadMillis
        let pins = repo.pinnedMessageIds
        // Audit M3: the active search term must be a signature input — visible rows never repainted
        // their in-text match highlight as the query changed (only the jumped-to row, via highlightId).
        let term = searchActive ? searchTerm : ""
        // Audit M2: viewedOnceTick keys the cache so consuming a view-once photo repaints its bubble.
        // Chat colour: a live colour change flips a row's route (UIKit default-colour cell ⇄
        // colour-capable SwiftUI cell). It changes no message content, so without it in the
        // signature the route-flip reload never fires and the colour didn't apply until you
        // left and re-opened the chat (user report). Putting it in every row's signature makes
        // the existing contentChanged→splitByRouteFlip→reloadItems path swap the cells live.
        let colorTok = chatColorSpec?.stored ?? "-"
        // Wallpaper: the SAME shape of bug as the chat colour above, and it has to be caught the same
        // way. Applying or removing a wallpaper changes what surface an INCOMING bubble draws (flat
        // colour ⇄ blur material) while changing no message content at all, so without it here the
        // picture would land under bubbles still painting themselves flat, and they would only
        // correct themselves as scrolling recycled them — the "it fixes itself if I leave and come
        // back" report. One bool for the whole chat, not per row.
        let wallTok = "\(chatHasWallpaper):\(wallpaperBlur?.id ?? 0)"
        // EVERY value rowView reads eagerly must be in this key, or hosted cells keep stale content
        // (the class of bug that produced the frozen bubble corners). Added:
        //   dark          - SwiftUI bubbles baked the palette in, so flipping Dark Mode left received
        //                   bubbles light-grey while UIKit text cells adapted instantly = mixed palette.
        //   firstUnreadId - the unread divider changes a row's content AND its height by ~33pt.
        //   iBlocked      - read state is forced to 0 when blocked; the uikit model cache already keyed
        //                   on this, the SwiftUI side did not, so ticks disagreed between row types.
        // storiesVersion: a quoted story dying (deleted or expired) changes a story-reply row's
        // CONTENT AND HEIGHT (140pt card → one line of text), and height only updates through the
        // signature path. Reading it here also makes the body observe story changes at all.
        let storiesRepo = StoriesRepository.shared
        // owner audit 2026-10-06 chat #84: the delivered cutoff is read by the hosted row (the single to
        // double tick) exactly like the read cutoff, so it keys this cache and sits in each row's value.
        let deliveredCutoff = repo.otherDeliveredMillis
        // owner audit 2026-10-06 chat #73: group sender names are read while building a row too.
        // owner 2026-10-18: and their Role chips, which widen the name band (a height-free, width change).
        let nameTok = isGroup ? "\(conversation?.names.hashValue ?? 0):\(conversation?.roles.hashValue ?? 0)" : "-"
        // owner audit 2026-10-06 chat #45: grouping and date facts from the one-pass cache.
        let geo = rowGeometry
        // The open Restricted chat request grows Reject / Accept buttons, a HEIGHT change on one row.
        let liveRequest = liveRestrictRequestId
        // A channel's reactions (2026-10-29): my picks live apart from the posts, so they key too.
        let chanRx = conversation?.isChannel == true
        let chanTok = chanRx ? "\(ChannelFollows.shared.myReactions[cid]?.hashValue ?? 0):\(ChannelFollows.shared.pendingReactions[cid]?.hashValue ?? 0):\(ChannelFollows.shared.countOverrides[cid]?.count ?? 0):\(channelReactOn)\(channelCanReact)" : "-"
        // LIVE LOCATION (owner 2026-11-14: Stop stayed after he stopped): the card's line and its
        // Stop button come from liveDocs + liveNow, which nothing here keyed on, so an ended share
        // never redrew. In the key AND in the live row's value (the rule below).
        let liveKey = liveDocs.isEmpty && !repo.items.contains(where: { $0.liveCard != nil }) ? "-"
            : "\(liveDocs.map { "\($0.key)\($0.value.ended)\($0.value.until.timeIntervalSince1970)" }.sorted().joined(separator: ",")):\(Int(liveNow.timeIntervalSince1970 / 60))"
        let key = "\(liveKey)|\(chanTok)|\(CallService.shared.calleeRinging)|\(repo.itemsVersion)|\(readCutoff)|\(deliveredCutoff)|\(dayTick)|\(nameTok)|\(pins.joined(separator: ","))|\(viewedOnceTick)|\(hiddenTick)|\(groupCardTick)|\(term)|\(colorTok)|\(wallTok)|\(dark)|\(firstUnreadId ?? "-")|\(repo.iBlocked)|\(storiesRepo.storiesVersion)|\(editPendingIds.hashValue)|\(liveRequest ?? "-")|\(conversation?.repliesOff == true)|\(conversation?.bubbleStylesOff == true)|\(conversation?.quotesOff == true)"   // 2026-09-24 feature-audit: edit clock; replies switch 2026-11-06; quotes switch 2026-11-10
        if sigCache.key != key {
            var out: [String: String] = [:]
            out.reserveCapacity(repo.items.count)
            let now = Date()   // the builder's own clamp, `min(createdAt, Date())`, for the time token
            for (i, m) in repo.items.enumerated() {
                let g = i < geo.count ? geo[i] : RowGeometry(showDate: true, first: true, last: true, gap: 0, dateLabel: nil)
                // CLUSTER GEOMETRY BELONGS IN THE SIGNATURE. The corner radii and top gap are read
                // EAGERLY when a row view is built (rowView passes isFirstInCluster/isLastInCluster and
                // applies topGap) and then frozen into the cell's UIHostingConfiguration. A hosted cell
                // is only rebuilt when its signature changes — so when a new message arrived, the row
                // ABOVE it kept the geometry it had when it was still the last row: full 18pt corners,
                // ungrouped. Confirmed plain text hid the bug because it routes to a UIKit cell, and
                // repaintUikitCells pushes fresh radii onto those on every update; SwiftUI-hosted rows
                // (every PENDING message, plus media/reply/reaction rows) have no such self-heal, which
                // is exactly why the user saw it only on 0-mark bubbles.
                //
                // owner audit 2026-10-06 chat #32: AND THE DATE PILL AND THE TOP GAP, the same rule a
                // sixth time. Paging older history in gives the old first row a same-day predecessor:
                // it loses its pill and takes a different gap while its two cluster flags often stay
                // the same, so its signature did not move and the cell kept the pill in a shorter frame.
                let cluster = "\(g.first)\(g.last)|\(g.dateLabel ?? "-")|\(g.gap)"
                var reactions = m.reactions.isEmpty ? "" : m.reactions.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: ",")
                if chanRx {   // a channel post: its counts, my pick, and whether reactions are on (2026-10-29)
                    // The counts as DRAWN (the server's answer while the post catches up), so the row
                    // rebuilds when the override starts and when it gives way to the post.
                    reactions += "|" + ChannelFollows.shared.displayCounts(cid, m.id, post: m.reactionCounts)
                        .map { "\($0.key)\($0.value)" }.sorted().joined(separator: ",")
                        + "|\(ChannelFollows.shared.myReaction(cid, m.id) ?? "")|\(channelReactOn)\(channelCanReact)"
                }
                // Ticks: the same gate rowView applies before it hands the cutoffs over (mine, not
                // blocked, not held), so a row's value moves exactly when its drawn tick can.
                let ticks = m.authorId == me && !repo.iBlocked && !m.held
                let read = ticks && readCutoff >= m.createdAt.timeIntervalSince1970 * 1000
                let delivered = ticks && deliveredCutoff >= m.createdAt.timeIntervalSince1970 * 1000   // chat #84
                // View-once consumption (audit M2), the bubble flips to "Opened" only via reconfigure.
                // `consumed` is the other side's open, which is what the sender's bubble shows.
                let once = m.viewOnce ? "\(ViewedOnce.contains(m.id))\(m.consumed)" : "-"
                // Search match (audit M3) — matching rows re-render their term highlight per keystroke.
                let match = term.isEmpty ? "-" : (m.text.localizedCaseInsensitiveContains(term) ? "M\(term.hashValue)" : "-")
                // Story-reply rows: the card ⇄ "Story unavailable" flip must reconfigure AND
                // re-measure the row (same availability rule as storyReplyExpired).
                let story: String = {
                    guard let r = m.replyTo, r.isStatus else { return "-" }
                    return storiesRepo.didLoad && !storiesRepo.hasLive(storyId: r.id, author: r.authorId) ? "G" : "L"
                }()
                // DELETED must be here for the same reason it must be in ThreadRepository.changeSig:
                // a tombstone on uncaptioned media changes NO other field this string reads (text ""
                // before and after, no reactions, no album), so the row never reconfigured and the
                // photo stayed on screen until a neighbour change repainted it — which read as the
                // delete landing on the PREVIOUS message instead of the one just picked.
                //
                // AND THE UNREAD DIVIDER, for the third instance of that exact mistake. `firstUnreadId`
                // was in the cache KEY above, so changing it rebuilt this whole dictionary — but every
                // row computed the SAME string it had before, because nothing else about the message
                // changed. The list reconfigures a row only when its signature differs, so the row that
                // gained a 33pt "Unread Messages" header was never re-measured and the rows after it
                // were laid out over the top of it. That is the overlapping the owner photographed:
                // bubbles and images stacked on each other around the divider.
                //
                // Being in the key is not the same as being in the value. The key decides WHETHER to
                // recompute; only the value can say WHICH row changed.
                let unread = m.id == firstUnreadId ? "U1" : "U0"
                // Live call rows mutate in place (ringing → ongoing → final, duration, voice→video
                // upgrade) and change no other field this string reads — same rule as `deleted`.
                let call = m.isCall ? "\(m.callOutcome ?? "-"):\(m.callDuration ?? -1):\(m.callVideo):\(CallService.shared.calleeRinging)" : "-"
                // DARK, and this is the FOURTH instance of the key-vs-value mistake named above.
                // `dark` has been in the KEY since the mixed-palette fix, which recomputes this whole
                // dictionary on a theme flip — but every row then produced the SAME string as before,
                // so nothing reconfigured and hosted cells kept the `dark` they were BUILT with.
                //
                // A SwiftUI bubble bakes it: `dark ? .white : .black` is resolved when the view value
                // is made, unlike `.primary`, which re-resolves against the environment on its own.
                // That is exactly the split the owner photographed — the call bubble's `.primary`
                // title went white in dark mode while the message text beside it stayed BLACK, in the
                // same screenshot. It also left incoming bubbles on `Material.thin` where dark mode
                // asks for `.ultraThin`, so the surface was too heavy as well as the text unreadable.
                //
                // The UIKit text cells never showed it: they carry dynamic UIColors and re-resolve on
                // `registerForTraitChanges`. So the bug only appears in a chat with a custom chat
                // colour, because `chatColorSpec == nil` in the UIKit route guard sends EVERY row to
                // SwiftUI there. That is why it hid for months.
                // Which album tiles are hidden "for me" is part of the row's VALUE: hiding one re-solves
                // the mosaic to a different height, and a signature that did not change meant a layout
                // frame that did not change either. (`hiddenTick` in the key is what makes this
                // recompute at all; this token is what makes the right row differ.)
                // The Replies / Quotes bar (owner 2026-11-06): its counts and the channel's replies switch.
                let chanRepliesOff = conversation?.repliesOff == true
                // The quotes switch takes the "N Quotes" part off every post's bar, and with no
                // replies the whole bar (MessageRowModelBuilder.postBar): a height change the row
                // models already key on, so the rows' values must move with it too (2026-11-10).
                let quotesTok = conversation?.quotesOff == true ? "Q0" : "Q1"
                let hiddenTiles = m.album.isEmpty ? "-"
                    : (0..<m.album.count).filter { HiddenMessages.isHidden("\(m.id)-\($0)") }.map(String.init).joined(separator: ",")
                // ⛔ WHAT THE FOOTER AND THE MEDIA FRAME ARE MADE FROM — owner 2026-10-21, the same
                // key-vs-value rule a seventh time. A row is re-measured only when this string moves,
                // and three height inputs were not in it:
                //   time  - the shortened time text changes only with the minute, so the minute IS the
                //           token (cheap, no formatter per row). "9:59" -> "10:00" is one character
                //           wider and can wrap the footer; a pending row taking its server stamp moves it.
                //   media - the picture's pixel size sets the bubble's aspect, and it can arrive after
                //           the row (an upload finishing, an album tile's size).
                //   link  - a link card arriving (or its image) adds a whole card to the row.
                let timeTok: Int = Int(min(m.createdAt, now).timeIntervalSince1970 / 60)
                var mediaTok: String = "\(m.width ?? 0)x\(m.height ?? 0)"
                if !m.album.isEmpty {
                    mediaTok += ":" + m.album.map { "\($0.width)x\($0.height)" }.joined(separator: ",")
                }
                if !m.albumSizes.isEmpty { mediaTok += ":\(m.albumSizes.hashValue)" }
                var linkTok: String = "-"
                if let lp = m.linkPreview {
                    linkTok = "L\(lp.imageUrl != nil ? 1 : 0):\(lp.title.hashValue):\(lp.desc.hashValue)"
                    // A group card draws the server's live answer, not only the copy it carries.
                    if lp.url.contains("fariin.com") { linkTok += ":" + LiveGroupCard.token(lp.url) }
                }
                // A quoted channel post draws the server's answer (QuoteStore), so that is its token.
                if let q = m.quoteId { linkTok += ":Q" + QuoteStore.shared.token(q) }
                // A quoted original found deleted turns the quote's words into "This message was
                // deleted" (audit H5), and nothing else on this row moves when that happens.
                if let r = m.replyTo, !r.isStatus, repo.quoteOriginalDeleted(r.id) { linkTok += ":QD" }
                // Same for an original sealed before this phone's keys (owner 2026-11-10).
                if let r = m.replyTo, !r.isStatus, repo.isFromBeforeThisDevice(id: r.id) { linkTok += ":QO" }
                // Bold spans: an edit may change only them.
                if let b = m.boldSpans { linkTok += ":B\(b.hashValue)" }
                // Live location card: running or ended, and the minutes-left text.
                if let live = m.liveCard {
                    let running = LiveDocState.running(card: live.until, doc: liveDocs[m.authorId], now: liveNow)
                    linkTok += running ? ":LV\(Int(live.until.timeIntervalSince(liveNow) / 60))" : ":LX"
                }
                out[m.rowId] = "\(timeTok)|\(mediaTok)|\(linkTok)|\(m.text.hashValue)|\(m.edited)|\(m.deleted)|\(String(describing: m.sendState))|\(read)|\(delivered)|\(pins.contains(m.id))|\(reactions)|\(m.album.count)|\(hiddenTiles)|\(once)|\(match)|\(colorTok)|\(wallTok)|\(dark)|\(cluster)|\(story)|\(unread)|\(call)|\(m.uploading)|\(m.audioUrl?.isEmpty == false)|\(editPendingIds.contains(m.id))|\(m.expiresAt?.timeIntervalSince1970 ?? 0)|\(nameTok)|\(m.isRestrictRequest && m.id == liveRequest)|\(m.views)|\(m.quoteCount)|\(m.quoteFaces.hashValue)|\(m.replyCount)|\(m.replyFaces.hashValue)|\(m.repliesOff(channelDefault: chanRepliesOff))|\(quotesTok)"   // 2026-09-24 feature-audit; expiresAt 2026-09-28 (the timer ring appeared only on rows a reaction happened to redraw)
            }
            sigCache.key = key
            sigCache.base = out
        }
        // Fast path (the overwhelmingly common state): no selection, no highlight → the cached base IS
        // the signature set. The suffixes below exist because:
        //  • SELECTION must be in the signature: the row renders a checkbox (and dims) in select mode —
        //    without it the visible rows never reconfigured and checkboxes were missing (308 bug).
        //  • HIGHLIGHT must be in the signature: the jump-to flash renders via isHighlighted — without a
        //    signature change the target row never reconfigured (the "jump didn't work" bug).
        // ⚠️ `wasSelecting` IS PART OF THIS QUESTION. The row still draws a selection lane on the
        // pass after the exit, so the fast path is only safe once BOTH flags are down. Reading
        // `selecting` alone sent the slide-out pass down the base path, where its signature matched
        // the one before selection ever opened and no row was reconfigured.
        if !selecting && !wasSelecting && highlightId == nil { return sigCache.base }
        // Only the SELECTED ids and the highlighted id can change a decorated value, so they are the whole
        // key. `selectedIds` is hashed rather than joined: Set's hashValue is order-independent and does
        // not allocate, and this runs on the body path.
        let decoratedKey = "\(key)|\(selecting)|\(wasSelecting)|\(selectedIds.count)|\(selectedIds.hashValue)|\(highlightId ?? "-")"
        if sigCache.decoratedKey == decoratedKey { return sigCache.decorated }
        var out = sigCache.base
        for m in repo.items {
            let sel = selecting ? (selectedIds.contains(m.id) ? "S1" : "S0") : (wasSelecting ? "SW" : "S-")
            let hl = m.id == highlightId ? "H1" : "H0"
            out[m.rowId] = (out[m.rowId] ?? "") + "|\(sel)|\(hl)"
        }
        sigCache.decoratedKey = decoratedKey
        sigCache.decorated = out
        return out
    }

    // UIKit bubble migration (stage 1): resolve a NATIVE model for a message the UIKit path fully supports —
    // plain 1:1 delivered text, default bubble color, no adornments. Any special case returns nil and the
    // message keeps its SwiftUI cell, so no feature is lost while the surface is progressively migrated.
    // ROUND 2 (2026-07-14, after the 325 field failure): ON again, with the failure covered by
    // construction. In 325, read ticks on uikit rows did not refresh on device even though the
    // diffable reconfigure chain reads correct — so uikit cells no longer DEPEND on that chain for
    // repaints: every SwiftUI update also pushes geometry-neutral model changes (ticks/time) straight
    // onto the visible cells (repaintUikitCells → repaintIfMetaChanged, soft cross-dissolve matching
    // the SwiftUI tick fade). Height-changing updates still ride the measured reconfigure/reload path.
    private static let useUIKitBubbles = true

    // Per-emission cache of the UIKit-routable models (same discipline as the signature cache): resolved
    // once per data/read/highlight change, NOT on every body run.
    private final class UikitModelCache {
        var key = ""
        var models: [String: MessageRowModel] = [:]
        // Bumped only when the models are actually rebuilt. The list uses it to skip its direct repaint
        // pass entirely when nothing can have changed — see `uikitModelsVersion` at the call site.
        var version = 0
        /// The chat-wide half of the key the rows below were built under (perf audit L4/E3).
        var ctxKey = ""
        /// Each row's inputs next to the model they produced, for the rows whose model depends on
        /// nothing else (see `uikitRowProbe`).
        var rows: [String: UikitRowMemo] = [:]
    }

    /// ⛔ ONLY THE ROWS WHOSE MESSAGE CHANGED ARE BUILT AGAIN (perf audit L4/E3, the reference app's
    /// way: its list updates only the items whose entry changed). A new message, a read tick, the
    /// disappearing-message sweep every 15 s, a search keystroke or a highlight used to rebuild the
    /// model of every loaded row. Now, while the chat-wide half of the key is unchanged, a row whose
    /// own inputs (`UikitRowProbe`) are equal to last time keeps its model. Anything chat-wide that
    /// changes (theme, colour, wallpaper, names, roles, stories, the other caches' ticks, selection
    /// mode) still rebuilds every row, exactly as before.
    final class UikitRowProbe: Equatable {
        let msg: Message
        let geo: RowGeometry
        let read: Bool, delivered: Bool, selected: Bool, highlighted: Bool
        let term: String
        let orig: Message?
        let quoteFlags: Int
        let name: String?, avatar: String?, verified: Bool
        init(msg: Message, geo: RowGeometry, read: Bool, delivered: Bool, selected: Bool, highlighted: Bool,
             term: String, orig: Message?, quoteFlags: Int, name: String?, avatar: String?, verified: Bool) {
            self.msg = msg; self.geo = geo; self.read = read; self.delivered = delivered
            self.selected = selected; self.highlighted = highlighted; self.term = term; self.orig = orig
            self.quoteFlags = quoteFlags; self.name = name; self.avatar = avatar; self.verified = verified
        }
        static func == (a: UikitRowProbe, b: UikitRowProbe) -> Bool {
            a.read == b.read && a.delivered == b.delivered && a.selected == b.selected
                && a.highlighted == b.highlighted && a.quoteFlags == b.quoteFlags && a.verified == b.verified
                && a.geo == b.geo && a.term == b.term && a.name == b.name && a.avatar == b.avatar
                && a.msg == b.msg && a.orig == b.orig
        }
    }
    struct UikitRowMemo {
        var probe: UikitRowProbe
        var model: MessageRowModel
    }
    @State private var uikitModelCache = UikitModelCache()

    private var uikitModels: [String: MessageRowModel] {
        // ⛔ PHASE 1 OF THE FULL UIKIT MIGRATION. The old gate refused a whole CHAT the moment it was
        // a group, was in selection mode, had a custom colour or had search open — every row in it
        // went to SwiftUI. The UIKit rows draw all four now, so the gate is per-MESSAGE only:
        // `MessageRowModelBuilder.canRender` decides, and it is the one place that decides.
        guard Self.useUIKitBubbles else { return [:] }
        // ⛔ BUILD 974 CRASH (owner's .ips, 2026-10-18): a STACK OVERFLOW on the main thread, here,
        // under SwiftUI's deep body stack ("Could not determine thread index for stack guard region",
        // in type metadata lookup). This getter held the 30-value key AND the row context with all its
        // closures in ONE frame, and the 10-18 additions tipped it over. Each half is its own
        // never-inlined function now, so the key's frame is gone before the rebuild's is made.
        let key = uikitModelsKey()
        if uikitModelCache.key == key { return uikitModelCache.models }
        return rebuildUikitModels(key: key)
    }

    @inline(never) private func uikitModelsKey() -> String {
        // Audit M5: iBlocked and the read-receipts pref feed the tick, so they must key the cache —
        // toggling the pref (or a block-state change) left uikit rows showing stale ticks.
        // The wallpaper and its blurred picture are INSIDE the model (`onWallpaper`, `wallpaperBlur`),
        // so they must key this cache or a wallpaper applied while the chat is open hands every
        // UIKit text row a model that still says "no wallpaper" until the chat is reopened.
        // ⛔ `dark` BELONGS HERE AND WAS MISSING — the other half of his 2026-08-24 light/dark report.
        // With a wallpaper the blur id below happens to cover it, because a theme flip renders a new
        // picture and the id moves. WITHOUT one there is no blur, the id is a constant 0, and not one
        // other value in this key knows the theme changed — so every UIKit row kept the model it was
        // built with, and `uikitModelsVersion` never moved either, which also skipped the belt-and-
        // braces repaint at the call site. Two safety nets, both keyed on the same stale number.
        //
        // ⚠️ This is the fifth time this exact mistake has been found in this file's caches. The rule
        // it keeps breaking: if a value is READ while building a row, it has to be in the key that
        // decides whether that row is rebuilt — a picture cannot be the proxy for a theme.
        // ⚠️ EVERY VALUE READ WHILE BUILDING A ROW HAS TO BE IN THIS KEY. The file's own note says
        // this mistake has been found five times; the four values added on this pass are the four
        // states the old gate used to dodge by refusing the whole chat — `selecting`, the selection
        // SET, the chat colour and the search term — plus `firstUnreadId`, which draws the divider,
        // and the group roster's version, which draws sender names and avatars.
        let storiesRepo = StoriesRepository.shared
        // ⛔ BUILT ONE PIECE AT A TIME (crash report, build 1073: "Thread stack size exceeded" in
        // this function). One array literal of ~40 interpolated strings made a stack frame big
        // enough to overflow inside SwiftUI's deep update; appending keeps the frame small. Every
        // value the rows read is still here, the same list, the same order.
        var k = ""
        k.reserveCapacity(512)
        func add(_ v: String) { k += v; k += "|" }
        // ⛔ TWO HALVES (perf audit L4/E3). Before the "§": what each row can answer for itself
        // (`UikitRowProbe`), so a change there rebuilds only the rows it touches. After it: what is
        // the same for every row, so a change there rebuilds them all. Nothing was taken out.
        add("\(repo.itemsVersion)"); add("\(repo.otherLastReadMillis)"); add("\(repo.otherDeliveredMillis)")
        add(highlightId ?? "-")
        // Hashed, not joined: Set's hashValue is order-independent and does not allocate.
        add("\(selectedIds.count):\(selectedIds.hashValue)")
        add(searchActive ? searchTerm : "")
        add("\(repo.expiryTick)")
        k += "§"
        add("\(repo.iBlocked)"); add("\(readReceiptsOn)"); add("\(dark)")
        add("\(chatHasWallpaper):\(wallpaperBlur?.id ?? 0)")
        add("\(selecting)"); add("\(wasSelecting)")
        add(chatColorSpec?.stored ?? "-"); add(firstUnreadId ?? "-")
        add("\(isGroup)"); add("\(groupMembers.count)")
        // storiesVersion / didLoad (a story reply's card), hiddenTick (album tiles hidden for me),
        // viewedOnceTick (the view-once pill), expiryTick (the countdown).
        add("\(storiesRepo.storiesVersion)"); add("\(storiesRepo.didLoad)"); add("\(hiddenTick)")
        add("\(viewedOnceTick)")
        add("\(conversation?.repliesOff == true)|\(conversation?.quotesOff == true)")   // the channel's replies switch moves every post's bar (2026-11-06)
        add("\(conversation?.bubbleStylesOff == true)")   // the group's Bubble styles switch (2026-11-07)
        add("\(groupCardTick)")   // a group invite card's live answer (`LiveGroupCard`)
        // An edit waiting for the server draws the sending clock; the chat's timer draws its icon.
        add("\(editPendingIds.count):\(editPendingIds.hashValue)")
        add("\(conversation?.disappearSeconds ?? 0)")
        // The day, the sender names and the Role chips.
        add("\(dayTick)"); add("\(conversation?.names.hashValue ?? 0)")
        add("\(conversation?.roles.hashValue ?? 0)")
        // The members' photos (reaction faces in a group) and the 1:1 title, which `personName`
        // hands to quote and story-reply captions (2026-11-11).
        add("\(conversation?.photos.hashValue ?? 0)"); add(title)
        // The Restricted chat request I can answer.
        add(liveRestrictRequestId ?? "-")
        // A channel draws every post as received, and its reactions are read while building a row.
        let channel = conversation?.isChannel == true
        add(channel ? "ch" : "-")
        if channel {
            let f = ChannelFollows.shared
            add("\(f.myReactions[cid]?.hashValue ?? 0):\(f.pendingReactions[cid]?.hashValue ?? 0):\(f.countOverrides[cid]?.hashValue ?? 0):\(channelReactOn)\(channelCanReact)\(repo.noForwarding)")
        } else {
            add("-")
        }
        return k
    }

    @inline(never) private func rebuildUikitModels(key: String) -> [String: MessageRowModel] {
        let storiesRepo = StoriesRepository.shared
        // The timer in force and the notice that set it (owner 2026-09-29, the icon on every
        // message sent while it is on — `MessageRowModelBuilder.provisionalExpiry`).
        let timerSeconds = conversation?.disappearSeconds ?? 0
        let timerSince = timerSeconds > 0
            ? repo.items.last(where: { $0.disappearSeconds != nil })
                .flatMap { ($0.disappearSeconds ?? 0) > 0 ? $0.createdAt : nil }
            : nil

        let ctx = MessageRowContext(
            me: me, cid: cid, isGroup: isGroup, isChannel: conversation?.isChannel == true,
            signPosts: false,   // Sign Posts removed (owner 2026-10-29): posts come from the channel
            channelTitle: conversation?.isChannel == true ? (conversation?.title ?? "") : "",
            channelVerified: conversation?.groupVerified == true,
            calleeRinging: CallService.shared.calleeRinging,
            channelReactionsOn: channelReactOn, channelCanReact: channelCanReact,
            noForwarding: repo.noForwarding,
            repliesOff: conversation?.repliesOff == true,
            quotesOff: conversation?.quotesOff == true,
            // Bubble styles (2026-11-07): off in a group whose admins turned them off, and never in
            // the official Fariin chat. Channels are kept plain by the builder itself.
            stylesOff: conversation?.bubbleStylesOff == true || OfficialChannel.isOfficial(cid),
            channelMine: { [cid] in ChannelFollows.shared.myReaction(cid, $0) },
            channelConfirmed: { [cid] in ChannelFollows.shared.confirmedReaction(cid, $0) },
            channelCounts: { [cid] in ChannelFollows.shared.displayCounts(cid, $0, post: $1) },
            dark: dark,
            selecting: selecting, wasSelecting: wasSelecting, selectedIds: selectedIds,
            highlightId: highlightId, firstUnreadId: firstUnreadId,
            chatColor: chatColorSpec,
            onWallpaper: chatHasWallpaper, wallpaperBlur: wallpaperBlur,
            otherLastReadMillis: repo.otherLastReadMillis,
            otherDeliveredMillis: repo.otherDeliveredMillis, iBlocked: repo.iBlocked,
            liveDocs: liveDocs, liveNow: liveNow,
            searchTerm: searchActive ? searchTerm : "",
            nameFor: { personName($0) },
            avatarFor: { conversation?.photos[$0] },
            roleFor: { isGroup ? conversation?.roles[$0]?.display : nil },   // owner 2026-10-18 Role
            roleColorFor: { isGroup ? conversation?.roles[$0]?.color : nil },   // owner 2026-10-28
            resolveOriginal: { id in loadedMessage(id: id) },   // owner audit 2026-10-06 chat #45
            quoteDeleted: { repo.quoteOriginalDeleted($0) },   // audit H5
            quoteHiddenByBlock: { repo.isHiddenByBlock(id: $0) },
            quoteBeforeThisDevice: { repo.isFromBeforeThisDevice(id: $0) },   // owner 2026-11-10
            storyIsLive: { storyId, author in
                // Unknown until the stories repo has loaded: assume live, so a reply does not flash
                // "unavailable" on the way in and then correct itself.
                !storiesRepo.didLoad || storiesRepo.hasLive(storyId: storyId, author: author)
            },
            editPendingIds: editPendingIds,   // 2026-09-24 feature-audit
            timer: timerSeconds > 0 ? (timerSince, timerSeconds) : nil,
            liveRestrictRequestId: liveRestrictRequestId,
            otherName: isGroup ? "" : personName(otherUid))

        var out: [String: MessageRowModel] = [:]
        out.reserveCapacity(repo.items.count)
        // perf audit L4/E3: rows whose own inputs did not move keep their model while the chat-wide
        // half of the key is the same. The timer's start is chat-wide too (`provisionalExpiry`).
        let ctxKey = String(key[(key.firstIndex(of: "§") ?? key.startIndex)...])
            + "|\(timerSince?.timeIntervalSince1970 ?? 0)"
        let cache = uikitModelCache
        let reuse = cache.ctxKey == ctxKey
        var memo: [String: UikitRowMemo] = [:]
        memo.reserveCapacity(repo.items.count)
        var changed = !reuse
        let now = Date()
        // owner audit 2026-10-06 chat #45: one pass for grouping and dates, shared with the signatures.
        let geo = rowGeometry
        for (idx, m) in repo.items.enumerated() {
            let g = idx < geo.count ? geo[idx] : RowGeometry(showDate: true, first: true, last: true, gap: 0, dateLabel: nil)
            let probe = uikitRowProbe(m, geo: g, ctx: ctx, now: now)
            if reuse, let probe, let old = cache.rows[m.rowId], old.probe == probe {
                out[m.rowId] = old.model
                memo[m.rowId] = old
                continue
            }
            guard let model = MessageRowModelBuilder.model(
                for: m, at: idx, ctx: ctx,
                isFirstInCluster: g.first,
                isLastInCluster: g.last,
                dateHeader: g.showDate ? (g.dateLabel ?? dayLabel(m.createdAt)) : nil,
                topSpacing: g.gap) else { continue }
            out[m.rowId] = model
            if let probe, Self.uikitMemoable(model) { memo[m.rowId] = UikitRowMemo(probe: probe, model: model) }
            if !changed, cache.models[m.rowId] != model { changed = true }
        }
        if out.count != cache.models.count { changed = true }
        cache.key = key
        cache.ctxKey = ctxKey
        cache.rows = memo
        cache.models = out
        // Only when a model really differs: the list's repaint pass has nothing to do otherwise.
        if changed { cache.version &+= 1 }
        return out
    }

    /// One row's own inputs to its model, or nil when the model also reads something the probe
    /// cannot see (a call's age, a quoted channel post, a mention's live name, a timer stamp still to
    /// come from the server, a time in the future), so such a row is built every time, as before.
    @inline(never) private func uikitRowProbe(_ m: Message, geo g: RowGeometry, ctx: MessageRowContext,
                                              now: Date) -> UikitRowProbe? {
        guard !m.isCall, m.quoteId == nil, m.mentions.isEmpty, m.createdAt <= now,
              !(ctx.timer != nil && m.expiresAt == nil) else { return nil }
        let sentMs = m.createdAt.timeIntervalSince1970 * 1000
        let term = ctx.searchTerm.count >= 2
            ? MessageRowModelBuilder.rowTerm(ctx.searchTerm, in: m.safeText) + "\u{1}"
                + MessageRowModelBuilder.rowTerm(ctx.searchTerm, in: m.text)
            : ""
        var orig: Message?
        var quoteFlags = 0
        if let r = m.replyTo, !r.isStatus {
            orig = loadedMessage(id: r.id)
            quoteFlags = (repo.quoteOriginalDeleted(r.id) ? 1 : 0) | (repo.isHiddenByBlock(id: r.id) ? 2 : 0)
                | (repo.isFromBeforeThisDevice(id: r.id) ? 4 : 0)
        }
        return UikitRowProbe(
            msg: m, geo: g,
            read: !ctx.iBlocked && ctx.otherLastReadMillis >= sentMs,
            delivered: !ctx.iBlocked && ctx.otherDeliveredMillis >= sentMs,
            selected: ctx.selectedIds.contains(m.id), highlighted: m.id == ctx.highlightId,
            term: term, orig: orig, quoteFlags: quoteFlags,
            name: ctx.isGroup ? personName(m.authorId) : nil,
            avatar: ctx.isGroup ? conversation?.photos[m.authorId] : nil,
            verified: ctx.isGroup && VerificationIndex.of(m.authorId)?.showsBadge == true)
    }

    /// The row kinds whose model reads nothing beyond its probe: a text, an emoji or a single photo,
    /// video or gif bubble. A voice note (played dot), an album (hidden and cancelled tiles), a poll,
    /// a file, a pill, a notice or a call is built every time, as before.
    private static func uikitMemoable(_ model: MessageRowModel) -> Bool {
        guard case .bubble(let b) = model.content else { return false }
        switch b.body {
        case .text, .jumbomoji, .media: return true
        default: return false
        }
    }

    // Long-press menu for UIKit-routed rows — the SAME native menu (same items, same order, same
    // conditions) the SwiftUI .contextMenu builds, restricted to what a plain 1:1 delivered text
    // message can do (no Save Image / Info — those never apply to this row class).
    private func uikitMenu(for rowId: String) -> UIMenu? {
        guard let idx = repo.indexById[rowId], idx < repo.items.count else { return nil }
        let m = repo.items[idx]
        if m.isStoryReaction { return nil }   // no long press on a story reaction (owner 2026-10-13)
        var items: [UIMenuElement] = []
        if !m.isStoryReaction, mayReplyHere {   // a story react-bar emoji takes no reply (see Message.isStoryReaction)
            items.append(UIAction(title: "Reply", image: UIImage(systemName: "arrowshape.turn.up.left")) { _ in
                beginReply(to: m)
            })
        }
        // 2026-09-24 feature-audit: offered only where the quick bar is (`canReact`); it had no guard,
        // so a call/system/pin/tombstone row took a reaction nobody could see.
        if canReact(m) {
            items.append(UIAction(title: "React…", image: UIImage(systemName: "face.smiling")) { _ in
                morePickerTarget = m
            })
        }
        // 2026-09-24 feature-audit: the same `canEdit` as the custom menu (this one skipped every
        // guard but author + window).
        if canEdit(m) {
            items.append(UIAction(title: "Edit", image: UIImage(systemName: "pencil")) { _ in
                withAnimation(.easeInOut(duration: 0.2)) { editingMessage = m; replyingTo = nil }
                ComposerFormat.setPrefill(m.text, bold: m.boldRanges)   // the post's bold comes with it
                input = m.text
                mentionMap = [:]   // a stale pick from before must not resurface (audit)
                inputFocused = true
            })
        }
        if m.edited && !m.deleted && canSeeEditHistory {   // 2026-09-24 feature-audit: earlier versions
            items.append(UIAction(title: "Edit History", image: UIImage(systemName: "clock.arrow.circlepath")) { _ in
                editHistoryTarget = MessageRef(id: m.id)
            })
        }
        let isPinned = repo.pinnedMessageIds.contains(m.id)
        if isPinned || !m.viewOnce {
            items.append(UIAction(title: isPinned ? "Unpin" : "Pin",
                                  image: isPinned ? UIImage(systemName: "pin.slash")
                                                 : UIImage(named: "ic_pin_menu")?.withRenderingMode(.alwaysTemplate)) { _ in
                togglePin(m)
            })
        }
        if savingAllowed {
            items.append(UIAction(title: "Copy", image: UIImage(systemName: "doc.on.doc")) { _ in
                guard savingAllowed else { return }   // switched on while the menu was open
                TextFormat.copy(m.text, bold: m.boldRanges)   // bold goes too (owner 2026-11-11)
            })
        }
        // Same `canForward` as the other two paths. Today every row that reaches this menu already
        // passes it (uikitBubbleModel filters out undelivered, view-once, calls, and tombstones via
        // their empty text), so this changes nothing — it just stops the next guard added to
        // canForward from missing this copy, which is how the view-once hole opened in the first place.
        if canForward(m) {
            if canForwardCopy(m) {
                items.append(UIAction(title: "Forward", image: UIImage(systemName: "arrowshape.turn.up.right")) { _ in
                    forwardIsQuote = false
                    forwardTarget = m
                })
            }
            // Quote a channel post into a chat of mine, with my words (owner 2026-11-06).
            if conversation?.isChannel == true, !m.isSystem, m.pinNotice == nil, conversation?.quotesOff != true {   // never a service line ("You pinned …")
                items.append(UIAction(title: "Quote", image: UIImage(named: "ic_quote")) { _ in
                    forwardIsQuote = true
                    forwardTarget = m
                })
            }
        }
        if let link = postLink(m) {   // a channel post's own link (owner 2026-11-08)
            items.append(UIAction(title: "Copy Link", image: UIImage(systemName: "link")) { _ in
                copyPostLink(link)
            })
        }
        if savingAllowed, let fav = StickerSend.favoriteTitle(m) {   // 2026-10-17 chat stickers
            items.append(UIAction(title: fav, image: UIImage(systemName: fav.hasPrefix("Remove") ? "star.slash" : "star")) { _ in
                Task { @MainActor in showJumpToast(await StickerSend.toggleFavorite(m, cid: cid)) }
            })
        }
        if savingAllowed, let fav = GifFavorites.menuTitle(m) {   // owner 2026-10-18: the panel's GIF Favorites
            items.append(UIAction(title: fav, image: UIImage(systemName: fav.hasPrefix("Remove") ? "star.slash" : "star")) { _ in
                showJumpToast(GifFavorites.toggle(m))
            })
        }
        if selectionShowsDelete {   // no Select for a channel's follower (owner 2026-10-31)
            items.append(UIAction(title: "Select", image: UIImage(systemName: "checkmark.circle")) { _ in
                setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
            })
        }
        // NO "Report" on a message. The whole point of end-to-end encryption is that we cannot read what
        // was sent, so a message report would either carry nothing useful or force us to ship the plaintext
        // off the device - which would quietly break the guarantee the app makes. Reporting a PERSON or a
        // GROUP still exists (ContactInfoView / GroupInfoView); it just does not attach message contents.
        // Both sides get Delete instead, and the dialog offers "Delete for Me" for someone else's message.
        let destructive = UIAction(title: "Delete", image: UIImage(systemName: "trash"),
                                   attributes: .destructive) { _ in pendingDelete = m }
        if canDeleteHere(m) { items.append(UIMenu(options: .displayInline, children: [destructive])) }   // the divider + Delete
        return UIMenu(children: items)
    }

    // CUSTOM LONG-PRESS MENU (experiment — CMContextMenu.swift): ONE builder for EVERY message type.
    // Items and conditions carried over verbatim from the SwiftUI .contextMenu this replaces. There is
    // deliberately NO "React…" row — the floating bar above the message IS reacting, and it appears
    // for exactly the rows customReactInfo allows; its "…" opens the same full picker.
    private func customMenuActions(for rowId: String) -> [CMAction] {
        // A guest has no menu (owner 2026-10-21): react, reply, pin and delete are the members'.
        guard guest == nil, let idx = repo.indexById[rowId], idx < repo.items.count else { return [] }
        let m = repo.items[idx]
        // ⛔ A STORY REACTION HAS NO MENU — owner 2026-10-13: "block long press" on an emoji sent from
        // a story's react bar. An empty list is what stops the press ripening (see the notice below).
        if m.isStoryReaction { return [] }
        // ⛔ A NOTICE HAS NO MENU — owner, 2026-08-25: the disappearing-timer badge could be
        // long-pressed like a message. It is a line about the room, not a message in it; nothing on
        // that menu (reply, forward, copy, delete) means anything for it. An empty list is what stops
        // the press ripening: `beginCustomMenu` opens nothing when there is nothing to open.
        // Except for the room's admins (owner 2026-10-29: "admin or owner can't delete this badges
        // text, on long press show Select and Delete"): they may clear a notice for everyone, and a
        // group hides its tombstones (ThreadRepository), so the line simply goes.
        // A "<name> pinned ..." line in a group or channel is the same kind of line (owner
        // 2026-11-14: "I can't delete those in the channel"); it went down the message path, which
        // drops pin notices from every action.
        if m.isSystem || (m.pinNotice != nil && isGroup) {
            guard canDeleteNotice(m) else { return [] }
            return [
                CMAction(title: "Select", icon: "checkmark.circle") {
                    setUIMode(.selection); selectedIds = [m.id]
                },
                CMAction(title: "Delete", icon: "trash", destructive: true) { pendingDelete = m },
            ]
        }
        let mine = m.authorId == me
        let canPin = !isGroup || (conversation?.adminCan(me, .pinMessages) ?? false)
        let isPinned = repo.pinnedMessageIds.contains(m.id)
        var out: [CMAction] = []

        // A TOMBSTONE has no content, so nothing that acts on content applies: no react, reply,
        // forward, copy, edit, pin or save. Offering them would produce empty copies and quotes of a
        // message that no longer exists. Clearing it from your own side is the only thing left.
        if m.deleted {
            // The SAME Delete action as any other message, but its dialog offers ONLY Delete for Me
            // (owner order): the message is already deleted for everyone, so the one thing left is
            // clearing the marker from your own side. The dialog enforces this — its Delete for
            // Everyone button is gated on !deleted.
            if canDeleteHere(m) { out.append(CMAction(title: "Delete", icon: "trash", destructive: true) { pendingDelete = m }) }
            out.append(CMAction(title: "Select", icon: "checkmark.circle") {
                setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
            })
            return out
        }

        // MEDIA STILL UPLOADING: not on the server yet — only Save / Cancel Sending / Select.
        if m.sendState == .sending && (m.isImage || m.isVideo || m.isAlbum || m.isGif) {
            if (m.isImage || m.isAlbum) && !m.viewOnce && savingAllowed {   // a one-time photo is never saved, even my own
                out.append(CMAction(title: "Save Image", icon: "square.and.arrow.down", badge: "chatMenu.saveImage") {
                    Task { await saveImageToPhotos(m) }
                })
            }
            out.append(CMAction(title: "Cancel Sending", icon: "xmark.circle", destructive: true) {
                cancelMediaSend(m)
            })
            out.append(CMAction(title: "Select", icon: "checkmark.circle") {
                setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
            })
            return out
        }

        // A CALL RECORD IS NOT A MESSAGE, and the general path below only ever gave it a menu by
        // accident: Forward, Copy, Edit, Save and Pin each fail their own test, so what survived was
        // Reply/Select/Delete and no mention of the one thing you actually want from a call row.
        // Owner 2026-08-13, "it's a gap we missing". Call back takes Forward's place in the order.
        if m.isCall {
            // The same liveness test the row itself uses (see callRow): a call still happening
            // offers no call-back, and a writer that died mid-call ages out of "live" on its own.
            let age = Date().timeIntervalSince(m.createdAt)
            let live = (m.callOutcome == "ringing" && age < 120)
                || (m.callOutcome == "ongoing" && age < 4 * 3600)
            out.append(CMAction(title: "Reply", icon: "arrowshape.turn.up.left", badge: "chatMenu.reply") { beginReply(to: m) })
            if !live {
                out.append(CMAction(title: m.callVideo ? "Video Call" : "Voice Call",
                                    icon: m.callVideo ? "video" : "phone") {
                    // Through the same confirm the row's tap uses — a menu must not dial either.
                    pendingCallBack = m.callVideo ? .video : .voice
                })
            }
            out.append(CMAction(title: "Select", icon: "checkmark.circle") {
                setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
            })
            out.append(contentsOf: deleteOrTimerRow(m))
            return out
        }

        // THE REFERENCE APP'S ORDER (owner's circled reference): Reply · Forward · Copy · Select · Info · Pin,
        // Delete last. Our extra items slot in where they belong: Edit and Save Image after Copy.
        // NOT-YET-DELIVERED messages carry a local clientId, not a server doc id, so anything that
        // stores a reference to them breaks permanently (audit): Pin wrote a phantom pin that never
        // resolves, and Reply sealed a quote pointing at an id the other device has never seen.
        // Edit and Info already had this guard; Reply, Forward and Pin now share it.
        let delivered = m.sendState == nil
        if delivered, !m.isStoryReaction, mayReplyHere {   // a story react-bar emoji takes no reply
            out.append(CMAction(title: "Reply", icon: "arrowshape.turn.up.left", badge: "chatMenu.reply") { beginReply(to: m) })
        }
        // Both forward paths now ask `canForward` and nothing else — see the note on it. This one
        // used to spell the rule out inline, which is how the two copies drifted apart.
        // ⛔ THE HANDLER RE-READS THE MESSAGE. `canForward(m)` is evaluated at PRESS time and the
        // closure captures a value copy, while the menu deliberately delays its handler until after
        // the dismissal spring and for as long as the person reads the card. So a delete-for-everyone
        // landing in that window left the copy still holding the url and the key — and storage
        // objects are never removed by a client, so the fetch succeeds and the retracted photo lands
        // in a third chat. Copy had the same shape with pre-edit text.
        //
        // Theirs rebuilds every item from the database inside a transaction at send time and raises
        // an error when the interaction is gone; this is the same rule with the data we have.
        if canForward(m) {
            if canForwardCopy(m) {
                out.append(CMAction(title: "Forward", icon: "arrowshape.turn.up.right", badge: "chatMenu.forward") {
                    guard let live = repo.items.first(where: { $0.id == m.id }), canForwardCopy(live) else {
                        showJumpToast("That message is no longer available")
                        return
                    }
                    forwardIsQuote = false
                    forwardTarget = live
                })
            }
            // Quote a channel post into a chat of mine, with my words (owner 2026-11-06).
            // Not when the channel turned Quotes off, (the server refuses it too).
            if conversation?.isChannel == true, !m.isSystem, m.pinNotice == nil,   // never a service line ("You pinned …")
               conversation?.quotesOff != true {   // off means off, for its admins too (owner 2026-11-07)
                out.append(CMAction(title: "Quote", icon: "ic_quote", badge: "chatMenu.quote") {
                    guard let live = repo.items.first(where: { $0.id == m.id }), canForward(live) else {
                        showJumpToast("That message is no longer available")
                        return
                    }
                    forwardIsQuote = true
                    forwardTarget = live
                })
            }
            // Replies off or on for this post, for the channel's admins (owner 2026-11-06; the server
            // checks the Change info right and refuses otherwise).
            if conversation?.isChannel == true, mayChangeChannelInfo, !m.isSystem, m.pinNotice == nil {   // not on a service line
                let off = m.repliesOff(channelDefault: conversation?.repliesOff == true)   // the post's own switch wins
                out.append(CMAction(title: off ? "Turn On Replies" : "Turn Off Replies", icon: off ? "ic_reply_comment" : "nosign", badge: "chatMenu.replies") {   // the owner's comment icon (2026-11-07)
                    setPostReplies(m.id, off: !off)
                })
            }
        }
        // A channel post's own link (owner 2026-11-08): sent to someone, it shows the post.
        if let link = postLink(m) {
            out.append(CMAction(title: "Copy Link", icon: "link") {
                guard let live = repo.items.first(where: { $0.id == m.id }), !live.deleted else {
                    showJumpToast("That message is no longer available")
                    return
                }
                copyPostLink(link)
            })
        }
        if !m.text.isEmpty && !m.isFeatureMarker && !m.viewOnce && savingAllowed {
            out.append(CMAction(title: "Copy", icon: "doc.on.doc", badge: "chatMenu.copy") {
                // The words as they are NOW: an edit or a delete arriving while the menu is open
                // must not be copied around it. Same for No Saving switched on meanwhile.
                guard savingAllowed else { return }
                guard let live = repo.items.first(where: { $0.id == m.id }), !live.deleted else {
                    showJumpToast("That message is no longer available")
                    return
                }
                TextFormat.copy(live.text, bold: live.boldRanges)   // bold goes too (owner 2026-11-11)
            })
        }
        // ⛔ BUBBLE STYLE (owner 2026-11-07, the reference app's menu): on MY text messages only, it
        // opens the same picker as Settings, as a sheet. Not where styles are never drawn: a channel,
        // the official chat, a group with Bubble styles off.
        if BubbleStyles.shown, mine, !m.deleted, !m.text.isEmpty, !m.isFeatureMarker, !m.viewOnce,
           !m.isImage, !m.isVideo, !m.isAlbum, !m.isFile, !m.isAudio, !m.isCall, !m.isSystem,
           m.type != "sticker", cid.contains("_"),   // 1:1 chats only (owner 2026-11-10), never groups or channels
           !OfficialChannel.isOfficial(cid) {
            out.append(CMAction(title: "Bubble Style", icon: "paintpalette", badge: "chatMenu.bubbleStyle") { BubbleStylesPage.presentSheet(cid: cid) })
        }
        // Edit follows the TEXT, not the type: a photo/album/video caption is sealed in the same
        // `text` field editMessage rewrites, so any of my messages WITH a body is editable within
        // the window. Bare media has no text to edit; view-once never re-opens for editing.
        // 2026-09-24 feature-audit: the rule now lives in `canEdit`, shared with the native menu.
        if canEdit(m) {
            out.append(CMAction(title: "Edit", icon: "pencil", badge: "chatMenu.edit") {
                withAnimation(.easeInOut(duration: 0.2)) { editingMessage = m; replyingTo = nil }
                ComposerFormat.setPrefill(m.text, bold: m.boldRanges)   // the post's bold comes with it
                input = m.text
                mentionMap = [:]   // a stale pick from before must not resurface (audit)
                inputFocused = true
            })
        }
        if m.edited && !m.deleted && canSeeEditHistory {   // 2026-09-24 feature-audit: earlier versions, either side
            out.append(CMAction(title: "Edit History", icon: "clock.arrow.circlepath", badge: "chatMenu.editHistory") { editHistoryTarget = MessageRef(id: m.id) })
        }
        if m.isImage && !m.viewOnce && savingAllowed {
            out.append(CMAction(title: "Save Image", icon: "square.and.arrow.down", badge: "chatMenu.saveImage") {
                Task { await saveImageToPhotos(m) }
            })
        }
        // 2026-10-17 chat stickers (owner): keep a sticker from the chat, mine or theirs.
        if savingAllowed, let fav = StickerSend.favoriteTitle(m) {
            out.append(CMAction(title: fav, icon: fav.hasPrefix("Remove") ? "star.slash" : "star") {
                Task { @MainActor in showJumpToast(await StickerSend.toggleFavorite(m, cid: cid)) }
            })
        }
        if savingAllowed, let fav = GifFavorites.menuTitle(m) {   // owner 2026-10-18: the panel's GIF Favorites
            out.append(CMAction(title: fav, icon: fav.hasPrefix("Remove") ? "star.slash" : "star") {
                showJumpToast(GifFavorites.toggle(m))
            })
        }
        out.append(CMAction(title: "Select", icon: "checkmark.circle") {
            setUIMode(.selection); selectedIds = [m.id]   // their order: mode first, then add the item
        })
        // Not in a channel (owner 2026-11-07: "remove in channel, I don't need it").
        if isGroup && mine && m.sendState == nil && conversation?.isChannel != true {
            out.append(CMAction(title: "Info", icon: "info.circle", badge: "chatMenu.info") { infoTarget = MessageRef(id: m.id) })
        }
        if canPin && delivered && !m.viewOnce {   // no view-once: the pinned bar shows its thumbnail. See `delivered` above — a pin on a clientId can never resolve
            out.append(CMAction(title: isPinned ? "Unpin" : "Pin", icon: isPinned ? "pin.slash" : "ic_pin_menu", badge: "chatMenu.pin") {
                togglePin(m)
            })
        }
        // ⛔ REPORT ON A POST (owner 2026-11-01): public, private and restricted alike, for anyone
        // who does not run the channel. Since 2026-11-08 it reports the POST (kind "post"; the server
        // copies its words, channels are not end-to-end encrypted) through the report sheet.
        if let conv = conversation, conv.isChannel, !conv.isOwner(me), !conv.admins.contains(me) {
            out.append(CMAction(title: "Report", icon: ReportIcon.symbol, badge: "chatMenu.report") {
                reportSheet = ReportTarget(kind: .post, cid: cid, mid: m.id, name: conv.title)
            })
        }
        // REPORT ON A GROUP MESSAGE (2026-11-08, contract v2.1 #1): someone else's message in a group
        // I am in. Its words go to the review team only if the reporter leaves "Share this message"
        // on, and only this one message. 1:1 messages still have no Report (see the note above).
        if let conv = conversation, conv.isGroup, !conv.isChannel, !conv.groupNoReport,
           m.authorId != me, !m.authorId.isEmpty, m.type != "system" {
            let who = conv.names[m.authorId].flatMap { $0.isEmpty ? nil : $0 } ?? ""
            out.append(CMAction(title: "Report", icon: ReportIcon.symbol, badge: "chatMenu.report") {
                reportSheet = ReportTarget(kind: .message, cid: cid, mid: m.id, personUid: m.authorId,
                                           name: who, messageText: m.text.isEmpty ? nil : m.text, muteCid: cid)
            })
        }
        out.append(contentsOf: deleteOrTimerRow(m))
        return out
    }

    /// The last row of a message's menu. On a disappearing message Delete carries a live countdown,
    /// from the server's stamp only, so it never promises a time the server has not set. Someone who
    /// cannot delete, like a channel's follower, gets the countdown on a row of its own: the footer
    /// icon says the post will go, and this is the only place that says when (owner 2026-11-01).
    private func deleteOrTimerRow(_ m: Message) -> [CMAction] {
        if canDeleteHere(m) {
            return [CMAction(title: "Delete", icon: "trash", destructive: true,
                             countdownTo: m.expiresAt) { pendingDelete = m }]
        }
        guard let end = m.expiresAt else { return [] }
        return [CMAction(title: "Disappearing", icon: "timer", countdownTo: end) {}]
    }

    // The bar shows exactly when this row can be reacted to: on the server, and I am not muted.
    private func customReactInfo(for rowId: String) -> (emojis: [String], selected: String?, extras: Bool, more: Bool)? {
        guard let idx = repo.indexById[rowId], idx < repo.items.count else { return nil }
        let m = repo.items[idx]
        // No bar on call/system rows (audit): they render no reaction badges, so a picked emoji
        // wrote server-side and was visible to NOBODY on either device.
        //
        // `isFeatureMarker` used to stand here and was far too wide. It is true for ANY message
        // whose text starts `kulan-<name>:`, which is how a shared location, a contact card and a
        // poll all travel — and those three draw ordinary bubbles and carry reaction badges exactly
        // like a text message. So long-pressing a location came up with no bar at all (owner's
        // report), and contacts and polls had the same fault waiting.
        //
        // What is excluded instead is the markers with nothing to react TO: the "pinned a message"
        // notice, which is a system line wearing a text message's clothes, and a message from a
        // newer build that this one can only draw as a placeholder.
        // No bar on a tombstone either: the deleted placeholder renders no badges (reactionCounts
        // is empty for it by construction), so a picked emoji would write server-side and show to
        // nobody — the same invisible-reaction trap the call/system exclusion above closed.
        // The list above is `canReact` — one predicate, asked here before the bar is offered and
        // again in `handleCustomReact` before anything is written. Two copies is how they drifted.
        guard canReact(m) else { return nil }
        // ⛔ A FIXED SET IN A FIXED ORDER — owner, 2026-09-28, "make it like the reference app": react
        // with B in A B C, long-press again, and it must still read A B C with B highlighted, never
        // B A C. The bar was recents first (2026-09-24 feature-audit), so every reaction moved the
        // one just used to the front. Later the same day, with a picture: "never change the default
        // emojis", so a reaction from the swipe part stays in its own place there too
        // (`CMReactionBar.init`). Recents are still recorded, for the full picker.
        // ⛔ A CHANNEL'S BAR (owner 2026-10-29): no "+" at all ("channels' react bar, no +"), and with
        // only selected emoji allowed, exactly those, no swipe part ("3 reactions, then a swipe
        // showed more"). Any-emoji channels keep the swipe part.
        if conversation?.isChannel == true {
            return (channelOffered, myReaction(m), conversation?.reactMode != "some", false)
        }
        return (QuickReaction.bar, myReaction(m), true, true)
    }

    private func handleCustomReact(_ rowId: String, _ selection: CMReactionSelection) {
        guard let idx = repo.indexById[rowId], idx < repo.items.count else { return }
        let m = repo.items[idx]
        // ⛔ RE-ASK EVERY QUESTION THE BAR ASKED BEFORE IT APPEARED. `customReactInfo` refuses to
        // show the bar at all for a sending, muted, call, system, deleted, pin or unsupported row —
        // and this handler re-looked-up the row and re-checked none of it.
        //
        // The gap is the menu's own lifetime. The list is frozen while it is up but the repository
        // is not, so a delete-for-everyone arriving between the press and the lift wrote the reaction
        // onto a tombstone, where `reactionCounts` refuses to draw it — invisible on BOTH devices.
        // That is precisely the trap the comment above `customReactInfo` says was closed; it was
        // closed for the bar's appearance, not for the pick's execution.
        guard canReact(m) else { return }
        switch selection {
        case .more:
            // A channel: its own picker, the allowed emoji only (More inside it when any goes).
            if conversation?.isChannel == true { channelReactTarget = m } else { morePickerTarget = m }
        case .emoji(let e):
            sendReaction(messageId: m.id, emoji: e, toAuthor: m.authorId)
        }
    }

    /// THE one answer to "can this message be reacted to", asked by the bar before it appears AND by
    /// the handler before it writes. Two places asking the same question separately is how the two
    /// drifted, and the drift only shows in the window where they can disagree.
    static func sameEmoji(_ a: String?, _ b: String) -> Bool {
        // Both variation selectors, the server's rule (`ChannelEmoji`, audit E3).
        ChannelEmoji.same(a, b)
    }

    private func canReact(_ m: Message) -> Bool {
        guest == nil && m.sendState == nil && !iAmMuted && !reactionsHeldBack && !m.isCall && !m.isSystem
            && !m.deleted && m.pinNotice == nil && !m.isUnsupportedFeature
            && !m.isStoryReaction   // a story react-bar emoji takes no reaction (see Message.isStoryReaction)
            && (conversation?.isChannel != true || channelCanReact)   // a channel: its followers, reactions on
    }

    // MARK: Channel reactions (2026-10-29)

    /// The channel shows reactions (not "off").
    private var channelReactOn: Bool { conversation?.isChannel == true && conversation?.reactMode != "off" }
    /// I may react: reactions on, and I follow it OR run it. ⛔ Admins too (owner 2026-10-29: the
    /// long press on his own post had no react bar); their pick is kept in `users/{me}/channelRx`.
    /// ⛔ A VISITOR OF A PUBLIC CHANNEL TOO (owner 2026-10-29: "you can react in a channel you don't
    /// follow, and double tap too"; the reference app has no membership test). The server keeps a
    /// visitor's pick on `channelRx`; a private channel still needs the follow.
    private var channelCanReact: Bool {
        channelReactOn && guest == nil
            && ((conversation?.users.contains(me) ?? false) || ChannelFollows.shared.follows(cid)
                || conversation?.isPublic == true)
    }
    /// Owner 2026-11-06: in a channel only the owner and admins get Edit History; followers and
    /// visitors see the post as it is now. Groups and 1:1 chats keep it for everyone.
    private var canSeeEditHistory: Bool {
        guard let c = conversation, c.isChannel else { return true }
        return c.isOwner(me) || c.isAdmin(me)
    }

    /// A quote card's tap (owner 2026-11-06): the source channel, scrolled to the post. The server's
    /// answer decides; a channel this reader may not see, or a deleted post, is said, not opened.
    /// A row of the Quotes page: that channel's quote. My own chat scrolls to it; a channel I have
    /// opens at it; a public channel I don't follow opens its public page, as a quote card does.
    /// The owner, or an admin with Change info (no rights entry = a full admin), as the server checks.
    private var mayChangeChannelInfo: Bool {
        guard let c = conversation else { return false }
        if c.createdBy == me { return true }
        guard c.admins.contains(me) else { return false }
        guard let r = c.adminRights[me] else { return true }
        return r.contains("changeInfo")
    }

    private func setPostReplies(_ mid: String, off: Bool) {
        let cid = self.cid
        Task {
            let ok = (try? await Functions.functions(region: "me-central1").httpsCallable("setReplies")
                .call(["cid": cid, "mid": mid, "off": off] as [String: Any])) != nil
            await MainActor.run {
                // The post changes on screen now, not when (or if) the listener sees it (owner 2026-11-07).
                if ok { repo.setRepliesOffLocally(mid, off: off) }
                showJumpToast(ok ? (off ? "Replies turned off for this post" : "Replies turned on for this post")
                                 : "Couldn't change replies")
            }
        }
    }

    /// The sheet's binding: a swipe down marks it as leaving until onDismiss.
    private var repliesBinding: Binding<MessageRef?> {
        Binding(get: { quotesFor }, set: { v in
            if v == nil, quotesFor != nil { markRepliesClosing() }
            quotesFor = v
        })
    }

    private func markRepliesClosing() {
        repliesClosing = true
        // Belt: a dismissal that never reports must not hold the next tap for ever.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { if repliesClosing { repliesDismissed() } }
    }

    private func closeReplies() {
        guard quotesFor != nil else { return }
        markRepliesClosing()
        quotesFor = nil
    }

    /// Closes the Replies sheet, then runs `work` once it is down (R-15). No sheet up: at once.
    private func closeRepliesThen(_ work: @escaping () -> Void) {
        guard quotesFor != nil else { work(); return }
        afterRepliesClose = work
        closeReplies()
    }

    private func repliesDismissed() {
        repliesClosing = false
        if let run = afterRepliesClose {
            afterRepliesClose = nil
            DispatchQueue.main.async { run() }
        }
        guard let q = repliesQueued else { return }
        repliesQueued = nil
        DispatchQueue.main.async { quotesFor = q }
    }

    private func openReplies(_ ref: MessageRef) {
        if repliesClosing || quotesFor != nil {
            repliesQueued = ref
            if quotesFor != nil { closeReplies() }
        } else {
            quotesFor = ref
        }
    }

    private func postThreadSheet(_ mid: String) -> PostThreadSheet {
        let post = repo.items.first(where: { $0.id == mid })
        var sheet = PostThreadSheet(cid: cid, mid: mid, post: post,
                        repliesOff: post?.repliesOff(channelDefault: conversation?.repliesOff == true) ?? (conversation?.repliesOff == true),
                        sourceTitle: conversation?.title ?? "Channel", sourcePhoto: conversation?.avatarUrl,
                        sourceVerified: conversation?.groupVerified == true,
                        picture: { await quotesPicture(mid) },
                        onOpen: { item in
                            closeReplies()
                            // After the sheet is down, so the push is not lost under it.
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { openQuoteSource(item) }
                        },
                        startTab: quotesStartOnQuotes ? .quotes : .replies,
                        quotesOff: conversation?.quotesOff == true)
        let repo = self.repo
        sheet.onPostRepliesChanged = { off in repo.setRepliesOffLocally(mid, off: off) }
        // The count the sheet saw, on the post's bar at once when it closes (R-02).
        sheet.onCountChanged = { n in repo.setReplyCountLocally(mid, n) }
        // A reply's photo or name (owner 2026-11-07): the sheet goes down, then the person's profile,
        // or this channel's own page for a Creator reply.
        sheet.onOpenPerson = { uid, name in
            guard uid != me else { closeReplies(); return }
            closeRepliesThen {
                inputFocused = false
                memberProfile = GroupInfoView.MemberAction(id: uid, name: name, isAdmin: false)
            }
        }
        sheet.onOpenChannel = {
            // A locked channel has no page to show: the sheet stays (R-15).
            guard conversation?.fariinLocked != true else { return }
            closeRepliesThen {
                inputFocused = false
                showContactInfo = true
            }
        }
        return sheet
    }

    /// A reply alert's post (owner 2026-11-06): its Replies open once this channel is on screen.
    private func openPendingReplies() async {
        guard let p = AppRouter.shared.pendingRepliesPost, p.cid == cid else { return }
        AppRouter.shared.pendingRepliesPost = nil
        guard Date().timeIntervalSince(p.at) < 30 else { return }   // the alert was long ago
        try? await Task.sleep(nanoseconds: 500_000_000)
        guard !Task.isCancelled else { return }
        // A quote alert opens the Quotes tab, every other one the Replies tab (audit X6).
        quotesStartOnQuotes = p.quotes
        openReplies(MessageRef(id: p.mid))
    }

    /// A reply alert tapped while this channel is already on screen (audit X5): `.task(id: cid)`
    /// will not run again, so the intent is spent here. A Replies sheet already open is closed
    /// first by `openReplies`.
    private func pendingRepliesArrived() {
        guard AppRouter.shared.pendingRepliesPost?.cid == cid else { return }
        Task { @MainActor in await openPendingReplies() }
    }

    /// The post's picture for the Quotes page's cards, the same one a quote of it carries.
    private func quotesPicture(_ id: String) async -> UIImage? {
        guard let m = repo.items.first(where: { $0.id == id }) else { return nil }
        return await Self.quotePicture(m).flatMap { UIImage(data: $0) }
    }

    private func openQuoteSource(_ it: QuotedInItem) {
        inputFocused = false
        if it.cid == cid {
            Task { @MainActor in
                if !repo.items.contains(where: { $0.id == it.mid }) { await repo.ensureLoaded(it.mid) }
                if repo.items.contains(where: { $0.id == it.mid }) { flashAndScroll(it.mid) }
            }
            return
        }
        let known = ConversationsRepository.shared.conversations.contains { $0.id == it.cid }
            || ChannelFollows.shared.conversations.contains { $0.id == it.cid }
        if !known, !it.username.isEmpty, let u = URL(string: "https://fariin.com/\(it.username)"), openGroupLink(u) { return }
        let r = AppRouter.shared
        r.pendingChatName = it.title
        r.pendingChatPhoto = it.photoUrl
        r.pendingMessageId = it.mid
        r.pendingChatPush = true
        r.pendingChatId = it.cid
    }

    /// "Forwarded from <group or channel>" tapped (owner 2026-11-10): the source, at the post. A
    /// chat I am in or a channel I follow opens at that message; a public one I am not in opens
    /// on its visitor page, which is handed the post too; a private one I am not in only says so.
    private func openForwardSource(_ f: ForwardSource) {
        if f.cid == cid {
            Task { @MainActor in
                if !repo.items.contains(where: { $0.id == f.mid }) { await repo.ensureLoaded(f.mid) }
                guard repo.items.contains(where: { $0.id == f.mid }) else {
                    showJumpToast("That post is too far back to show")
                    return
                }
                flashAndScroll(f.mid)
            }
            return
        }
        let mine = ConversationsRepository.shared.conversations.contains {
            $0.id == f.cid && ($0.users.contains(me) || $0.isFollower(me))
        } || ChannelFollows.shared.conversations.contains { $0.id == f.cid }
        guard mine || f.isPublic else {
            showJumpToast(f.isChannel ? "This channel is private" : "This group is private")
            return
        }
        // One turn after the tap, as a group link waits (`openGroupLink`): the keyboard goes first.
        DispatchQueue.main.async { [self] in
            inputFocused = false
            let r = AppRouter.shared
            r.pendingMessageId = f.mid
            if mine {
                r.pendingChatName = f.title
                r.pendingChatPhoto = f.photo
                r.pendingChatPush = true
                r.pendingChatId = f.cid
            } else {
                GroupDirectory.open(cid: f.cid, name: nil, push: true)
            }
        }
    }

    /// A channel post's own link (owner 2026-11-08, `ChannelPostLink`): a delivered post, not a
    /// service line, not deleted. Nil anywhere else.
    private func postLink(_ m: Message) -> String? {
        guard let conv = conversation, conv.isChannel, m.sendState == nil, !m.deleted, !m.isSystem,
              m.pinNotice == nil, !DemoMode.isDemoConversation(cid) else { return nil }
        return ChannelPostLink.link(conv, post: m)
    }

    /// ⛔ THE SHARE ARROW BESIDE A CHANNEL POST SHARES THAT POST (owner 2026-11-12: it shared the
    /// channel). The same Share with sheet; its Copy Link is the post's own link, and a chat picked
    /// gets the link with the post's card (the post quoted once, the quote sent to each chat), as
    /// the reference app does. A post with no link (a demo chat) still forwards as before.
    @ViewBuilder private func postShareSheet(_ m: Message) -> some View {
        if let link = postLink(m) {
            SendContactSheet(contactText: link, sourceCid: cid, postQuote: postQuoteMaker(m),
                             onSent: { showJumpToast($0) })
        } else {
            SendContactSheet(contactText: channelShareLink, forwardMessages: [m], sourceCid: cid,
                             onSent: { showJumpToast($0) })
        }
    }

    /// Starts the quote of a post in this channel and returns its token (`QuoteStore.start`), with
    /// the picture rule `startQuote` uses: only an older sealed post, only from its author or an admin.
    private func postQuoteMaker(_ m: Message) -> () -> String {
        let sealed = [m.enc, m.thumbEnc].compactMap { $0 }.contains { !$0.isPlain } || m.album.contains { !$0.enc.isPlain }
        let mayPicture = m.authorId == me || conversation.map { $0.isOwner(me) || $0.admins.contains(me) } == true
        let sendsPicture = sealed && mayPicture
        let c = cid
        return { QuoteStore.shared.start(cid: c, mid: m.id) { sendsPicture ? await Self.quotePicture(m) : nil } }
    }

    private func copyPostLink(_ link: String) {
        UIPasteboard.general.string = link
        showJumpToast("Link copied")
    }

    /// A channel post's link tapped in this chat: the post in its channel. In THIS channel it scrolls
    /// to the post and flashes it, as a quote of it does.
    private func openPostLink(_ t: ChannelPostLink.Target) {
        Task { @MainActor in
            let here = t.cid == cid
                || (t.cid == nil && t.name != nil && conversation?.publicName.lowercased() == t.name?.lowercased())
            if here {
                // A post number (owner 2026-11-12) is turned into the post's id first.
                guard let mid = await ChannelPostLink.mid(for: t, cid: cid, local: repo.items) else {
                    showJumpToast("That post isn't available")
                    return
                }
                if !repo.items.contains(where: { $0.id == mid }) { await repo.ensureLoaded(mid) }
                guard repo.items.contains(where: { $0.id == mid }) else {
                    showJumpToast("That post is too far back to show")
                    return
                }
                flashAndScroll(mid)
                return
            }
            if !(await ChannelPostLink.open(t, push: true)) { showJumpToast("Content unavailable") }
        }
    }

    private func openQuote(_ qid: String) {
        guard let c = QuoteStore.shared.card(qid) else { return }
        // A private channel's post I see only through this chat: no way into the channel.
        if c.locked == true { showJumpToast("This channel is private"); return }
        switch c.state {
        case .ok where c.cid == cid:
            // The quoted post is in THIS chat (owner 2026-11-06: his own post quoted in his own
            // channel did nothing): scroll to it and flash it, as a reply's quote does.
            let target = c.mid
            Task { @MainActor in
                if !repo.items.contains(where: { $0.id == target }) { await repo.ensureLoaded(target) }
                guard repo.items.contains(where: { $0.id == target }) else {
                    showJumpToast("That post is too far back to show")
                    return
                }
                flashAndScroll(target)
            }
        case .ok:
            // Leaving for the other channel closes my keyboard, so it is not still up when I swipe
            // back (owner 2026-11-06).
            inputFocused = false
            // Not mine and not followed (a public channel's visitor): its public page, the visitor
            // door every other public channel link uses.
            let known = ConversationsRepository.shared.conversations.contains { $0.id == c.cid }
                || ChannelFollows.shared.conversations.contains { $0.id == c.cid }
            if !known, !c.username.isEmpty, let u = URL(string: "https://fariin.com/\(c.username)"), openGroupLink(u) { return }
            let r = AppRouter.shared
            r.pendingChatName = c.title
            r.pendingChatPhoto = c.photoUrl
            r.pendingMessageId = c.mid
            r.pendingChatPush = true
            r.pendingChatId = c.cid
        case .deleted: showJumpToast("This post was deleted")
        case .hidden: showJumpToast("This channel is private")
        case .gone: showJumpToast("Content unavailable")
        }
    }

    /// What the bar offers in a channel: its own list, or the usual quick set.
    private var channelOffered: [String] {
        // A custom emoji removed in the admin panel is left out (check-3 2026-11-06).
        conversation?.reactMode == "some" ? (conversation?.reactList ?? []).filter { !UploadedEmoji.isRemoved($0) } : QuickReaction.bar
    }
    /// My reaction on a message: in a channel from my own entry, never from the post.
    private func myReaction(_ m: Message) -> String? {
        conversation?.isChannel == true ? ChannelFollows.shared.myReaction(cid, m.id) : m.reactions[me]
    }
    /// A post's counts with my pick still on its way already in them (as the row draws them).
    private func channelCounts(_ m: Message) -> [String: Int] {
        let mine = ChannelFollows.shared.myReaction(cid, m.id), held = ChannelFollows.shared.confirmedReaction(cid, m.id)
        let post = ChannelFollows.shared.displayCounts(cid, m.id, post: m.reactionCounts)
        return ChannelEmoji.merged(post, mine: mine, held: held)
    }

    /// A channel reaction goes through the server, which keeps who picked what private.
    private func sendChannelReaction(_ mid: String, _ emoji: String?) {
        MessageRowCell.ReactDiag.tap(mid, "channel \(emoji == nil ? "off" : "on")")
        if emoji != nil { ReactionFlight.markLocal() }   // the channel picker calls here directly
        // An emoji the post already shows stays tappable when the list no longer has it (owner
        // 2026-10-30): only a post without it refuses it, as the server does (reactRefusal).
        let onPost = emoji.map { e in repo.items.first(where: { $0.id == mid }).map { channelCounts($0).keys.contains { ChannelEmoji.same($0, e) } } ?? false } ?? false
        if let e = emoji, !onPost, conversation?.reactMode == "some", !ChannelEmoji.contains(conversation?.reactList ?? [], e) {
            let allowed = CustomReaction.words(conversation?.reactList ?? [])
            showJumpToast(allowed.isEmpty ? "This channel allows only its own reactions" : "This channel allows only " + allowed)
            return
        }
        if let e = emoji { ReactionRecents.add(e) }
        // One request per post at a time, the newest tap wins (`ChannelFollows.react`).
        ChannelFollows.shared.react(cid: cid, mid: mid, emoji: emoji) { msg in
            showJumpToast(msg)
        }
    }

    /// An admin turned reactions off for me (`sendReactions`, audit 2026-10-26 item 6). The rules
    /// refuse my reaction then; the app offers none. Owner and admins are never restricted.
    private var reactionsHeldBack: Bool {
        _ = muteLiftTick   // re-read when a timed restriction runs out
        guard isGroup, let conv = conversation else { return false }
        return conv.isRestricted(me, .sendReactions, now: Date().timeIntervalSince1970 * 1000)
    }

    // Double-tap quick heart on a UIKit-routed row — mirrors the SwiftUI bubble's double-tap gesture.
    private func uikitQuickReact(_ rowId: String) {
        guard let idx = repo.indexById[rowId], idx < repo.items.count else { return }
        let m = repo.items[idx]
        // Held back from reactions alone (not muted, which has its own bar): said, not a dead tap.
        if reactionsHeldBack && !iAmMuted {
            restrictedNoticeTitle = "You're restricted in this group"
            restrictedNoticeText = "An admin has turned off reactions for you."
            voiceRestricted = true
            return
        }
        // A visitor of a channel (2026-10-29): reacting is for followers, and that is said, not a dead tap.
        if conversation?.isChannel == true, channelReactOn, !channelCanReact {
            showJumpToast("Follow the channel to react")
            return
        }
        // ⛔ A CHANNEL'S DOUBLE TAP (owner 2026-10-29, second word, replaces "always the picker"):
        // my quick reaction (the heart) when the channel allows it, like any chat; when the owner
        // has left it off the channel's list, the channel's own picker opens instead.
        if conversation?.isChannel == true, channelCanReact, canReact(m) {
            // ⛔ A DOUBLE TAP ALWAYS REACTS (owner 2026-10-30, his own channel with a limited list: the
            // double tap opened the picker card). My quick reaction when the channel allows it, else
            // the FIRST one on the channel's own list (the owner's order), as the reference app falls
            // back; the long press still offers every allowed one. A second double tap takes mine back.
            var quick = QuickReaction.current
            if conversation?.reactMode == "some", !ChannelEmoji.contains(conversation?.reactList ?? [], quick) {
                guard let first = conversation?.reactList.first else { channelReactTarget = m; return }
                quick = first
            }
            let mine = myReaction(m)
            sendReaction(messageId: m.id, emoji: mine != nil ? nil : quick, toAuthor: m.authorId)
            return
        }
        // 2026-09-24 feature-audit: the same `canReact` as the quick bar (was "not sending" only).
        guard canReact(m) else {
            // Which rule said no, so a "the double tap did nothing" report can be read off the log.
            DiagLog.add("REACT# refused guest=\(guest != nil) sending=\(m.sendState != nil) muted=\(iAmMuted) "
                        + "call=\(m.isCall) system=\(m.isSystem) deleted=\(m.deleted) pin=\(m.pinNotice != nil) "
                        + "story=\(m.isStoryReaction)")
            return
        }
        // The user's chosen quick reaction, not a hard-coded heart (Settings > Appearance).
        var quick = QuickReaction.current
        // A channel with its own list: its first one when my quick one is not on it.
        if conversation?.isChannel == true, conversation?.reactMode == "some",
           let list = conversation?.reactList, !ChannelEmoji.contains(list, quick), let first = list.first { quick = first }
        let emoji: String? = Self.sameEmoji(myReaction(m), quick) ? nil : quick
        sendReaction(messageId: m.id, emoji: emoji, toAuthor: m.authorId)
    }

    /// Route a link tapped inside a UIKit row: a web url asks "Open link?" first, and
    /// `kulan://u/<handle>` opens that person (or reports that they do not exist).
    ///
    /// The confirm and the not-found alert are presented ONCE here at screen level, never per row —
    /// forty live cells each carrying their own `confirmationDialog` is forty presentation machines,
    /// and a dialog anchored inside a recycled cell can be torn down under the user's finger.
    private func routeThreadURL(_ url: URL, rowId: String? = nil) {
        // ⛔ A CALL LINK OPENS THE PRE-JOIN SCREEN, NOT "Open link?" — owner, 2026-10-07, screenshot:
        // tapping https://fariin.com/call/#key=… in a message asked "Open link?" and then went to a
        // web sheet. It is our own link: the same route the app takes when it is tapped from outside
        // (KulanApp.handleDeepLink), straight to the lobby.
        if case .call(let key)? = KulanApp.route(from: url) {
            CallLinkDoor.open(key: key)
            return
        }
        // ⛔ A USERNAME LINK OPENS THE CHAT, NOT A WEB PAGE — owner, 2026-10-03: tapping
        // https://fariin.com/u/kream in a message must open kream's chat in the app, the way the
        // reference app treats its own username links. Only the old kulan:// form was caught here,
        // so the https form went to the browser sheet.
        if let handle = LinkPreviewService.profileHandle(in: url) {
            openProfileHandle(handle)
            return
        }
        if openGroupLink(url) { return }
        // ⛔ THE LINK TEXT OPENS THE STORY EXACTLY AS ITS CARD DOES — owner 2026-10-13: tapping the
        // picture flew the story out of the card and back into it; tapping the link under it opened
        // the same story with no anchor (`from: ""`), because this route was handed the address
        // alone. The row now comes with the tap, so both use the card's flight key.
        // Only when that row's card IS this story; a second, different story link in the same
        // message opens without an anchor rather than flying out of the wrong picture.
        let cardRow = rowId.flatMap { id -> String? in
            guard let m = repo.items.first(where: { $0.rowId == id }),
                  let cardURL = m.linkPreview.flatMap({ URL(string: $0.url) }),
                  let card = LinkPreviewService.storyLink(in: cardURL),
                  card.id == LinkPreviewService.storyLink(in: url)?.id else { return nil }
            return id
        }
        if openStoryLink(url, rowId: cardRow) { return }
        guard url.scheme == "kulan", url.host == "u" else {
            // ⛔ STRAIGHT INTO THE BROWSER, NO "Open link?" — owner 2026-10-13: "when I click every
            // link don't show the open menu, open the link directly using my browser".
            WebLink.open(url)
            return
        }
        openProfileHandle(url.lastPathComponent)
    }

    /// THE ONE DOOR FROM A USERNAME TO ITS CHAT, shared by a username link, a profile card's body and
    /// its Send Message button, so all three behave the same.
    ///
    /// ⛔ Owner, 2026-10-03, "Send Message is not working": a card for the person whose chat it sat
    /// in, or your OWN card, ended in nothing (the shell skips the chat already open; the lookup
    /// refuses yourself). You are already where it leads, so it opens the keyboard. Anyone else's
    /// chat slides in over this one, from the lookup made when the card was drawn
    /// (`ProfileCardDoor`). A name nobody holds says so.
    private func openGroupLink(_ url: URL) -> Bool {
        // ⛔ A GROUP LINK OPENS THE JOIN SHEET, NOT A WEB PAGE (owner 2026-10-18). The link, its card
        // and the card's button all come here: a group I am in opens at once, any other the join
        // sheet (`GroupLinkDoor`). Both https://fariin.com/g/<code> and kulan://g/<code>.
        // A PUBLIC NAME LINK, fariin.com/<name> (owner 2026-10-21: it opened the browser): the group
        // page in the app, or that person when the name is a username. Same lookup as a link from
        // outside (`KulanApp.openNameLink`).
        // ⛔ NOT INSIDE THE TAP (build 1052 and 1057 crash logs, 2026-10-29, "Thread stack size
        // exceeded"): resigning the composer here made SwiftUI redraw the whole thread on top of the
        // cell's tap handler (handleTap > openGroupLink > ComposerTextView.resignFirstResponder >
        // nativeList), and the stack ran out. One run-loop turn later the tap has unwound.
        // A CHANNEL POST'S LINK (owner 2026-11-08): that post in its channel, not the web page.
        if Flags.groupsEnabled, let post = ChannelPostLink.target(in: url) {
            DispatchQueue.main.async { [self] in
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                openPostLink(post)
            }
            return true
        }
        if Flags.groupsEnabled, case .name(let name)? = KulanApp.route(from: url) {
            DispatchQueue.main.async { [self] in
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                // Looked up when the card was drawn (`GroupDirectory.prewarm(name:)`): opens at once.
                if let cid = GroupDirectory.cachedCid(name: name) {
                    GroupDirectory.open(cid: cid, name: name, push: true)
                    return
                }
                openNamedGroup(name)
            }
            return true
        }
        if case .adminInvite(let code)? = KulanApp.route(from: url) {
            DispatchQueue.main.async { [self] in
                inputFocused = false
                AppRouter.shared.pendingAdminInvite = code   // its Accept / Decline sheet (MainShell)
            }
            return true
        }
        guard Flags.groupsEnabled, case .group(let code)? = KulanApp.route(from: url) else { return false }
        DispatchQueue.main.async { [self] in
            inputFocused = false
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            GroupLinkDoor.open(code, push: true)
        }
        return true
    }

    /// A public name not looked up yet: the group if it is one, else that person.
    private func openNamedGroup(_ name: String) {
        Task { @MainActor in
            if case .group(let cid) = await GroupDirectory.resolve(name) {
                GroupDirectory.open(cid: cid, name: name, push: true)
            } else {
                openProfileHandle(name)
            }
        }
    }

    /// ⛔ A STORY LINK OPENS THE STORY, NOT "Open link?" (owner, 2026-10-11). The link, its card and
    /// the card's View Story button all come here. One that cannot be found says so.
    /// `rowId`: the message whose card was tapped, so the story flies out of that card's picture.
    private func openStoryLink(_ url: URL, rowId: String? = nil) -> Bool {
        guard let link = LinkPreviewService.storyLink(in: url) else { return false }
        inputFocused = false
        let source = rowId.map(LinkPreviewBubbleView.storySourceId) ?? ""
        Task { @MainActor in
            if !(await StoryDoor.openLink(storyId: link.id, handle: link.handle, from: source)) {
                statusUnavailable = true
            }
        }
        return true
    }

    private func openProfileHandle(_ handle: String) {
        let mine = (ProfileStore.shared.me?.handle ?? "").lowercased()
        let asked = handle.trimmingCharacters(in: .whitespaces).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
        // ⛔ THE KEYS GO DOWN NOW, BEFORE ANY PUSH — owner 2026-10-18: keyboard up, tap a profile
        // link, swipe back: the chat showed a bare composer over an empty gap, then the keyboard rose
        // and everything jumped once the swipe ended. Every branch below leaves this chat, and they
        // only cleared `inputFocused` inside the Task, in the same SwiftUI pass as the push. The
        // field's resign then landed after `viewWillDisappear`, where the list refuses keyboard
        // hides (`isDisappearing`), and UIKit still saw it as the page's first responder, so it put
        // it back after the pop. Resigning synchronously first, the way the header tap does above,
        // lets the list settle at rest while it is still on screen and leaves UIKit nothing to restore.
        inputFocused = false
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        // ⛔ A PROFILE, NOT THE KEYBOARD — owner, 2026-10-03, later the same day: the keyboard was
        // the wrong answer. As in the reference app, your own name opens your own profile, and the
        // name of the person this chat is with opens their profile page; there is no chat to go to
        // in either case, so the door goes to the person.
        Task { @MainActor in
            if !mine.isEmpty, asked == mine {
                inputFocused = false
                showMyProfile = true
                return
            }
            if await ProfileCardDoor.chatId(handle) == cid {
                inputFocused = false
                showContactInfo = true
                return
            }
            if !(await ProfileCardDoor.open(handle, push: true)) {
                tappedUserNotFound = true
            }
        }
    }

    // UIKit message list. Reuses the SAME rowView, so every bubble feature is identical.
    // Jumps (reply/search) route through nativeScrollTarget; read receipts + jump-button count come from
    // the shared onChange(of: repo.items.count) handler on the container.
    private var nativeList: some View {
        // Read here, in the body, so the body is still asked again whenever anything a row is built
        // from changes (the key is every such value); the rows themselves are built by the list.
        let _ = uikitModelsKey()
        return NativeMessageList(
            rowIds: repo.items.map { $0.rowId },
            rowSignatures: rowSignatures,   // per-row content signature → list reconfigures only changed rows
            row: { id in
                guard let idx = repo.indexById[id], idx < repo.items.count else { return AnyView(EmptyView()) }
                return AnyView(rowView(at: idx, repo.items[idx], jumpTo: { jid in
                    jumpToQuotedOriginal(jid)
                }).padding(.horizontal, 12))
            },
            // UIKit bubble migration: plain 1:1 delivered text renders as a native UIKit cell. The models
            // are a frozen per-emission snapshot (routing can never flip between measure and render).
            // Built by the list from its own update step, not here in the body (see
            // `NativeMessageList.rowModelsProvider`: builds 974/975 ran out of stack here).
            rowModelsProvider: { (uikitModels, uikitModelCache.version) },
            historyHeader: groupHistoryCard?.view,
            historyHeaderKey: groupHistoryCard?.key,
            headerIsWholeChat: conversation?.isChannel == true && conversation?.postCount == 0 && repo.items.isEmpty,
            onTapLink: { url, rowId in routeThreadURL(url, rowId: rowId) },
            onTapQuote: { id in jumpToQuotedOriginal(id) },
            onTapStoryQuote: { rowId, replyId in
                guard let m = repo.items.first(where: { $0.rowId == rowId }), let r = m.replyTo else { return }
                openStory(replyId, r.authorId, anchorId: "replyquote-\(m.id)")
            },
            // OPEN LIKE THE REFERENCE APP: fly only the MEDIA out of its bubble, then reveal the
            // viewer. `MediaOpen.flyOrPresent` falls straight through to a plain presentation when
            // there is no live rect or no decoded image, so opening can never be blocked.
            onTapMedia: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                // A sticker opens its sheet: a Fariin one (owner 2026-10-17), and one somebody made
                // (owner 2026-10-19: Favorites and Edit Sticker).
                if m.isSticker {
                    if let s = m.sticker { stickerSheet = StickerSheetItem(sticker: s, message: m) }
                    return
                }
                // A GIF opens nothing — it plays where it sits. That is deliberate and it is also
                // why a gif keeps the double-tap-to-react shortcut that photos and videos give up.
                guard !m.isGif else { return }
                guard m.sendState == nil else { return }   // only delivered media opens
                // A video whose clip has not arrived yet draws its poster (see the builder) but has
                // nothing to play; without this it fell into the PHOTO branch below.
                guard m.type != "video" || m.isVideo else { return }
                let key = MediaOpenRects.key(.chat, m.id)
                if m.isVideo {
                    MediaOpen.flyOrPresent(
                        imageUrl: m.thumbUrl, rectKey: key, clip: MediaOpenRects.clipRect,
                        present: { MediaPresentGate.present { viewerVideo = m } })
                } else {
                    // Scoped key (.chat): All Media and the profile strip register the SAME ids.
                    MediaOpen.flyOrPresent(
                        imageUrl: m.imageUrl, rectKey: key, clip: MediaOpenRects.clipRect,
                        present: { openChatPhoto(m) })
                }
                lowerKeysForMedia()
            },
            // ALBUM TILES FLY TOO. A tile's rect is registered under "<messageId>-<index>", which is
            // exactly the `startId` the pager is handed — so the geometry was already there.
            onTapPill: { id in
                // Both view-once kinds take the photo pill's route: through the view-once cover,
                // whose audio branch is the voice page and whose dismissal is the consumption mark.
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                // ⛔ SPENT ON OPENING, NOT ONLY ON CLOSING — owner, 2026-09-29: "a view-once photo
                // opens many times". The mark lived only in the cover's onDismiss, fed by the
                // viewer's onAppear, and a single missed hop in that chain left the pill live for
                // ever. The local mark (and the repaint) happen here, at the tap, so the pill flips
                // to Viewed/Played now and cannot open twice. The server burn stays on close
                // (onDismiss), so the bytes are still there while the one view is happening.
                if m.viewOnce {
                    // Already spent: a pill drawn before the mark landed must not open it again.
                    guard !ViewedOnce.contains(m.id) else { return }
                    // ⛔ THE SENDER NEVER OPENS THEIR OWN, owner, 2026-11-07, replacing his
                    // 2026-10-03 "the sender gets one view too". My own view-once photo or voice
                    // note opens nothing (the builder also draws it untappable).
                    guard m.authorId != me else { return }
                    pendingViewOnceConsume = m
                    ViewedOnce.mark(m.id)
                    viewedOnceTick += 1
                }
                MediaPresentGate.present { viewerImage = m }
                lowerKeysForMedia()
            },
            // ⛔ THE GALLERY IS ONE SYNTHETIC MESSAGE PER TILE, NOT THE ALBUM MESSAGE. His report,
            // 2026-08-26: a single photo opens fine, an album tile opens black with a spinner that
            // never stops.
            //
            // `ImageViewerView` is handed `gallery.first { $0.id == startId } ?? gallery[0]`, and
            // `startId` is "<messageId>-<index>". This used to pass `[m]`, the album message, whose
            // own id never matches — so the viewer fell back to `gallery[0]`, the album itself, which
            // has no `imageUrl` of its own (its pictures live in `m.album`). A viewer asked to show a
            // message with no image shows black and waits.
            //
            // This is what the SwiftUI row's `openAlbumItem` did and the UIKit path never carried
            // over: explode the album into per-item image Messages keyed `"<messageId>-<index>"`,
            // which is exactly the key the tile's flight rect is registered under. The indices are
            // the ORIGINAL ones (`enumerated()` before `filter`), so a video among the photos does
            // not shift the ids away from the rects.
            onTapAlbumTile: { id, index in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                guard m.sendState == nil else { return }
                guard m.album.indices.contains(index) else { return }
                let it = m.album[index]
                let startId = "\(m.id)-\(index)"
                // A video tile plays full screen, from a synthetic video message keyed per item so
                // the cache stores each album video separately — the SwiftUI path's rule.
                if it.isVideo, let vurl = it.videoUrl, let venc = it.videoEnc {
                    let d: [String: Any] = ["type": "video", "videoUrl": vurl, "enc": venc.asDict,
                                            "thumbUrl": it.imageUrl, "thumbEnc": it.enc.asDict,
                                            "authorId": m.authorId, "width": it.width,
                                            "height": it.height, "duration": it.duration]
                    let vmsg = Message(id: startId, data: d, cid: cid, crypto: Crypto.shared)
                    MediaOpen.flyOrPresent(
                        imageUrl: vmsg.thumbUrl, rectKey: MediaOpenRects.key(.chat, startId),
                        clip: MediaOpenRects.clipRect,
                        present: { MediaPresentGate.present { viewerVideo = vmsg } })
                    lowerKeysForMedia()
                    return
                }
                let gallery: [Message] = m.album.enumerated().filter { !$0.element.isVideo }
                    .map { idx, im in
                        let data: [String: Any] = ["type": "image", "imageUrl": im.imageUrl,
                                                   "enc": im.enc.asDict, "authorId": m.authorId,
                                                   "width": im.width, "height": im.height]
                        return Message(id: "\(m.id)-\(idx)", data: data, cid: cid, crypto: Crypto.shared)
                    }
                MediaOpen.flyOrPresent(
                    imageUrl: it.imageUrl,
                    rectKey: MediaOpenRects.key(.chat, startId), clip: MediaOpenRects.clipRect,
                    present: {
                        MediaPresentGate.present {
                            albumViewer = AlbumViewerWrap(gallery: gallery, startId: startId)
                        }
                    })
                lowerKeysForMedia()
            },
            onTapFile: { id in
                if let m = repo.items.first(where: { $0.rowId == id }), m.sendState == nil { openFile(m) }
            },
            onToggleVoice: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                VoiceNotePlayer.shared.toggle(message: m, cid: cid, isMe: m.authorId == me)
            },
            onTapStoryReplyCard: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }), let r = m.replyTo else { return }
                // The card's OWN anchor, never the quote's — one message can carry both.
                openStory(r.id, r.authorId, anchorId: "storyreply-\(m.id)")   // matches StoryReplyChrome.anchorKey
            },
            onTapLinkCard: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                // A quoted channel post opens the post in its channel, when this reader may see it.
                if let q = m.quoteId {
                    openQuote(q)
                    return
                }
                guard let lp = m.linkPreview, let u = URL(string: lp.url) else { return }
                // A profile card's body goes where its button goes (owner, 2026-10-03).
                if let handle = LinkPreviewService.profileHandle(in: u) {
                    openProfileHandle(handle)
                    return
                }
                if openGroupLink(u) { return }
                if openStoryLink(u, rowId: id) { return }
                WebLink.open(u)   // the in-app Safari sheet, not a trip out to Safari
            },
            onTapLinkProfile: { id in
                // A group card's View Group / Open Group button: the same door as its body.
                if let m = repo.items.first(where: { $0.rowId == id }), let lp = m.linkPreview,
                   let u = URL(string: lp.url), openGroupLink(u) { return }
                guard let m = repo.items.first(where: { $0.rowId == id }), let lp = m.linkPreview,
                      let handle = URL(string: lp.url).flatMap({ LinkPreviewService.profileHandle(in: $0) })
                else { return }
                openProfileHandle(handle)   // see the note on it
            },
            onTapLocation: { id in
                if let m = repo.items.first(where: { $0.rowId == id }), let live = m.liveCard {
                    // Live location: my running share asks Stop / View; anything else opens the page.
                    if m.authorId == me, LiveDocState.running(card: live.until, doc: liveDocs[me]) {
                        // The app's own glass alert in the middle of the screen (owner 2026-11-13: the
                        // system dialog opened at the top, away from the card).
                        GlassConfirmDoor.show(title: "Live location",
                                              message: "Your location is being shared in this chat.",
                                              confirm: "Stop Sharing",
                                              second: "Open Live Map", onSecond: { liveMapOpen = true }) {
                            LiveLocationSharer.shared.stop(cid: cid)
                        }
                    } else {
                        liveMapOpen = true
                    }
                    return
                }
                guard let m = repo.items.first(where: { $0.rowId == id }), let loc = m.locationCard else { return }
                let q = (loc.label ?? "Shared Location")
                    .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Location"
                // WebLink deliberately does NOT sheet maps.apple.com: a shared location has to land
                // in the Maps app with the pin on it, not on a web page.
                if let u = URL(string: "http://maps.apple.com/?ll=\(loc.lat),\(loc.lon)&q=\(q)") {
                    WebLink.open(u)
                }
            },
            onTapPollResults: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }), m.poll != nil else { return }
                pollResultsFor = MessageRef(id: m.id)
            },
            onTapQuotes: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                // A bar showing only quotes (replies off, none written) opens on Quotes (2026-11-06 audit).
                let repliesOff = m.repliesOff(channelDefault: conversation?.repliesOff == true)
                quotesStartOnQuotes = repliesOff   // off: only Quotes (owner 2026-11-07)
                openReplies(MessageRef(id: m.id))
            },
            onTapForwardSource: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }), let f = m.forwardSource else { return }
                openForwardSource(f)
            },
            onTapContactCard: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }), let card = m.contactCard else { return }
                tappedMember = GroupInfoView.MemberAction(
                    id: card.uid, name: card.name, isAdmin: false)
            },
            onTapContactMessage: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }), let card = m.contactCard else { return }
                guard card.uid != me, ChatService.convId(me, card.uid) != cid else { return }
                AppRouter.shared.pendingChatName = card.name     // so a brand-new chat shows the name
                AppRouter.shared.pendingChatPhoto = card.photo   // and photo, not the placeholder
                AppRouter.shared.pendingChatId = ChatService.convId(me, card.uid)
                let other = card.uid
                Task { await ChatService.openConversation(uid: other) }   // 2026-09-24 audit: create it properly
            },
            onTapReactions: { id in
                if let m = repo.items.first(where: { $0.rowId == id }) {
                    if conversation?.isChannel == true { channelReactTarget = m } else { reactorsTarget = MessageRef(id: m.id) }
                }
            },
            // ⛔ A CHANNEL PILL REACTS ON TAP (owner 2026-10-29: "when user clicks that react it means
            // give react, don't open a sheet"). The pill's emoji becomes mine, or mine again comes
            // off; my pill is the highlighted one. Groups keep the reactors list.
            onTapReactionPill: { id, emoji in
                guard conversation?.isChannel == true, channelCanReact,
                      let m = repo.items.first(where: { $0.rowId == id }) else { return false }
                Haptics.impact(.light)
                sendChannelReaction(m.id, ChannelEmoji.same(myReaction(m), emoji) ? nil : emoji)
                return true
            },
            // A channel post's share button (owner 2026-10-29): the long-press menu's Forward.
            // The app's Share with sheet (owner 2026-10-31, his two screenshots): the grid of chats,
            // Copy Link (the channel's) and the system share, the post forwarded to who is picked.
            onTapShare: { id in
                if let m = repo.items.first(where: { $0.rowId == id }) { sharePost = m }
            },
            onTapRetry: { id in
                // 2026-09-24 decision D14: the tap asks Resend / Delete; the automatic retries still
                // call resend directly.
                if let m = repo.items.first(where: { $0.rowId == id }) { failedActionTarget = m }
            },
            // The same question, presented by the list from the red badge itself (2026-09-27);
            // `onTapRetry` above stays as the fallback. The message line is the dialog's own.
            failedActions: { id in
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return nil }
                let why: String? = SendQueue.isRefused(clientId: m.clientId ?? "") ? refusedReason(for: m)
                    : (!NetworkState.shared.isOnline ? "No internet connection. Check your connection and try again." : nil)
                return FailedMessageActions(message: why, resend: { resend(m) }, delete: { deleteForMe(m) })
            },
            onCancelUpload: { id in
                if let m = repo.items.first(where: { $0.rowId == id }) { cancelMediaSend(m) }
            },
            onToggleSelect: { id in
                if let m = repo.items.first(where: { $0.rowId == id }) { toggleSelect(m.id) }
            },
            onTapSender: { uid in
                // The channel's name on its own post does nothing (owner 2026-11-07: first it opened a
                // blank "User" sheet, then he asked for no page at all).
                if uid == cid { return }
                tappedMember = GroupInfoView.MemberAction(
                    id: uid, name: personName(uid), isAdmin: conversation?.isAdmin(uid) ?? false)
            },
            onTapCallRow: { id in
                // CONFIRM before calling back: a stray tap on a call row must never place a call
                // instantly. A LIVE row offers no call-back — that call is still happening.
                guard let m = repo.items.first(where: { $0.rowId == id }) else { return }
                let age = Date().timeIntervalSince(m.createdAt)
                let live = (m.callOutcome == "ringing" && age < 120)
                    || (m.callOutcome == "ongoing" && age < 4 * 3600)
                guard !live else { return }
                pendingCallBack = m.callVideo ? .video : .voice
            },
            onTapNoticeAction: { _, action in
                pendingKeyboardDismiss = false
                // A story mention card (owner 2026-10-16): the story flies out of its picture, the
                // way a story reply's card opens it. A story that has gone says so (`openStory`).
                if action.hasPrefix("storymention:") {
                    let msgId = String(action.dropFirst("storymention:".count))
                    if let m = loadedMessage(id: msgId), let sm = m.storyMention {
                        openStory(sm.id, m.authorId, anchorId: "storymention-\(msgId)")
                    }
                    return
                }
                // Asked again at the tap: the request may have been answered or lapsed since the
                // row was drawn.
                guard liveRestrictRequestId != nil else {
                    showJumpToast("This request is no longer open")
                    return
                }
                if action == MessageRowModelBuilder.restrictAccept { confirmRestrictAccept = true }
                if action == MessageRowModelBuilder.restrictReject { confirmRestrictReject = true }
            },
            onTapPinNotice: { id in
                pendingKeyboardDismiss = false
                // "<name> asked to turn off Restricted chat": answered from the notice, by the
                // person it was asked of, while it is still open (see `ChatRestrictions`).
                if id == MessageRowModelBuilder.restrictRequestTarget {
                    let c = ConversationsRepository.shared.conversations.first { $0.id == cid }
                    if let by = c?.pendingRestrictRequestBy, by != me, c?.restrictedByMe(me) == true {
                        showRestrictAnswer = true
                    } else {
                        showJumpToast("This request is no longer open")
                    }
                    return
                }
                // owner audit 2026-10-06 chat #10: a newer jump or the down arrow supersedes this one.
                jumpSeq += 1
                let seq = jumpSeq
                Task {
                    await repo.ensureLoaded(id)
                    await MainActor.run {
                        guard seq == jumpSeq else { return }
                        if repo.items.contains(where: { $0.id == id }) { flashAndScroll(id) }
                        else { showJumpToast("That message isn't available") }
                    }
                }
            },
            uikitMenu: { id in uikitMenu(for: id) },
            onUikitDoubleTap: { id in uikitQuickReact(id) },
            // CUSTOM LONG-PRESS MENU (experiment): every row's actions, the bar's config, and the
            // keyboard policy — close on open, restore on close, the reference app's keyboardWasActive model.
            // A channel's follower has no Select (owner 2026-10-31): nothing of theirs to pick for.
            customMenuActions: { id in
                let all = customMenuActions(for: id)
                return selectionShowsDelete ? all : all.filter { $0.title != "Select" }
            },
            customReactConfig: { id in customReactInfo(for: id) },
            onCustomReact: { id, selection in handleCustomReact(id, selection) },
            onMenuCloseKeyboard: {
                let wasUp = inputFocused
                if wasUp {
                    inputFocused = false
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                    to: nil, from: nil, for: nil)
                }
                return wasUp
            },
            onMenuRestoreKeyboard: { inputFocused = true },
            // STEP 6 REMOVED (owner's verdict, builds 408-411): the UIKit backgroundTap system made
            // the keyboard open/close feel wrong even with the instant-close gate, so tap-to-dismiss
            // is the 399 SwiftUI deferred gesture again — see listBody.
            onReachedTop: { repo.loadOlder() },
            selecting: selecting,   // selection-animation land gate (the checkbox slide isn't clobbered)
            wasSelecting: wasSelecting,   // the other half of their (isShowing / wasShowing) pair
            // The reference behavior (user-approved 2026-07-13, replacing open-at-bottom): with unread
            // messages, the FIRST open lands at the first unread — the same row anchorUnread marks with
            // the divider. Computed synchronously (unreadOnOpen seeds from the cached conversation) so
            // it's ready when the list performs its first open; consumed exactly once.
            initialScrollId: {
                // Arrived by tapping the floating voice bar: open ON the note that is playing rather
                // than at the bottom, so there is no jump to watch. Only when it is already loaded,
                // which is the usual case since you were just in this chat. Anything further back is
                // paged in and scrolled to by the `.task` below instead. Read, not consumed — the task
                // is the one place that clears it.
                if let target = focusMessageId ?? AppRouter.shared.pendingMessageId,
                   let row = repo.items.first(where: { $0.id == target })?.rowId {
                    return row
                }
                // owner audit 2026-10-06 chat #3: the SAME computation anchorUnread uses to place the
                // divider. This copy counted in `repo.messages`, which still holds the rows the
                // hidden / blocked / expired filters drop and the pin notices and system rows the
                // divider skips, so the open landed rows away from the divider, or (on a dropped
                // row) silently at the bottom with the divider still drawn above.
                // owner audit 2026-10-06 chat #51: the divider's own frozen id first. `unreadBoundary`
                // counts back from the end of the list, so every arrival moved its answer one row; once
                // the divider is placed (`anchorUnread`, once per open) the landing names that same row.
                if let id = firstUnreadId, let row = repo.items.first(where: { $0.id == id })?.rowId {
                    return row
                }
                // ⛔ THE ROWS ARE BEHIND THE CHAT (owner 2026-11-07: a notification tap opened ABOVE the
                // new message, on rows he had read). The counter already includes messages the cached
                // rows do not hold, so counting back from their end names a read row. Open at the
                // newest instead; the server's window then lands below it and the reader follows.
                if openAwaitsServer { return nil }
                // The same for a chat with nothing unread whose cache is behind (another of my
                // devices read or sent): the 1.5 s hold ran out, so land at the newest, never on a
                // saved row the server's window is about to bury.
                if openCacheBehind { return nil }
                if let row = unreadBoundary()?.rowId {
                    return row
                }
                // A notification tap goes to the newest, never to where the reader last left off.
                if openMid != nil { return nil }
                // ⛔ THIRD, WHERE THIS READER LEFT OFF — theirs, and the tier we did not have.
                // Their open priority is focus message, then the unread indicator, then the last
                // visible interaction restored to its own on-screen position. Only if that row is
                // still in the loaded window: anything further back is a paging problem, not a
                // landing one, and the newest is the honest answer for it.
                if let saved = ChatScrollStore.shared.position(for: cid),
                   repo.items.contains(where: { $0.rowId == saved.rowId }) {
                    return saved.rowId
                }
                return nil
            }(),
            // ⛔ ONLY WHEN THE SAVED BRANCH WON. Theirs gives each tier its own alignment: focus and
            // the unread indicator go in at `.top`, and only `scrollToLastVisibleInteraction` passes
            // the stored on-screen position. Read unconditionally, this landed the UNREAD DIVIDER at
            // whatever depth the saved row happened to hold — 300pt down the screen if that is where
            // the reader had been. A chat has to have both an unread divider and a saved position for
            // it to bite, which is an ordinary Tuesday.
            initialScrollOffset: {
                if focusMessageId != nil || AppRouter.shared.pendingMessageId != nil || openMid != nil || openCacheBehind { return nil }
                if unreadOnOpen > 0 { return nil }
                return ChatScrollStore.shared.position(for: cid)?.offsetFromTop
            }(),
            // The top inset that offset was measured against, so the list can tell whether the bar's
            // inset has arrived before it shows the restored row (owner, 2026-10-07: the reopen jump).
            initialScrollTopInset: {
                if focusMessageId != nil || AppRouter.shared.pendingMessageId != nil || openMid != nil || openCacheBehind { return nil }
                if unreadOnOpen > 0 { return nil }
                return ChatScrollStore.shared.position(for: cid)?.topInset
            }(),
            // ⛔ THE SAVED ROW IS NOT LOADED YET: hold the first land while the `.task` pages it in,
            // so the saved tier above can win when the land finally happens. See `savedRowNeedsPaging`.
            // ⛔ AND WHILE THE CACHE IS BEHIND THE CHAT, up to 1.5 s (owner 2026-11-07: a chat opened
            // from the list drew its old rows, then the message from a quarter of an hour ago popped
            // in). The server's window usually lands inside that, and the open then draws once, with
            // it. See `openCacheBehind`.
            holdFirstLand: (savedRowNeedsPaging && !savedRowPagingDone) || (behindHoldsLand && !behindHoldSpent),
            // The landing hold lasts until the server's window is in (capped in the list), because a
            // cold open's window lands after a fixed second would have run out (owner, 2026-10-07).
            liveWindowSettled: repo.serverWindowSettled,
            // Written from the list's own settle points, the only place that knows which row is at
            // the top of the viewport and by how much it is clipped.
            onReadingPosition: { position in
                if let position { ChatScrollStore.shared.save(cid, position) }
                else { ChatScrollStore.shared.clear(cid) }
            },
            // Voice notes download by themselves around what is on screen (2026-10-23).
            onViewportRows: { ids in
                MediaAutoDownloader.noteViewport(cid: cid, rowIds: ids, items: repo.items) { repo.indexById[$0] }
                // A channel's posts on screen count as seen (2026-10-28, ChannelViewQueue).
                // Followers and admins, and a visitor of a PUBLIC channel (owner 2026-10-29: "other apps
                // do that"; the server counts them too). A private channel's visitor is still refused.
                if let c = conversation, c.isChannel, !quiet,
                   c.users.contains(me) || ChannelFollows.shared.follows(cid) || c.isPublic {
                    ChannelService.warm(cid: cid)   // wake reactions and views before they are used
                    // Real posts only: no day lines or other drawn rows.
                    ChannelViewQueue.shared.note(cid: cid, ids: ids.compactMap { r in repo.indexById[r].map { repo.items[$0].id } })
                }
            },
            canSwipeReply: { id in
                // ⛔ NOT ON A STORY REACTION (owner 2026-10-13: "swipe reply still works"). The row
                // model's `canSwipeToReply` said no, but the swipe pan asks THIS closure and never read
                // the model, so the earlier fix had nothing listening to it.
                guest == nil && mayReplyHere && (repo.indexById[id].map { repo.items[$0].sendState == nil } ?? false)   // story react-bar emoji too (2026-11-08)
            },
            onSwipeReply: { id in
                if let idx = repo.indexById[id], idx < repo.items.count { beginReply(to: repo.items[idx]) }
            },
            // Multi-action swipe (2026-11-08): nil outside the gate, so everyone else keeps the
            // plain reply swipe.
            swipeMenu: { id in multiSwipeMenu(id) },
            onSwipeAction: { id, slot in runMultiSwipe(id, slot) },
            // Not while a quote jump is hunting for its original: that pages older history too, but
            // the person is looking at a bubble in the middle of the chat, not at the top of it. See
            // `ThreadRepository.jumpPagingInFlight`.
            // Nor while I sit at the newest messages (owner 2026-10-19: "every time I open a group
            // chat I see that loading"): a short first page pages older history on its own, and
            // that quiet fetch is not something to show. The spinner is for someone reading up.
            loadingOlder: repo.loadingOlder && !repo.jumpPagingInFlight && !isAtBottom,
            composerBarHeight: composerBarHeight,   // extra bottom clearance so the newest msg clears the bar
            // The recording's floating pause / continue — drawn and hit-tested by the LIST, which
            // owns the screen above the bar (see `MessageListController.setVoiceControl`).
            // Owner 2026-10-28, later the same day: "make the pause like before". The floating
            // pause / continue is back; the in-bar button (`stripControl`) is hidden.
            voiceControl: recordLocked ? (reviewingNote ? 2 : 1) : 0,
            onVoiceControlTap: { if reviewingNote { resumeRecording() } else { beginPreview() } },
            menuActionTick: menuActionTick,         // SwiftUI menu action fired → hold reloads through its dismissal
            sendTick: sendTick,                     // Send tapped → the list holds its offset until the row lands
            topOverlayHeight: searchActive ? 0 : pinBarHeight,   // floating date pill drops below the pin bar
            // How far the composer stands above the keyboard and its side inset, measured where it
            // is placed. The floating overlays sit on those instead of on the bottom safe area,
            // which no longer contains the bar. See `onComposerGeometry` in the controller.
            // ⛔ NOT WHILE A CHANNEL'S FOLLOWER BAR STANDS THERE (owner 2026-10-29: the down arrow sat
            // far above "You're following this channel"). The hidden composer still reports its own
            // height and overwrote the bar's (`ChannelFollowerBar` reports its top itself), as the
            // guest's Join bar already does.
            onComposerGeometry: { lift, side in
                if guest == nil && !channelFollowerBarShown { composerLift.set(lift) }
                if composerSide != side { composerSide = side }
            },
            onJumpButtonVisibility: { showJumpButton = $0 },
            isAtBottom: $isAtBottom,
            scrollTarget: $nativeScrollTarget,
            // The floating date pill is now rendered + updated in UIKit (NativeMessageList) directly from
            // the scroll callback. We only hand it a pure rowId → day-label mapping; no SwiftUI state is
            // written on scroll, so scrolling never re-runs the conversation tree.
            dayLabelFor: { id in repo.indexById[id].map { dayLabel(repo.items[$0].createdAt) } },
            // The bar's STATE still comes from here — the text, the banners, every action. Only its
            // PLACEMENT moved into the list's controller, which is the whole keyboard fix.
            composerState: canShowComposer ? composerState : nil,
            composerActions: composerActions,
            composerRecorder: recorder,
            // Only the system margin crosses; the list's controller derives the bar's rest and
            // keyboard insets from the keyboard band itself, inside the keyboard's animation.
            composerMargin: chromeMargin,
            cid: cid,
            // ⛔ LIFTED 2026-09-29 (see `dark`): a wallpapered chat follows the phone again, so the
            // UIKit half is no longer pinned either.
            forceDark: false,
            // Disable Sharing (2026-10-03). The chat's own listener starts false, so the first
            // frame also reads the cached chat-list copy: a restricted chat is never capturable
            // in the moment before that listener lands (2026-11-11).
            noScreenshots: repo.noScreenshots || (cachedConv?.noScreenshots ?? false),
            hidesHeaderBlur: preview,           // the long-press peek has no header (2026-10-11)
            // owner 2026-10-21 (the open jump): why these rows changed, keyed by the version that
            // produced them, so the list holds the reader still for a cache-to-server swap.
            updateReason: repo.itemsUpdateReason,
            updateReasonVersion: repo.itemsVersion,
            // Customize screenshot (owner 2026-11-13): the list reports the rows on screen.
            onScreenshotRows: offersCustomScreenshot ? { ids in offerCustomScreenshot(ids) } : nil
        )
        // ⛔ THE KEYBOARD MUST NOT REACH THE LIST THROUGH SWIFTUI'S SAFE AREA — owner, 2026-08-25,
        // build 681, GIF and "+" with the keyboard up: "the chat/message list jumps downward during
        // the transition", with a screenshot of the list already at its keyboard-down position while
        // the keys were a third of the way down.
        //
        // ⚠️ THE JUMP IS UISCROLLVIEW'S OWN CLAMP, AND IT HAPPENS BEFORE ANY ANIMATION. SwiftUI folds
        // the keyboard into the safe area it hands the hosted list; on a close it shrinks that safe
        // area, `.always` shrinks the adjusted bottom inset by the keyboard's height in the same
        // instant, and a scroll view whose offset is now past its maximum clamps it — unanimated,
        // outside the keyboard's animation block, before the layout guide has moved. On an OPEN the
        // inset only grows, nothing is out of range, nothing clamps: which is why only the close ever
        // jumped, and why it jumped on the OS that applies the safe-area change in one step. No
        // arithmetic in `updateInsets` can undo a clamp that ran before it was called.
        //
        // The reference app's list never has the keyboard in its safe area at all; its bar hangs
        // from `keyboardLayoutGuide` and the inset is written by hand inside the keyboard's block.
        // Ignoring the keyboard region here gives the list the same footing as theirs: the composer's
        // constraint to `view.keyboardLayoutGuide` is then the ONLY way the keyboard reaches this
        // list's geometry, and that way is animated by UIKit itself.
        // The container region was already ignored (full-bleed under both bars); the overlays on the
        // outer layer (jump arrow, recording bubble) keep their keyboard-aware placement because
        // this is applied to the list alone.
        .ignoresSafeArea(.keyboard)
    }

    // Native-list jump: flash the message (highlightId) and scroll the collection view to it.
    @State private var jumpToast: String?
    private func showJumpToast(_ msg: String) {
        withAnimation(.easeOut(duration: 0.2)) { jumpToast = msg }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation(.easeIn(duration: 0.25)) { if jumpToast == msg { jumpToast = nil } }
        }
    }

    // MARK: Customize screenshot (owner 2026-11-13)

    /// The rows caught by the last screenshot, while the pill offers to redo them.
    @State private var screenshotOffer: ScreenshotSnapshot?
    /// The editor, open over the chat.
    @State private var screenshotEditor: ScreenshotSnapshot?

    /// 1:1 chats and groups only. Not a channel, not the peek, not a visitor, and never a chat whose
    /// content is protected: there the screenshot is blank and redoing it would undo the protection.
    private var offersCustomScreenshot: Bool {
        guard !preview, guest == nil, !OfficialChannel.isOfficial(cid) else { return false }
        if conversation?.isChannel == true { return false }
        if repo.noScreenshots || cachedConv?.noScreenshots == true || conversation?.isRestricted == true { return false }
        // ⛔ ANY PROTECTION OFF-LIMITS (owner 2026-11-13: "Restricted chats, make sure it's safe").
        // Restricted Chat already sets noScreenshots for both people; a group's Protect Content
        // (no forwarding / no saving) is checked too, since the editor makes a shareable picture.
        if repo.noForwarding || repo.noSaving || cachedConv?.noForwarding == true || cachedConv?.noSaving == true { return false }
        return true
    }

    /// Called by the list with the rows that were on screen when the screenshot was taken. Only
    /// messages already decrypted on this phone are copied; nothing is fetched or sent.
    private func offerCustomScreenshot(_ rowIds: [String]) {
        guard offersCustomScreenshot, screenshotEditor == nil else { return }
        let messages = rowIds.compactMap { id in repo.indexById[id].map { repo.items[$0] } }
        let snap = ScreenshotSnapshot.make(
            cid: cid, messages: messages, me: me, isGroup: isGroup,
            readMillis: repo.otherLastReadMillis, deliveredMillis: repo.otherDeliveredMillis,
            iBlocked: repo.iBlocked, name: personName, dayLabel: dayLabel,
            rowModels: uikitModels)   // the chat's real rows, drawn as they are (owner 2026-11-13)
        guard !snap.messages.isEmpty else { return }
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { screenshotOffer = snap }
        let shown = snap.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            withAnimation(.easeIn(duration: 0.25)) { if screenshotOffer?.id == shown { screenshotOffer = nil } }
        }
    }

    @ViewBuilder private var screenshotOfferOverlay: some View {
        if let snap = screenshotOffer {
            LiftReader(box: composerLift) { lift, animated in
                // A glass bar the width of the composer, 8 pt above it (owner's reference video).
                ShotNoticeBar(title: "Screenshot saved", detail: "Remove messages or hide text",
                              action: "Customize") {
                    screenshotOffer = nil
                    screenshotEditor = snap
                }
                .padding(.horizontal, composerSide)
                .padding(.bottom, lift + 8)
                .animation(animated ? keyboard.systemAnimation : nil, value: lift)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    // Pin/unpin + the reference-style in-chat notice. E2EE-SAFE: the snippet rides the ENCRYPTED text
    // pipeline as a feature marker (a plaintext system message would leak content to the server).
    // Older builds render the unknown marker as the graceful "newer version" notice.
    private func togglePin(_ m: Message) {
        // A view-once item is never pinned: the bar would show its thumbnail on both phones.
        if m.viewOnce && !repo.pinnedMessageIds.contains(m.id) { return }
        if repo.pinnedMessageIds.contains(m.id) {
            Task { await ChatService.removePinnedMessage(cid, m.id) }   // the reference app posts no unpin notice
        } else if repo.pinnedMessageIds.count < Limits.pinnedMessagesPerChat {
            Task {
                await ChatService.addPinnedMessage(cid, m.id)
                // A pin notice is a NOTICE, not a message: it says something happened to a message
                // that is already in the conversation. Counting it lit up the other person's chat
                // row with a "1" for something nobody sent them.
                //
                // ⚠️ Only the pin. A poll and a location marker are messages the sender deliberately
                // put in the chat, so they count like any other — the fault was that all three went
                // through the same unconditional increment, not that notices and messages are alike.
                try? await ChatService.sendText(
                    cid: cid,
                    text: Message.pinMarkerText(messageId: m.id, label: Self.pinLabel(m)),
                    group: isGroup ? groupMembers : nil,
                    countsAsUnread: false)
            }
        }   // already at the pin max → ignore
    }

    // The notice's label, composed by the PINNER (who has the plaintext): a short quoted snippet for
    // text, a friendly noun for media — mirrors the reference app exactly.
    static func pinLabel(_ m: Message) -> String {
        if m.isImage || m.isAlbum { return "a photo" }
        if m.isVideo { return "a video" }
        if m.isAudio { return "a voice message" }
        if m.isFile { return "a file" }
        if m.isGif { return "a GIF" }
        let t = m.safeText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return "a message" }
        return t.count > 20 ? "\"\(t.prefix(20))…\"" : "\"\(t)\""
    }

    private func flashAndScroll(_ id: String) {
        nativeScrollTarget = repo.items.first { $0.id == id }?.rowId ?? id   // native list keys by rowId (clientId ?? id)
        // ⛔ THE FLASH ITSELF BELONGS TO THE LIST NOW — owner, 2026-10-08: "make it exactly how it
        // works" in the reference messenger. Its bubble dimmer fires when the list's scroll animation
        // ends (NativeMessageList `.message` → `performJumpHighlightIfNeeded`), so nothing here
        // guesses when the row has landed. `highlightId` is kept only for the in-chat search, which
        // marks the found word in the jumped-to row while the search is open.
        highlightId = id
        flashSeq += 1
        let seq = flashSeq
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard seq == flashSeq, highlightId == id else { return }
            highlightId = nil
        }
    }

    // MARK: - Message selection

    /// The SAME function the three lists in MainShell use, so a tick feels identical wherever you
    /// are in the app. This one had no animation and no haptic at all: it added to a Set and the
    /// checkbox changed between one frame and the next (owner 2026-08-16, comparing it against the
    /// chat list, which he had just called good).
    /// ⚠️ NO SPRING AND NO HAPTIC. Theirs writes the new state onto the view in the tap handler with
    /// `animated: false` and then updates the model; the list is not reloaded for a tick at all. The
    /// UIKit row already flips its own circle on the same frame as the finger
    /// (`setSelectedImmediately`), so this is only the model catching up behind it.
    ///
    /// This used to call `toggleTick`, the shared helper the three lists in MainShell use — a 0.24s
    /// spring plus a selection haptic per tap. Those lists still use it; the chat does not, because
    /// theirs does not. Wrapping the set change in an animation here also re-animated every row the
    /// signature touched, not just the one that was tapped.
    private func toggleSelect(_ id: String) {
        if selectedIds.contains(id) { selectedIds.remove(id) } else { selectedIds.insert(id) }
    }

    // MARK: - UI mode

    /// Is selection mode up right now — their `isShowingSelectionUI`.
    private var selecting: Bool { uiMode.hasSelectionUI }
    /// Was it up on the previous pass — their `wasShowingSelectionUI`. The rows keep their selection
    /// lane while EITHER is true, so the circle has a pass to slide out through before it is removed.
    private var wasSelecting: Bool { previousUIMode.hasSelectionUI }
    /// In-chat search, now a mode rather than its own flag.
    private var searchActive: Bool { uiMode == .search }

    /// THE ONE PLACE THE MODE CHANGES. Their `uiMode` setter, in the same order:
    ///
    ///  1. remember what it was, for `wasShowingSelectionUI`;
    ///  2. reset the selection — theirs calls `selectionState.reset()` on ANY change, including on
    ///     the way IN, which is why "Select" adds its message immediately after this returns and not
    ///     before;
    ///  3. move the mode;
    ///  4. schedule the pass that clears `previousUIMode`, which is their second `enqueueReload`.
    ///
    /// Step 4 is what actually takes the checkbox out of the cells. Without it the rows would sit
    /// forever in the "was showing" state, which still draws a circle.
    private func setUIMode(_ newValue: ChatUIMode) {
        let oldValue = uiMode
        guard newValue != oldValue else { return }
        // The reference moves its bottom panel on a 0.4 s spring; the rows keep their own 0.2 s slide.
        withAnimation(.spring(response: 0.4, dampingFraction: 1)) {
            previousUIMode = oldValue
            selectedIds = []
            uiMode = newValue
        }
        uiModeDidChange(oldValue: oldValue)
        // Selection has no text field, so the keyboard goes (owner 2026-11-01), as in the reference.
        // ⛔ NOT INSIDE THE TAP: resigning there redraws the thread on top of the tap handler, the
        // crash noted at `openGroupLink`. One run-loop turn later the tap has unwound.
        if newValue.hasSelectionUI {
            DispatchQueue.main.async { [self] in
                inputFocused = false
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            }
        }
    }

    private func uiModeDidChange(oldValue: ChatUIMode) {
        // Only a selection transition has a second pass to schedule. Theirs guards the same way:
        // `oldValue == .selection || uiMode == .selection`.
        guard oldValue.hasSelectionUI || uiMode.hasSelectionUI else {
            previousUIMode = uiMode
            return
        }
        let target = uiMode
        DispatchQueue.main.asyncAfter(deadline: .now() + MessageRowLayout.selectionAnimationDuration) {
            // A newer mode change during the animation owns the state; this pass is stale and must
            // not stamp an old value over it.
            guard uiMode == target else { return }
            previousUIMode = target
        }
    }

    private func exitSelection() { setUIMode(.normal) }

    /// ⛔ TAPPING A REPLY'S QUOTE, AND IT USED TO DO TWO CONTRADICTORY THINGS AT ONCE — his report,
    /// 2026-08-28: "quote reply is going loading… same time liar saying Original message was deleted".
    ///
    /// He is right on both counts, and they were two separate faults in the same eight lines:
    ///
    ///  1. IT SAID DELETED WHEN IT MEANT NOT FOUND. `ensureLoaded` walks back a page at a time and
    ///     gives up after twelve. Falling out of that loop means "I did not reach it in 480 messages",
    ///     which is the ordinary outcome for an old conversation — and it was reported as though the
    ///     message had been destroyed. A message that really was deleted is not missing at all: it is
    ///     still a row, carrying its own tombstone, and this now jumps to it so the app says so in the
    ///     one place that can prove it. The toast is kept only for the case it is true of.
    ///
    ///  2. IT SPUN THE WRONG SPINNER. See `loadingOlder` at the call site.
    ///
    /// Theirs resolves a quoted reply against a local database, so the tap is instant and the only
    /// outcomes are "go there" and a toast; the reason ours can take a moment is that we have no such
    /// database, which is a reason to be quiet about it, not to describe it wrongly.
    ///
    /// This was three copies before, one per tap path, and they had already drifted — the same way
    /// `canForward` had.
    private func jumpToQuotedOriginal(_ id: String) {
        // This tap was FOR the quote — keep the keyboard (theirs keeps it too). Cancels the list's
        // deferred tap-to-dismiss before it can run.
        pendingKeyboardDismiss = false
        // Already in the window: nothing to load, and nothing to narrate.
        if repo.items.contains(where: { $0.id == id }) { flashAndScroll(id); return }
        // ⛔ Sent while I had its author blocked — owner, 2026-10-04: say "Not available", never
        // fetch or show it. It stays hidden after the unblock, as it always has.
        if repo.isHiddenByBlock(id: id) { showJumpToast("Not available"); return }
        // Sealed before this phone's keys (owner 2026-11-10): left out of the chat, nothing to reach.
        if repo.isFromBeforeThisDevice(id: id) { showJumpToast("Original message not available"); return }
        // owner audit 2026-10-06 chat #10: the down arrow (or a newer jump) bumps `jumpSeq` while
        // this pages; the stale jump then neither scrolls nor toasts.
        jumpSeq += 1
        let seq = jumpSeq
        Task {
            await repo.ensureLoaded(id)
            await MainActor.run {
                guard seq == jumpSeq else { return }
                if repo.items.contains(where: { $0.id == id }) { flashAndScroll(id) }
                else if repo.isHiddenByBlock(id: id) { showJumpToast("Not available") }
                else if repo.isFromBeforeThisDevice(id: id) { showJumpToast("Original message not available") }
                else { showJumpToast("Original message isn't loaded") }
            }
        }
    }

    // Begin a reply (from the context menu OR the swipe-to-reply pan). Cancels any in-progress edit — they
    // can't both be active, or send would commit the edit and silently drop the reply.
    private func beginReply(to m: Message) {
        // The backstop for every door (swipe, menu, SwiftUI bubble): a story react-bar emoji takes no reply.
        guard !m.isStoryReaction else { return }
        if editingMessage != nil { editingMessage = nil; setInputSilently(Drafts.shared.text(cid)) }
        withAnimation(.easeInOut(duration: 0.22)) { replyingTo = m }
        inputFocused = true   // replying = you're about to type → open the keyboard
    }

    /// 2026-09-24 feature-audit (delete-message): the message being replied to was deleted for
    /// everyone while the reply bar was up. Sending would have copied its text or thumbnail into the
    /// new message's quote, keeping readable exactly what the delete removed. Drop the quote and say
    /// so, with the line the jump-to-message path already uses.
    private func dropDeletedReplyTarget() {
        guard let r = replyingTo, repo.items.first(where: { $0.id == r.id })?.deleted == true else { return }
        withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
        showJumpToast("That message is no longer available")
    }

    /// 2026-09-24 feature-audit (delete-message): THE one answer to "may I delete this for everyone".
    /// My own sent message, or, in a group, anyone's when I hold the admin "Delete messages" right
    /// (the owner always; a limited admin never the owner's). Mirrors `adminDeletesMessage` in
    /// firestore.rules. Never a pending send, a tombstone, a call record, or a synthetic album child
    /// ("<parent>-<n>": removing one album item is an author-only edit of the parent).
    /// Whether the long-press menu offers Delete at all (owner 2026-10-26): a group deletes only for
    /// everyone, so someone else's message I may not remove for all has no Delete there. An unsent
    /// message of mine can always go. A 1:1 always has it (Delete for Me).
    private func canDeleteHere(_ m: Message) -> Bool {
        guard isGroup else { return true }
        return m.sendState != nil || canDeleteForEveryone(m)
    }

    private func canDeleteForEveryone(_ m: Message) -> Bool {
        guard m.sendState == nil, !m.deleted, !m.isCall else { return false }
        // Remote limit (flags 2026-11-13, deleteForEveryoneHours, 0 = no window): my own message goes
        // for everyone only inside the window (no window in a channel or for a group admin who may
        // remove messages; see ChatService.ownDeleteForEveryoneOpen).
        if m.authorId == me { return ChatService.ownDeleteForEveryoneOpen(m, cid: cid) }
        guard let c = conversation, c.isGroup, c.adminCan(me, .deleteMessages),
              !isSyntheticAlbumChild(m) else { return false }
        return c.isOwner(me) || !c.isOwner(m.authorId)
    }

    /// A group notice an admin holding "Delete messages" may remove for everyone. Not a member's own
    /// "joined" or "left" line: those are about the room, and only its admins clear them.
    private func canDeleteNotice(_ m: Message) -> Bool {
        guard m.isSystem || m.pinNotice != nil, let c = conversation, c.isGroup,
              c.adminCan(me, .deleteMessages) || m.authorId == me else { return false }
        return canDeleteForEveryone(m)
    }

    /// 2026-10-19: a synthetic album child is "<parentId>-<n>" whose parent is a loaded message.
    /// The old test was "id has a dash", but a text's id is its UUID clientId, so every text had
    /// one and admins lost Delete for everyone on texts.
    private func isSyntheticAlbumChild(_ m: Message) -> Bool {
        guard let dash = m.id.lastIndex(of: "-"),
              Int(m.id[m.id.index(after: dash)...]) != nil else { return false }
        let parent = String(m.id[..<dash])
        return repo.items.contains { $0.id == parent }
    }

    /// owner 2026-10-18: does this delete open AdminDeleteSheet? A group, I hold "Delete messages",
    /// I may delete EVERY one of them for everyone, and at least one is another member's (not a
    /// system line). Anything else keeps the alert: a 1:1, my own messages only, a mixed selection
    /// with something I may only remove from my side.
    private func adminDeleteRequestFor(_ ms: [Message]) -> AdminDeleteRequest? {
        // Never in a channel (owner 2026-11-11: "this sheet is groups sheet not channel"): its
        // admins delete the channel's own posts, so there is no sender to report or sweep.
        guard let c = conversation, c.isGroup, !c.isChannel, c.adminCan(me, .deleteMessages), !ms.isEmpty,
              ms.allSatisfy({ canDeleteForEveryone($0) }),
              ms.contains(where: { $0.authorId != me && !$0.isSystem }) else { return nil }
        return AdminDeleteRequest(messages: ms)
    }

    /// owner 2026-10-18: "Delete all from": every LOADED message of these senders that I may delete
    /// for everyone. There is no server sweep yet, so older history this phone never loaded stays.
    private func loadedDeletable(by authors: [String]) -> [String: [String]] {
        let set = Set(authors.filter { $0 != me })
        var out: [String: [String]] = [:]
        for m in repo.items where set.contains(m.authorId) && !m.isSystem && canDeleteForEveryone(m) {
            out[m.authorId, default: []].append(m.id)
        }
        return out
    }

    /// owner 2026-10-18: Proceed on AdminDeleteSheet. The deletes go through the selection's own
    /// path (tombstones at once, four server calls at a time, put back and said on a refusal); then
    /// the spam reports, then the ban or the restriction, each its own write.
    private func applyAdminDelete(_ o: AdminDeleteOutcome) {
        if !o.deleteIds.isEmpty {
            selectedIds = Set(o.deleteIds)
            bulkDelete(everyone: true)
        }
        guard !o.reportSpam.isEmpty || !o.ban.isEmpty || !o.restrict.isEmpty else { return }
        let cid = self.cid
        let names = conversation?.names ?? [:]
        func nm(_ u: String) -> String { let n = names[u] ?? ""; return n.isEmpty ? "Member" : n }
        // No end date, as the reference app's sheet: the ~50 year sentinel the Mute "forever" uses.
        let forever = (ServerClock.now.timeIntervalSince1970 + 60 * 60 * 24 * 365 * 50) * 1000
        // A restriction that already has an end keeps it (audit 2026-10-20: a 1 hour mute changed
        // here became a forever one). The sheet starts from what they are held back from now.
        let nowMs = ServerClock.now.timeIntervalSince1970 * 1000
        let ends: [String: Double] = Dictionary(uniqueKeysWithValues: o.restrict.keys.compactMap { u in
            guard let t = conversation?.restrictedUntil[u], t > nowMs, t < forever - 86_400_000 else { return nil }
            return (u, t)
        })
        Task {
            for (a, ids) in o.reportSpam {
                await ChatService.reportSpam(reportedUid: a, cid: cid, messageIds: ids)
            }
            var refused = false
            for a in o.ban {
                do { try await ChatService.removeGroupMember(cid: cid, uid: a, name: nm(a)) } catch { refused = true }
            }
            for (a, f) in o.restrict {
                do {
                    try await ChatService.restrictMember(cid: cid, uid: a, name: nm(a), flags: f,
                                                         until: f.isEmpty ? 0 : (ends[a] ?? forever))
                } catch { refused = true }
            }
            var said: [String] = []
            if !o.reportSpam.isEmpty { said.append("Reported as spam") }
            if !o.ban.isEmpty { said.append(o.ban.count == 1 ? "\(nm(o.ban[0])) removed" : "\(o.ban.count) people removed") }
            if !o.restrict.isEmpty { said.append(o.restrict.count == 1 ? "\(nm(o.restrict.keys.first!)) restricted" : "\(o.restrict.count) people restricted") }
            let line = refused ? "Some of that couldn't be done" : said.joined(separator: ". ")
            await MainActor.run { showJumpToast(line) }
        }
    }

    // Does the current selection include any message I may delete for everyone (→ the option is
    // offered)? Tombstones don't count: they are already deleted for everyone (owner order), so a
    // selection of only placeholders offers Delete for Me alone, same as the single-message dialog.
    private var selectionHasMine: Bool {
        repo.items.contains { selectedIds.contains($0.id) && canDeleteForEveryone($0) }
    }

    /// 2026-09-24 feature-audit: how a mixed selection splits, for the confirmation's wording.
    private var selectionDeleteSplit: (everyone: Int, onlyMe: Int) {
        let picked = repo.items.filter { selectedIds.contains($0.id) }
        let n = picked.filter { canDeleteForEveryone($0) }.count
        return (n, picked.count - n)
    }

    // everyone == true: my messages are removed for everyone, others hidden locally (mixed selection).
    // everyone == false: every selected message is hidden locally only (Delete for Me).
    private func bulkDelete(everyone: Bool) {
        // 2026-09-24 feature-audit (delete-message): ALL AT ONCE, THEN THE SERVER IN PARALLEL. The
        // old loop awaited each message's whole delete (read, tombstone, every file) before marking
        // the next one, so ten photos flipped one by one. Now every bubble flips in this one pass,
        // the server calls run four at a time behind a selection that has already closed.
        var serverIds: [String] = []
        var pastWindow = 0   // my own, too old to go for everyone (remote limit deleteForEveryoneHours)
        for id in selectedIds {
            guard let m = repo.items.first(where: { $0.id == id }) else { continue }
            if everyone, m.authorId == me, m.sendState == nil, !m.deleted, !m.isCall,
               !ChatService.ownDeleteForEveryoneOpen(m, cid: self.cid) {
                pastWindow += 1
            }
            if everyone && canDeleteForEveryone(m) {
                serverIds.append(id)
            } else if !isGroup || m.sendState != nil {
                // A group has no Delete for Me (owner 2026-10-26): what I may not delete for all stays.
                deleteForMe(m)   // also cancels unsent messages properly
            }
        }
        // Tombstone locally FIRST, the same as the single-message path.
        // `let` copies: the Task below must not capture a mutable local.
        let toServer = serverIds
        let restorable = Set(toServer.filter { repo.markDeletedLocally($0) })
        // ⛔ THE SELECTION CLOSES AT ONCE, NO SPINNER (owner 2026-11-06: "when I delete selected
        // messages the buttons stay with a loading circle until it finishes; delete must not show
        // any loading"). The bubbles are already tombstoned above, which is the whole delete as far
        // as the screen is concerned; the server writes run behind it. A refusal that comes back
        // later restores those messages and says so in a toast over the chat.
        exitSelection()
        if pastWindow > 0 {
            showJumpToast(pastWindow == 1 ? "1 message is past the delete window"
                                          : "\(pastWindow) messages are past the delete window")
        }
        guard !toServer.isEmpty else { return }
        let cid = self.cid
        Task {
            let refused = await withTaskGroup(of: (String, Bool).self, returning: [String].self) { group in
                var queue = toServer[...]
                var out: [String] = []
                for _ in 0..<4 {
                    guard let id = queue.popFirst() else { break }
                    group.addTask { (id, await ChatService.deleteMessage(cid: cid, messageId: id)) }
                }
                while let result = await group.next() {
                    if !result.1 { out.append(result.0) }
                    if let id = queue.popFirst() {
                        group.addTask { (id, await ChatService.deleteMessage(cid: cid, messageId: id)) }
                    }
                }
                return out
            }
            guard !refused.isEmpty else { return }
            await MainActor.run {
                for id in refused where restorable.contains(id) { repo.restoreAfterFailedDelete(id) }
                showJumpToast("Some messages couldn't be deleted")
            }
        }
    }

    /// The header's Delete All: every message in this conversation, for me. Theirs is
    /// `threadDeletionManager.removeAllInteractions`; ours is the same "clear chat" write the group
    /// screen and the chat-list swipe already use, so there is one meaning of a cleared thread.
    private func deleteAllMessages() {
        // Closed at once, like a bulk delete (owner 2026-11-06: no waiting on the server).
        exitSelection()
        let cid = self.cid
        Task { await ChatService.deleteForMe(cid) }
    }

    /// THE one answer to "can this message be forwarded". Every forward path asks this and only this:
    /// the long-press menu, the selection bar's enabled state, and the bulk send itself.
    ///
    /// It is one function because it used to be three copies and they had already drifted. The
    /// long-press copy excluded view-once photos; the multi-select copy did not, so ticking a
    /// view-once photo in selection mode forwarded it to somebody else and the whole point of
    /// view-once was gone. The reference app keeps a single `isForwardable` on the selection item for exactly
    /// this reason (the reference implementation), and checks `wasRemotelyDeleted`,
    /// `isViewOnceMessage` and renderable content in that one place.
    ///
    /// - `sendState == nil`: still-sending messages have no id the other device has ever seen. Same
    ///   guard Reply, Edit, Pin and Info already share, for the reason written above the menu.
    private func canForward(_ m: Message) -> Bool {
        m.sendState == nil && !m.isCall && !m.isSystem && !m.deleted && !m.viewOnce
            && m.text != "🔒" && m.text != "…"   // unopened: a forward would send the placeholder itself
            && !repo.noForwarding   // Disable Sharing (2026-10-03), from this chat's own listener
    }

    /// Forward itself: also not a message that carries a quote (audit Q3). Its quote id is spent and
    /// tied to this message, so the copy lost the quote, and a quote with no words went as nothing,
    /// silently. Quote (of a channel post) still follows `canForward`.
    private func canForwardCopy(_ m: Message) -> Bool {
        canForward(m) && m.quoteId == nil
    }

    /// Disable Sharing › No Saving: no Copy, no Save, no Share in this chat (owner, 2026-10-03).
    private var savingAllowed: Bool { !repo.noSaving }

    // MARK: Multi-action swipe (2026-11-08, gated to @v, see `MultiSwipe`)
    //
    // The swipe's slots follow the long-press menu's own rules (`canForward`, `savingAllowed`,
    // view-once), and each slot runs the menu's handler for the same action.

    /// The slots one row offers, or nil for the plain reply swipe (outside the gate).
    private func multiSwipeMenu(_ id: String) -> MultiSwipe.Menu? {
        guard MultiSwipe.enabled, let idx = repo.indexById[id], idx < repo.items.count else { return nil }
        let m = repo.items[idx]
        // ⛔ PLAIN REPLY FOR STORY REPLIES AND PHOTOS (owner 2026-11-08: "story slide reply or image
        // slide reply, hide this bar"): no capsule, the swipe just replies, as before the feature.
        if m.replyTo?.isStatus == true || m.isImage || m.isAlbum || m.isVideo { return nil }
        return MultiSwipe.Menu(top: multiSwipeAction(MultiSwipe.Choice.up, m),
                               bottom: multiSwipeAction(MultiSwipe.Choice.down, m))
    }

    /// One outer slot: the action picked in Settings when it applies to this message, else the
    /// kind's own (`multiSwipeKindDefault`), which is also what Copy means for media (owner
    /// 2026-11-08: a photo's slot is Save). None hides the slot (dimmed, cannot be picked).
    private func multiSwipeAction(_ choice: MultiSwipe.Choice, _ m: Message) -> MultiSwipe.Action {
        switch choice {
        case .none: return .none
        case .copy: break
        case .forward: if canForwardCopy(m) { return .forward }
        case .share: if multiSwipeCanShare(m) { return .share }
        case .quote: if multiSwipeCanQuote(m) { return .quote }
        }
        return multiSwipeKindDefault(m)
    }

    /// The long-press menu's Quote rule: a channel post, not a service line, Quotes not off.
    private func multiSwipeCanQuote(_ m: Message) -> Bool {
        conversation?.isChannel == true && !m.isSystem && m.pinNotice == nil
            && conversation?.quotesOff != true && canForward(m)
    }

    /// Share = the system share sheet with the message, the gallery's `shareItem` per kind. Not
    /// under No Saving, not view-once, and not an album (one album shares as Save N Items instead).
    private func multiSwipeCanShare(_ m: Message) -> Bool {
        guard savingAllowed, m.sendState == nil, !m.viewOnce, !m.deleted, !m.isCall, !m.isSystem,
              !m.isAlbum else { return false }
        if m.isAudio || m.isVideo || m.isFile || m.isGif || m.isImage { return true }
        let plain = m.type == nil || m.type == "text" || m.type?.isEmpty == true
        return plain && !m.text.isEmpty && !m.isFeatureMarker
    }

    /// The fallback by kind: Copy for text, Save for a photo, video or album, Save to Files for a
    /// document. Anything else (voice, poll, sticker, GIF, location...) has none: the slot dims.
    private func multiSwipeKindDefault(_ m: Message) -> MultiSwipe.Action {
        guard savingAllowed, !m.viewOnce, !m.deleted, !m.isCall, !m.isSystem else { return .none }
        if m.isAlbum { return .save(count: max(m.album.count, m.localAlbum.count)) }
        if m.isImage || m.isVideo { return .save(count: 1) }
        if m.isFile { return .saveToFiles }
        let plain = m.type == nil || m.type == "text" || m.type?.isEmpty == true
        if plain, !m.text.isEmpty, !m.isFeatureMarker { return .copy }
        return .none
    }

    /// Released on a slot. Re-reads the message first, as the menu's handlers do: a delete or an
    /// edit may have landed while the finger was down.
    private func runMultiSwipe(_ id: String, _ slot: MultiSwipe.Slot) {
        guard let idx = repo.indexById[id], idx < repo.items.count else { return }
        let live = repo.items[idx]
        switch slot {
        case .reply:
            beginReply(to: live)
        case .top, .bottom:
            let choice = slot == .top ? MultiSwipe.Choice.up : MultiSwipe.Choice.down
            switch multiSwipeAction(choice, live) {
            case .none:
                return
            case .forward:   // the menu's Forward
                forwardIsQuote = false
                forwardTarget = live
            case .quote:     // the menu's Quote
                forwardIsQuote = true
                forwardTarget = live
            case .share:
                multiSwipeShare(live)
            case .copy:   // the menu's Copy, plus a toast: a swipe has no menu closing to say it worked
                TextFormat.copy(live.text, bold: live.boldRanges)
                showJumpToast("Copied")
            case .save:
                // A photo (or an album still uploading) goes through the menu's Save Image; a
                // video or a sent album through the Save to Photos savers.
                if live.isImage || !live.localAlbum.isEmpty {
                    Task { await saveImageToPhotos(live) }
                } else {
                    Task { @MainActor in
                        switch await AutoSaveToPhotos.saveNow(live, cid: cid) {
                        case .saved: Haptics.notify(.success); showJumpToast("Saved")
                        case .denied: photosDenied = true
                        case .failed: showJumpToast(live.isVideo ? "Couldn't save video" : "Couldn't save")
                        }
                    }
                }
            case .saveToFiles:
                saveFileToFiles(live)
            }
        }
    }

    /// The system share sheet with one message: the gallery's shareable form of it (text, the
    /// picture, or the decrypted file), presented on the top-most screen as the gallery does.
    private func multiSwipeShare(_ m: Message) {
        let cid = self.cid
        Task { @MainActor in
            guard let item = await MediaGalleryView.shareItem(m, cid: cid, index: 0) else {
                showJumpToast("Couldn't share"); return
            }
            guard let top = WebLink.topViewController() else { return }
            let vc = UIActivityViewController(activityItems: [item], applicationActivities: nil)
            if let pop = vc.popoverPresentationController {   // iPad: anchor it somewhere sensible
                pop.sourceView = top.view
                pop.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
            }
            top.present(vc, animated: true)
        }
    }

    /// A document into Files: the gallery's share copy (its sanitised name, the prefetched bytes
    /// when there are any), handed to the system's export picker.
    private func saveFileToFiles(_ m: Message) {
        let cid = self.cid
        Task { @MainActor in
            guard let url = await MediaGalleryView.shareFile(m, cid: cid) else {
                showJumpToast("Couldn't save the file"); return
            }
            guard let top = WebLink.topViewController() else { return }
            let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
            top.present(picker, animated: true)
        }
    }

    /// 2026-09-24 feature-audit: THE ONE EDIT RULE, read by both long-press menus and again at Save.
    /// The native menu used to check only author + window, so it offered Edit on bare media, voice
    /// notes, view-once, call rows and messages still sending. Edit follows the TEXT, not the type: a
    /// caption is sealed in the same `text` field, so any of my delivered messages WITH a body is
    /// editable inside the window; the server holds the same window (firestore.rules
    /// `editAllowedNow`, plus a small clock margin) and the same mute.
    private func canEdit(_ m: Message) -> Bool {
        // ⛔ NEVER A FORWARDED MESSAGE — owner, 2026-09-29, Edit offered on a forwarded Fariin post:
        // "never edit a forwarded message". Its words are somebody else's; the copy is mine to
        // send or delete, not to rewrite. (A forward back into its own chat is a plain message,
        // `ChatService.isForward`, and stays editable like any other of mine.)
        m.authorId == me && !m.forwarded && !iAmMuted && !m.deleted && !m.isAudio && !m.isCall && !m.isSystem
            && !m.isFeatureMarker && !m.viewOnce && !m.text.isEmpty && m.sendState == nil
            // ⛔ A CHANNEL POST HAS NO WINDOW (owner 2026-11-05): the owner and admins who post may
            // correct a post at any age, as in the reference app. Only admins post, so only they get
            // here. The rules' `editAllowedNow` drops the window for channels too.
            && (conversation?.isChannel == true
                || Date().timeIntervalSince(m.createdAt) < Limits.editWindowSeconds)
    }

    /// EVERY selected row must be forwardable, not merely one of them.
    ///
    /// It used to be `contains`, and that read the wrong way round: ticking a photo alongside a
    /// "You deleted this message" placeholder lit the arrow, then `bulkForwardStart` dropped the
    /// placeholder and sent one message where two were ticked. The count in the middle of the bar
    /// still said 2. Silently sending less than the person selected is worse than making them untick
    /// it, because they never find out. A tombstone stays SELECTABLE on purpose — the trash button is
    /// how you clear the placeholder off your own list — it just can't be part of a forward.
    ///
    /// The reference app's equivalent check is the same shape: empty is false, then one `guard
    /// item.isForwardable else { return false }` over every item.
    private var selectionIsForwardable: Bool {
        let picked = liveSelection
        guard !picked.isEmpty else { return false }
        // ⛔ THEIR CAP. `selectionCanBeForwarded` refuses more than 32 items outright, before it looks
        // at any of them: a forward is one composed message per recipient and there is a real limit
        // to what the send path will carry. Ours had no cap at all, so ticking a hundred messages
        // left the button live and handed the whole lot to the picker.
        guard picked.count <= Limits.maxForwardSelection else { return false }
        return picked.allSatisfy(canForwardCopy)
    }

    /// Their `selectionCanBeDeleted`. Empty is false, and then every item has to be something that
    /// CAN be deleted — a date header, an unread marker or a typing row is not.
    ///
    /// Ours asked only `!selectedIds.isEmpty`, which is the count and not the question. Rows that
    /// cannot be deleted are not selectable here today, so the two agree in practice; writing it as
    /// the predicate means they still agree when a new row type arrives.
    private var selectionCanBeDeleted: Bool {
        let picked = liveSelection
        guard !picked.isEmpty else { return false }
        // ⛔ A CALL ROW CAN BE DELETED — owner, 2026-09-27: "when I select messages the delete
        // button at the bottom does nothing". A call can be selected (its own menu has Select), so
        // one call in a selection of 76 disabled the trash for all of them, and the bar kept it red,
        // so it looked live. A single call already has Delete, and `bulkDelete` already sends calls
        // to delete-for-me (`canDeleteForEveryone` excludes them).
        // ⛔ AND ONLY WHAT I MAY DELETE (owner 2026-10-31: a channel follower selected a post and was
        // offered Delete; the server refused, but the button should never have been there). A group
        // deletes only for everyone, so each pick passes the long-press menu's own test.
        return picked.allSatisfy { $0.isSystem ? canDeleteNotice($0) : canDeleteHere($0) }
    }

    /// What Copy Link copies from a channel post's Share with sheet: the public link, else the
    /// channel's invite link when this phone knows it.
    private var channelShareLink: String {
        guard let c = conversation else { return "" }
        if c.isPublic, !c.publicName.isEmpty { return "https://fariin.com/" + c.publicName }
        if !c.inviteCode.isEmpty { return KulanApp.groupLink(code: c.inviteCode) }
        return ""
    }

    /// A channel's follower (not one of its admins): Select is for Forward, there is nothing to delete.
    private var selectionShowsDelete: Bool {   // also: whether Select is offered at all
        guard let c = conversation, c.isChannel else { return true }
        return c.users.contains(me)
    }

    /// The chat's own colour for a filled tick, matching what the row builder hands the UIKit rows.
    /// The selected messages that ACTUALLY still exist in the conversation. Everything about
    /// selection mode reads this rather than the raw id set, so a message that goes away while it is
    /// ticked cannot leave the count and the buttons describing different things.
    private var liveSelection: [Message] {
        repo.items.filter { selectedIds.contains($0.id) }
    }

    private var selectionTint: Color {
        guard let first = chatColorSpec?.colors.first else {
            return Color(hex: dark ? 0x0A84FF : 0x007AFF)   // Theme.defaultBubble
        }
        return Color(hex: first)
    }

    private func bulkForwardStart() {
        // Belt and braces: the button is already off unless every pick passes canForward.
        let msgs = repo.items.filter { selectedIds.contains($0.id) && canForwardCopy($0) }
            .sorted { $0.createdAt < $1.createdAt }
        guard !msgs.isEmpty else { return }
        bulkForward = msgs
    }

    // MARK: - In-chat search (top bar + step through matches)

    /// ⛔ IS ANY NAVIGATION STACK MID-SLIDE? (owner 2026-10-14, second report: the search keyboard
    /// still came in from the left.) The wait above asked the TOP view controller, which is the root
    /// hosting controller; its `transitionCoordinator` only looks at itself and its parents, never at
    /// the navigation controller inside it, so it was always nil, the wait ended at once and the
    /// keyboard rose 0.1s into the pop. This walks down to the navigation controllers themselves.
    private static func navigationIsMoving() -> Bool {
        func moving(_ vc: UIViewController?) -> Bool {
            guard let vc else { return false }
            if let nav = vc as? UINavigationController, nav.transitionCoordinator != nil { return true }
            if vc.children.contains(where: { moving($0) }) { return true }
            return moving(vc.presentedViewController)
        }
        let root = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.rootViewController }.first
        return moving(root)
    }

    private func activateSearch() {
        setUIMode(.search)
        searchTerm = ""; searchMatches = []; searchIndex = 0; lastSearchText = nil; searchAsList = false
        inputFocused = false
        Task {
            let corpus = await MessageSearch.loadChat(cid: cid, isGroup: isGroup, me: me)
            // ⛔ RE-RUN THE MATCHER. The field auto-focuses 0.15s below while this is still fetching
            // and decrypting up to a thousand documents, so anything typed in that window searched
            // only the loaded page — and retyping the same text could not fix it, because an
            // identical query is deduped away. "No results" that never filled in.
            await MainActor.run { searchCorpus = corpus; updateSearchMatches(force: true) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { searchFocused = true }
    }

    private func closeSearch() {
        searchFocused = false
        setUIMode(.normal)
        searchTerm = ""; searchMatches = []; highlightId = nil; lastSearchText = nil; searchAsList = false
        searchRun.cancel()   // a run still matching drops its answer
        // Leave the conversation where the last result was — no scroll restore on close.
    }

    /// Has the reader typed enough for a search to have actually run? The matcher needs two
    /// characters; below that there are no results because nothing was looked up, which is a
    /// different fact from "looked up and found nothing" and must not be reported as one.
    private var searchTermIsSearchable: Bool {
        searchTerm.count >= 2
    }

    // Recompute matches as you type — our search semantics:
    //  • minimum 2 characters (shorter queries clear results)
    //  • identical-query dedup (arrow keys / focus changes don't re-run the search)
    //  • token-prefix AND matching, case/diacritic/width-insensitive ("hel wor" matches "Hello World")
    //  • corpus (history) + the LIVE window merged, so a just-sent or just-edited message is instantly
    //    searchable (the index updates on write; our corpus snapshot alone would be stale)
    //  • capped at the newest 500 matches (default max results)
    //  • the focused position is PRESERVED across query refinement (clamped), measured from the newest
    //    end — clamp the previous index rather than yanking you back to the first result
    /// `force` skips the identical-query dedup. The dedup exists so arrow keys and focus changes do
    /// not re-run a search that cannot have changed — but that assumes the only thing a result
    /// depends on is the query, and the corpus and the live window are inputs too. Both of the
    /// callers that pass `force` are cases where the query is the same and the ANSWER is not.
    ///
    /// owner audit 2026-10-06 chat #4: `navigate: false` refreshes the results WITHOUT moving the
    /// list. The live-update caller used to end in `goToCurrentMatch()` like a keystroke, so every
    /// new message, reaction, tick or page pulled a reader who had scrolled away back to the match
    /// and flashed it again. Silent refreshes keep the focus on the same message where it survives.
    private func updateSearchMatches(force: Bool = false, navigate: Bool = true) {
        let q = searchTerm
        guard q.count >= 2 else {
            searchRun.cancel()   // a run still matching an older term drops its answer
            searchMatches = []; lastSearchText = nil
            return
        }
        if !force, q == lastSearchText { return }   // identical query → no re-run (dedup)
        lastSearchText = q
        let terms = ChatSearch.queryTerms(q)
        guard !terms.isEmpty else { searchRun.cancel(); searchMatches = []; return }

        // How far from the NEWEST match the user currently is (preserved across refinement).
        let distanceFromNewest = searchMatches.isEmpty ? 0 : max(0, (searchMatches.count - 1) - searchIndex)
        let focusedId = searchMatches.indices.contains(searchIndex) ? searchMatches[searchIndex].id : nil

        // ⛔ MATCHED OFF MAIN (perf audit T4): tokenizing the loaded window and filtering up to a
        // thousand messages ran on main per keystroke. The corpus and the window are value copies;
        // only the newest run's answer is taken, and only while the same term is still searched.
        searchRun.seq &+= 1
        let seq = searchRun.seq
        let run = searchRun
        // A superseded run that wanted to navigate hands that on to this one.
        let navigate = navigate || run.pendingNavigate
        run.pendingNavigate = navigate
        let corpus = searchCorpus
        let live = repo.items
        Task.detached(priority: .userInitiated) {
            let found = Self.searchMatching(corpus: corpus, live: live, terms: terms)
            await MainActor.run {
                guard seq == run.seq, searchActive, searchTerm == q else { return }
                run.pendingNavigate = false
                applySearchMatches(found, distanceFromNewest: distanceFromNewest, focusedId: focusedId,
                                   navigate: navigate)
            }
        }
    }

    /// The matcher itself, unchanged: the corpus and the live window merged (the window wins
    /// nothing: the first copy of an id is kept), token-prefix AND match, oldest first, newest 500.
    nonisolated private static func searchMatching(corpus: [InChatMessage], live: [Message],
                                                   terms: [String]) -> [InChatMessage] {
        var seen = Set<String>()
        var pool: [InChatMessage] = []
        for m in corpus where seen.insert(m.id).inserted { pool.append(m) }
        for m in live where !m.text.isEmpty && !m.viewOnce && seen.insert(m.id).inserted {
            pool.append(InChatMessage(id: m.id, text: m.text, authorId: m.authorId,
                                      date: m.createdAt, tokens: ChatSearch.tokens(m.text)))
        }
        let matched = pool
            .filter { ChatSearch.matches(tokens: $0.tokens, terms: terms) }
            .sorted { $0.date < $1.date }
        return Array(matched.suffix(500))   // keep the newest 500 (result cap)
    }

    private func applySearchMatches(_ found: [InChatMessage], distanceFromNewest: Int, focusedId: String?,
                                    navigate: Bool) {
        searchMatches = found

        guard !searchMatches.isEmpty else { return }
        searchIndex = max(0, (searchMatches.count - 1) - min(distanceFromNewest, searchMatches.count - 1))
        guard navigate else {
            if let focusedId, let i = searchMatches.firstIndex(where: { $0.id == focusedId }) { searchIndex = i }
            return
        }
        goToCurrentMatch()
    }

    private func stepSearch(_ delta: Int) {
        guard !searchMatches.isEmpty else { return }
        searchIndex = min(max(0, searchIndex + delta), searchMatches.count - 1)
        goToCurrentMatch()
    }

    private func goToCurrentMatch() {
        guard searchMatches.indices.contains(searchIndex) else { return }
        let id = searchMatches[searchIndex].id
        // Coalesce rapid next/prev taps (lastOnly load queue): each tap supersedes the one
        // before, so N fast taps land ONE scroll on the final target instead of racing N ensureLoaded
        // pagers + N scroll animations.
        searchJumpSeq += 1
        let seq = searchJumpSeq
        Task {
            // 2026-09-24 decision D5: page far enough to reach ANY match the search can return. The
            // corpus is the newest 1000 messages (loadChat) and a page is 60, so 18 pages covers it;
            // the default 12 stopped ~720 back and the arrow silently did nothing.
            await repo.ensureLoaded(id, maxPages: 18)
            await MainActor.run {
                guard seq == searchJumpSeq else { return }   // a newer jump superseded this one
                // THE REFERENCE APP'S RESULT NAVIGATION (user spec): jump to the match AND mark the found bubble —
                // the emphasis stays ~2s so the eye can land on which result was found, then fades
                // smoothly. flashAndScroll also translates id → rowId (the native list keys by rowId).
                // 2026-09-24 decision D5: still out of reach (or deleted meanwhile) says so, in the
                // wording the other jumps already use, instead of a silent no-op.
                if repo.items.contains(where: { $0.id == id }) { flashAndScroll(id) }
                else { showJumpToast("That message isn't available") }
            }
        }
    }

    /// What sits either side of the header, as the reference app's `updateBarButtonItems` decides
    /// it: audio and video (disabled while a call is up) normally; "Delete All" / Cancel and no back
    /// button in selection mode. The header itself stays up in both — theirs never touches the
    /// titleView when selection begins, and neither does this.
    private var navigationBar: ChatNavigationItem.Bar {
        if selecting {
            // ⛔ "DELETE ALL" DELETES THE CONVERSATION, NOT THE TICKED MESSAGES.
            //
            // Theirs is `didTapDeleteAll` → `removeAllInteractions(thread:)`: every message in the
            // chat, gone. It has nothing to do with what is selected, which is why it is ALWAYS
            // ENABLED — including with nothing ticked at all. Deleting the ticked messages is the
            // trash icon in the bottom bar, and that is the one their `selectionCanBeDeleted` gates.
            //
            // Ours pointed this button at the bulk-delete alert and greyed it out on an empty
            // selection, so it carried their label over our action and opened a dialog that said
            // "Delete 3 messages?" under a button that said Delete All.
            return .selection(deleteAll: { showDeleteAllConfirm = true },
                              deleteEnabled: true,
                              cancel: { exitSelection() })
        }
        // A channel, mine or one I follow: Search, top right (owner 2026-11-07). A follower's bell
        // went: the Mute bar at the bottom already does it, so the bell was the same button twice.
        if let conv = conversation, conv.isChannel,
           conv.users.contains(me) || ChannelFollows.shared.follows(conv.id) {
            return .custom([ChatNavigationItem.BarButton(
                id: "chsearch",
                image: "ic_search_outline",
                accessibilityLabel: "Search",
                action: { activateSearch() })])
        }
        let state = CallService.shared.state
        let callsEnabled = state == .idle || state == .ended   // their `currentCall == nil`
        if !isGroup && !otherUid.isEmpty {
            // 1:1 audit r2 check, 2026-10-08 (B4): live call with this chat's person = buttons stay
            // on, and startCall's same-person branch brings that call back instead of dialling.
            let liveWithThem = CallService.shared.otherUid == otherUid
                && (state == .outgoing || state == .active || state == .reconnecting)
            return .conversation(
                audio: { CallService.shared.startCall(to: otherUid, name: title, photo: photoUrl) },
                video: { CallService.shared.startCall(to: otherUid, name: title, photo: photoUrl, video: true) },
                callsEnabled: callsEnabled || liveWithThem)
        }
        // Group Settings "Start group call: Admins only": a member joins from the Join bar instead.
        // No calls in a channel (2026-10-28): it has followers, not people in a room.
        if isGroup && CallFeatures.groupCalls && !notAMember && !groupModHidesChat && conversation?.isChannel != true
            && (conversation?.canStartCall(me) ?? true) {
            return .conversation(audio: { startGroupCall(video: false) },
                                 video: { startGroupCall(video: true) },
                                 callsEnabled: callsEnabled,
                                 oneButton: true)   // one button, Voice / Video menu (owner 2026-10-20)
        }
        return .conversation(audio: nil, video: nil, callsEnabled: true)
    }

    /// The chat's wallpaper sheet, built outside the body's long modifier chain (it outgrew the
    /// type checker once the channel flag was added).
    private var wallpaperSheet: WallpaperPickerSheet {
        WallpaperPickerSheet(cid: cid, sharedGroup: isGroup, channel: conversation?.isChannel == true)
    }

    /// The profile's (or the group info page's) Search button.
    private func searchFromInfoPage() {
        showContactInfo = false   // pop back to the chat…
        // …then open search once the pop has LANDED — owner, 2026-10-08: the keyboard came
        // in from the left, cut off. A fixed 0.35s fired while the iOS 26 pop was still
        // sliding, and a keyboard raised mid-transition rides it sideways. Wait for the
        // navigation transition itself to end (checked every 50ms, at most 1.5s).
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 100_000_000)   // let the pop begin
            for _ in 0..<28 {
                guard Self.navigationIsMoving() else { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            activateSearch()
        }
    }

    /// A kind this member may not send right now, said in the composer's own notice (2026-10-19):
    /// a per-member restriction or the group's `memberSend` switch. True = held back.
    /// The group's switch for this kind first (2026-10-20, one per kind), then my own restriction
    /// (`r`, the admin's per-member switches; nil where there is none).
    /// Why the attach sheet's photo grid is closed to me: photos AND videos both off (for everyone,
    /// or for me alone). One of the two still on keeps the grid; the pick says why the other is not.
    private var attachMediaOffText: String? {
        guard isGroup, heldBackText(.sendPhotos, .photos) != nil, heldBackText(.sendPhotos, .videos) != nil
        else { return nil }
        if let conv = conversation, !conv.maySend(.photos, me) || !conv.maySend(.videos, me) {
            return "Photos and videos are off in this group."
        }
        return "An admin has turned off photos and videos for you."
    }

    private func heldBackText(_ r: Conversation.Restrict?, _ kind: Conversation.SendKind) -> String? {
        guard isGroup, let conv = conversation else { return nil }
        if !conv.maySend(kind, me) { return "Admins turned off \(kind.words) in this group." }
        if let r, conv.isRestricted(me, r, now: Date().timeIntervalSince1970 * 1000) {
            return "An admin has turned off \(kind.words) for you."
        }
        return nil
    }

    /// Slow mode (owner 2026-10-20): a member waits `slowModeSeconds` after their own last message.
    /// Admins are never slowed. The server's per-message trigger holds the same line (audit
    /// 2026-10-26 item 12); this says so before the send instead of after.
    private func slowModeHeldBack() -> Bool {
        guard let text = slowModeWaitText() else { return false }
        showSlowNotice(text)
        return true
    }

    /// When I may send again under slow mode, or nil when I may send now.
    private func slowModeUntil() -> Date? {
        guard isGroup, let conv = conversation, conv.slowsMember(me),
              let last = repo.items.last(where: { $0.authorId == me && !$0.isSystem }) else { return nil }
        let until = last.createdAt.addingTimeInterval(Double(conv.slowModeSeconds))
        return until > Date() ? until : nil
    }

    /// The slow-mode notice for a send now, or nil when it may go.
    private func slowModeWaitText() -> String? {
        guard let until = slowModeUntil() else { return nil }
        // m:ss over a minute, seconds under it (audit: 61 to 119 s read "2 min").
        let n = Int(until.timeIntervalSinceNow.rounded(.up))
        let wait = n >= 60 ? String(format: "%d:%02d", n / 60, n % 60) : "\(n) second\(n == 1 ? "" : "s")"
        return "Slow mode is on. You can send again in \(wait)."
    }

    /// ⛔ A TIP AT THE SEND BUTTON, NOT AN ALERT (owner 2026-10-27, the reference app's way): it
    /// pops above the send button for 3 s and the text stays in the field.
    private func showSlowNotice(_ text: String) {
        Haptics.impact(.light)
        slowTipDismiss?.cancel()
        slowTip = text
        let work = DispatchWorkItem { slowTip = nil }
        slowTipDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
    }

    /// Slow mode for a send from the "+" sheet (groups audit review 2026-10-26): the server removes a
    /// member's message inside the wait, so a send that is too soon, or that becomes `parts` messages,
    /// is refused before it goes. The sheet goes down first, then the notice.
    private func slowHeldBackInSheet(parts: Int = 1) -> Bool {
        guard isGroup, let conv = conversation, conv.slowsMember(me) else { return false }
        let text: String
        if parts > 1 {
            text = "Send one message at a time: one video, or up to \(Limits.albumMaxItems) photos as one album."
        } else if let wait = slowModeWaitText() {
            text = wait
        } else {
            return false
        }
        attachAfterClose = { showSlowNotice(text) }
        showAttachPanel = false
        return true
    }

    private func sendHeldBack(_ r: Conversation.Restrict?, _ kind: Conversation.SendKind) -> Bool {
        // Slow mode holds every kind back, not only typed text (audit 2026-10-20).
        if slowModeHeldBack() { return true }
        guard let text = heldBackText(r, kind) else { return false }
        restrictedNoticeTitle = "You're restricted in this group"
        restrictedNoticeText = text
        voiceRestricted = true
        return true
    }

    /// Photos or videos picked in the "+" sheet while that kind is off for me: the sheet goes down
    /// first, then the notice, so the alert is not lost under the sheet.
    private func mediaHeldBackInSheet(_ kinds: [Conversation.SendKind], parts: Int = 1) -> Bool {
        if slowHeldBackInSheet(parts: parts) { return true }
        guard let kind = kinds.first(where: { heldBackText(.sendPhotos, $0) != nil }) else { return false }
        // Said once the sheet is really down (its onDismiss), not on a guessed delay (audit).
        attachAfterClose = { _ = sendHeldBack(.sendPhotos, kind) }
        showAttachPanel = false
        return true
    }

    private func startGroupCall(video: Bool) {
        if groupCallDoorHandled() { return }
        // Nobody to ring (owner 2026-10-19), as on the group info page. A10: only once the
        // conversation has loaded; "not loaded yet" is not "alone" (the server checks anyway).
        if let c = conversation, c.users.count <= 1 { showSoloCall = true; return }
        // ⛔ A CALL STARTED IN A GROUP IS THE GROUP'S CALL, with any number of members (owner
        // 2026-10-20: the two-member shortcut placed a personal call, so the chat list and Calls said
        // "you called Zaki" for a call made in the group). The other member is rung by the group ring.
        InstantCover.run { showGroupCall = true }   // a cut, not a slide (owner, 2026-10-06)
        Task { await GroupCallService.shared.start(cid: cid, title: title, video: video) }
    }

    /// Join only joins (audit M-059, 2026-10-07): with `requireLive` an ended call is refused with
    /// "Call ended" instead of starting a new one that rings the whole group. Only the Call button creates.
    private func joinLiveGroupCall() {
        if groupCallDoorHandled() { return }
        InstantCover.run { showGroupCall = true }   // a cut, not a slide (owner, 2026-10-06)
        Task { await GroupCallService.shared.start(cid: cid, title: title, video: groupCallVideo, requireLive: true) }
    }

    /// A2/A3 (2026-10-23): this group's call already mine = bring it back (no second cover); another
    /// call running = "already in a call". True when the tap was answered here.
    private func groupCallDoorHandled() -> Bool {
        switch GroupCallService.shared.door(for: cid) {
        case .open: return false
        case .restore: GroupCallService.shared.restoreCall(); return true
        case .busy: GroupCallService.presentOverTop(GroupCallService.busyNotice); return true
        }
    }

    /// Who is in the call, asked of the server every 12 s while the bar shows: the media room's
    /// people (uids, mic on or off). Nothing outside the room hears who is speaking this second.
    private func followGroupCallPeople() async {
        guard groupCallActive, isGroup else { groupCallPeople = []; groupCallMicOn = []; return }
        let fn = Functions.functions(region: "me-central1").httpsCallable("groupCallPeek")
        var passAt = Date.distantPast
        while !Task.isCancelled, groupCallActive, !notAMember {
            // In the call myself: the bar is not shown, so nobody is asked (audit 2026-10-20).
            if GroupCallService.shared.isActive {
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                continue
            }
            // Owner 2026-10-28: Join sat on "Connecting…" while its pass was fetched. The pass is
            // fetched while the bar shows (and again every 4 minutes, inside its 5-minute life), so
            // Join lands at once, as answering a ring does (`prefetchJoin`).
            if Date().timeIntervalSince(passAt) > 240 {
                GroupCallService.shared.prefetchJoin(cid: cid)
                passAt = Date()
            }
            if let r = try? await fn.call(["cid": cid]), let d = r.data as? [String: Any],
               let list = d["people"] as? [[String: Any]] {
                let uids = list.compactMap { $0["uid"] as? String }
                let mics = Set(list.filter { $0["mic"] as? Bool == true }.compactMap { $0["uid"] as? String })
                if uids != groupCallPeople { groupCallPeople = uids }
                GroupCallService.shared.noteCallPeople(cid: cid, uids: uids)
                if mics != groupCallMicOn { groupCallMicOn = mics }
            }
            try? await Task.sleep(nanoseconds: 12_000_000_000)
        }
    }

    // Watch the group's call doc so a "Join call" bar appears when a call is active.
    private func startGroupCallListener() {
        groupCallListener?.remove()
        groupCallListener = FirestoreHub.db.collection("groupCalls").document(cid)
            .addSnapshotListener { snap, _ in
                let d = snap?.data()
                // B11 (2026-10-23): no 4-hour guard on the phone's clock any more; it hid the bar on a
                // real call past 4 h. Zombies (last person crashed) are closed by the server's sweep,
                // which shuts any active doc whose media room is empty.
                let active = (d?["active"] as? Bool) ?? false
                groupCallActive = active
                groupCallVideo = (d?["video"] as? Bool) ?? false
            }
    }

    // Custom attach panel — slides up from the + button.
    // Top: one-tap recents strip (camera-roll photos + videos). Below: the pickers.
    private var attachPanel: some View {
        // THE BAR FLOATS, AND THE PHOTOS RUN UNDER IT (owner 2026-08-13: "make it floating without
        // background, must see what's underneath scrolling").
        //
        // It used to be the second row of a VStack, which is a slot: the grid stopped above it and
        // the sheet's own background filled the strip around it, so the bar sat ON something. As a
        // bottom safe-area inset it is the same thing the caption bar inside the strip already is —
        // the grid keeps its full height and simply inherits the bar's height as content inset, so
        // nothing is ever hidden at rest and everything slides under the glass while you scroll.
        VStack(spacing: 0) {
            // (No custom grabber — the sheet's SYSTEM drag indicator already shows one; drawing our own
            // capsule produced the "two lines" at the top.)
            // Grid: X + "Recents ▾" album dropdown header, Camera tile, then recent photos/videos.
            AttachRecentsStrip(
                // `onCamera` is gone with the grid's camera tile — Camera is a tile in `sourceBar`
                // now and goes through `attachTile`, which already closes the sheet and waits the
                // same 0.35s before opening the next screen.
                onClose: { showAttachPanel = false },
                onPickPhoto: { ui, assetId, load in
                    if mediaHeldBackInSheet([.photos]) { return }
                    openAttachPhoto(ui, assetId: assetId, load: load)
                },
                onPickVideo: { poster, assetId, load in
                    if mediaHeldBackInSheet([.videos]) { return }
                    openAttachVideo(poster: poster, assetId: assetId, load: load)
                },
                onSendVideos: { urls, caption in
                    if mediaHeldBackInSheet([.videos], parts: urls.count) { return }
                    showAttachPanel = false
                    // SELECT + Send → send each selected video directly (no editor). The caption rides
                    // ONCE, on the first video (was duplicated onto every video in the batch).
                    Task {
                        var cap = caption
                        for url in urls { await sendVideo(from: url, caption: cap); cap = "" }
                    }
                },
                onSendAlbum: { imgs, caption, viewOnce, hd in
                    // It had no check at all (groups audit review 2026-10-26); an album over the cap
                    // goes as several messages.
                    let parts = (imgs.count + Limits.albumMaxItems - 1) / Limits.albumMaxItems
                    if mediaHeldBackInSheet([.photos], parts: parts) { return }
                    showAttachPanel = false
                    // Selected via checkboxes + captioned inline: 1 photo → send as one (caption + optional
                    // view-once); 2+ → send as one album with the caption (view-once is single-photo only).
                    Task {
                        if imgs.count == 1, let d = imgs[0].jpegData(compressionQuality: 0.9) {
                            await sendPhoto(d, viewOnce: viewOnce, caption: caption, quality: PhotoQuality(hd: hd))
                        } else if imgs.count >= 2 {
                            await sendAlbum(imgs, caption: caption, hd: hd)
                        }
                    }
                },
                onSendMixed: { items, caption, clientId, hd in
                    let hasVideo = items.contains { if case .video = $0 { true } else { false } }
                    let hasPhoto = items.contains { if case .image = $0 { true } else { false } }
                    if mediaHeldBackInSheet((hasPhoto ? [.photos] : []) + (hasVideo ? [.videos] : [])) { return }
                    // SELECT + Send with a mix (or 2+) → ONE grouped album message (photos + videos).
                    showAttachPanel = false
                    Task {
                        var ordered: [SendMedia] = []
                        for it in items {
                            switch it {
                            case .image(_, let ui): ordered.append(.image(ui))
                            case .video(_, let url, let thumb, let dur):
                                ordered.append(.video(url: url, thumb: thumb ?? UIImage(), duration: dur))
                            }
                        }
                        await sendMixedGroup(ordered, caption: caption, hd: hd, clientId: clientId)
                    }
                },
                // The bubble the sheet posted on the Send tap, from its own grid thumbnails.
                onOptimisticGroup: { thumbs, isVideo, caption, clientId in
                    showAttachPanel = false
                    let previews = thumbs.map { $0.jpegData(compressionQuality: 0.7) ?? Data() }
                    repo.addPending(Message(localAlbum: previews, caption: caption, authorId: me,
                                            clientId: clientId, sendState: .sending,
                                            localAlbumIsVideo: isVideo))
                },
                onOptimisticFailed: { clientId in repo.markFailed(clientId: clientId) },
                onOpenMedia: { items, tapped in
                    // Tapping media while selecting → the mixed approval pager. A single item keeps its
                    // dedicated editor (image editor / video trim editor); 2+ open the pager. All open OVER
                    // the media sheet (sheet stays underneath) so X returns to it instead of the chat.
                    // ⛔ OUT OF THE TILE HERE TOO — owner 2026-10-14: with a selection, a tap still slid
                    // the page up from the bottom. Every one of these now flies out of the tapped tile.
                    if items.count == 1, case .image(let id, let ui) = items[0] {
                        openAttachPhoto(ui, assetId: id)
                    } else if items.count == 1, case .video(let id, let url, let thumb, _) = items[0] {
                        let load = AttachVideoLoad()   // the file is already here
                        load.deliverPlayback(url); load.deliverFile(url)
                        openAttachVideo(poster: thumb, assetId: id, load: load)
                    } else {
                        openAttachSelection(items, tapped: tapped)
                    }
                },
                onCaptionFocused: { attachExpandTick &+= 1 },
                hasSelection: $recentsHasSelection,
                // Declared last on the strip, so it goes last here — Swift matches these by position
                // as well as by name.
                removedIds: deselectedIds,
                showAlbums: $attachShowAlbums,
                inAlbum: $attachInAlbum,
                albumsInstant: $attachAlbumsInstant,
                onScrolledARow: { attachGridScrolled = $0 },
                sheetFull: attachSheetFull)
                // (The back swipe out of a folder is the SYSTEM's now: the folder is a page pushed
                // inside the strip — owner, 2026-10-04, "use the native Apple swipe". See
                // `AttachRecentsStrip.selectAlbum` and `FolderNavHost`.)
                // ⛔ NO TOP PADDING — owner, 2026-09-02, "no header". This 10 held the sheet's own
                // header clear of the grabber. With the header gone it is a strip of empty sheet
                // above the photos, which is the exact thing he has rejected twice before.
                // Source row (Camera/GIF/Files/Location + Album) — HIDDEN while items are selected
                // (the caption + Send bar inside the strip takes its place, and two bottom bars is
                // one too many).
                // ⛔ A PINNED LAYER, NOT A SAFE-AREA INSET — owner, 2026-09-28, twice: "when I tap the
                // Album button the attach bar starts disappearing and comes back seconds later; don't
                // hide it, and the same on the back button". The row rode `safeAreaInset`, which is
                // re-derived whenever the strip swaps its scroll view (grid ↔ album list), and the
                // whole row (bar AND Album button) went with each swap. It is an overlay on the
                // strip's bottom edge now, drawn all the time, and the photos keep the same room
                // under it as a content margin (the bar less its dip into the edge, as the inset
                // gave them). With a selection the row is hidden and the margin is 0: the caption
                // bar inside the strip takes that place, as before.
                .contentMargins(.bottom, recentsHasSelection ? 0 : Self.attachBarHeight - Self.composerRestDip,
                                for: .scrollContent)
                // ⛔ PHOTOS AND VIDEOS OFF FOR ME HERE (owner 2026-10-20): the grid gives way to one quiet
                // line saying so, before anything is picked. File, Location and the rest stay in the
                // bar below, each with its own switch.
                .overlay {
                    if let why = attachMediaOffText { AttachMediaOffNotice(text: why) }
                }
                .overlay(alignment: .bottom) { sourceBar }
                // ⛔ THE CLOSE SITS TOP-LEFT OF THE SHEET — owner 2026-10-14: "top left, 44, liquid
                // glass". Shown only at full height once the grid has been scrolled a row; it fades in
                // and out, the album button is untouched. Owner 2026-10-14 later: the same in the
                // folder list and inside a folder, exactly as in Recents (the folder list reports its
                // own scrolling; a folder uses the same grid).
                .overlay(alignment: .topLeading) {
                    if attachSheetFull && attachGridScrolled {
                        CloseXButton(diameter: 44) { showAttachPanel = false }
                            .padding(.leading, 12)
                            .padding(.top, 12)
                            .transition(.opacity)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: attachSheetFull && attachGridScrolled)
                // Switching between Recents, the folder list and a folder starts the count again: the
                // view now showing reports its own scrolling from the top.
                .onChange(of: attachShowAlbums) { _, _ in attachGridScrolled = false }
                .onChange(of: attachInAlbum) { _, _ in attachGridScrolled = false }
        }
        // Single-image editor presented OVER the media sheet (the sheet stays underneath): X dismisses
        // only the editor → straight back to the sheet to pick another image. Send delivers the photo
        // AND closes the sheet, landing in the chat.
        // Send from an editor OVER the sheet: the editor does NOT self-dismiss (selfDismissOnSend: false);
        // closing the SHEET tears down the whole stack in one motion. When the editor dismissed itself
        // first, the sheet re-appeared for a beat before closing (the flash the user reported).
        .fullScreenCover(item: $panelEditImage) { wrap in
            ChatImageEditor(source: wrap.image,
                            onSend: { data, caption, hd, viewOnce in
                                Task { await sendPhoto(data, viewOnce: viewOnce, caption: caption, quality: PhotoQuality(hd: hd)) }
                                showAttachPanel = false
                            },
                            selfDismissOnSend: false,
                            sourceKey: wrap.sourceKey,
                            arrival: wrap.arrival ?? EditorArrival(landed: true))
            // Clear, so a drag-close fades the editor down to the SHEET underneath, not to black.
            // The editor paints its own black at rest.
            .presentationBackground(.clear)
        }
        // Single-video trim editor OVER the sheet: X returns to the sheet; Send delivers + closes the sheet.
        .fullScreenCover(item: $panelVideoApprove) { wrap in
            let send: (URL, String, Bool) -> Void = { finalURL, caption, hd in
                Task { await sendVideo(from: finalURL, caption: caption, hd: hd) }
                showAttachPanel = false
            }
            Group {
                if let load = wrap.load {
                    // Opened on its poster while the file is still arriving (see openAttachVideo).
                    VideoApprovalView(pending: load, onSend: send, selfDismissOnSend: false,
                                      sourceKey: wrap.sourceKey, poster: wrap.poster,
                                      arrival: wrap.arrival ?? EditorArrival(landed: true))
                } else {
                    VideoApprovalView(url: wrap.url, onSend: send, selfDismissOnSend: false,
                                      sourceKey: wrap.sourceKey, poster: wrap.poster,
                                      arrival: wrap.arrival ?? EditorArrival(landed: true))
                }
            }
            // Clear, so a drag-close fades the editor down to the SHEET underneath, not to black.
            // The editor paints its own black at rest.
            .presentationBackground(.clear)
        }
        // Mixed approval pager OVER the sheet: X returns to the sheet; Send delivers the group + closes it.
        .fullScreenCover(item: $panelMediaApprove) { wrap in
            MediaApprovalView(items: wrap.items,
                              onRemove: { deselectedIds.insert($0) },
                              onSend: { ordered, caption, hd in
                                  Task { await sendMixedGroup(ordered, caption: caption, hd: hd) }
                                  showAttachPanel = false
                              },
                              selfDismissOnSend: false,
                              startPage: wrap.start,
                              arrival: wrap.arrival)
            .presentationBackground(.clear)   // the pager paints its own black at rest
        }
        // Multi-VIDEO editor OVER the sheet (all-video selections): the single video editor's exact page
        // + the thumbnail rail. Sends each clip in order; the caption rides once, on the first.
        .fullScreenCover(item: $panelMultiVideo) { wrap in
            VideoApprovalView(clips: wrap.clips, onSendMulti: { urls, caption, hd in
                Task {
                    var cap = caption
                    for u in urls { await sendVideo(from: u, caption: cap, hd: hd); cap = "" }
                }
                showAttachPanel = false
            }, selfDismissOnSend: false, onRemove: { deselectedIds.insert($0) },
               start: wrap.start, arrival: wrap.arrival)
            .presentationBackground(.clear)   // the editor paints its own black at rest
        }
    }

    /// The sources row, as the panel's bottom bar. NOTHING paints behind it: the capsule is the only
    /// surface, so the grid runs under the glass while you scroll (owner 2026-08-13, "make it
    /// floating without background, must see what's underneath scrolling").
    ///
    /// ONE BAR, NOT THREE BUTTONS, which was the round before this one. Each source used to be its
    /// own 76×50 glass capsule with its label hanging BELOW it, so three actions read as three loose
    /// blobs with words underneath. Theirs is a single glass bar with the sources INSIDE it, icon
    /// over label: the glass belongs to the bar, not to each button.
    ///
    /// COMPACT, AND IT GROWS WHEN THERE IS SOMETHING TO GROW FOR (his call, 2026-08-14, circling the
    /// empty half of the glass). Three sources cannot fill a full-width capsule, and a bar that is
    /// mostly empty surface reads as one waiting for content.
    ///
    /// ⚠️ NO ScrollView, and NO `maxWidth` on the pill. A scroll view takes the whole width by
    /// definition, which is what made the capsule full width; and a finite maxWidth would inflate it
    /// rather than cap it — the call bubble taught that the same night. The pill hugs its tiles and
    /// two spacers centre it. Four tiles (GIF · Files · Location · Poll in a group) come to about
    /// 300pt, which still fits the narrowest phone we build for; the day a fifth arrives, the scroll
    /// view comes back.
    /// ⛔ THE REFERENCE APP'S OWN NUMBERS, READ FROM ITS SOURCE — owner, 2026-08-24, after asking
    /// for them rather than for an eyeball match. Their attachment panel states all of these:
    ///
    ///   icon        30 × 30      (`iconSize`)
    ///   label       10pt medium  (`titleFont = Font.medium(10.0)`)
    ///   bar height  62           (`glassPanelHeight`)
    ///   bar bottom  the layout's own `insets.bottom` and nothing added
    ///
    /// ⚠️ THE BOTTOM IS A RULE, NOT A NUMBER, and it is the one that was actually different. Ours
    /// added a flat 10 ON TOP of the inset the sheet already carries, so the bar floated ten points
    /// higher than theirs on a phone with a home indicator and sat level with it on one without.
    /// Theirs composes the bar's height from the inset itself. Dropping our 10 is what makes the two
    /// agree on every device instead of on one.
    /// ⛔ **52 — OWNER, 2026-09-02: "attach bar and album button Is Looks big Fix like 52 make it".**
    /// It was 62, the reference app's `glassPanelHeight`, read from their source on 2026-08-24. His
    /// number now beats theirs: the bar shares its row with the Album button since this morning, and
    /// two 62pt objects side by side are heavier than the one centred capsule that number was
    /// measured for. The Album button reads this too, so both moved together as he asked.
    /// ⛔ 56 — owner, 2026-09-02, with the row ringed: "attach bar and Album button make it 56pt".
    /// His number, third setting for this bar (62 → 52 → 56), and the Album button reads the same
    /// constant so the two still move together.
    private static let attachBarHeight: CGFloat = 56
    /// ⛔ **FORCED BY THE BAR HEIGHT ABOVE — not a second opinion about icon size.**
    ///
    /// A tile is `attachBarHeight - 8` tall and stacks icon + 4 + label(12). At 62 the tile was 54
    /// and held a 30pt glyph with room to spare. At 52 the tile was 44 holding 46 — **two points of
    /// overflow**, which SwiftUI resolves by squeezing the LABEL, so the words would have gone fuzzy
    /// rather than anything looking obviously wrong; 26 was what fixed that.
    ///
    /// At 56 the tile is 48 and 28 + 4 + 12 = 44 fits with two points spare, so his four extra
    /// points of bar go into the glyph rather than into more air around it.
    ///
    /// ⚠️ THE TWO ARE ONE MEASUREMENT. Move the bar and this moves with it, every time.
    private static let attachIconSize: CGFloat = 28

    /// ONE TILE'S WIDTH, AND IT HAS TO BE ARITHMETIC NOW — owner, 2026-09-02.
    ///
    /// 72 was safe while the bar was three tiles centred in the whole width. It is not free any
    /// more: Camera made a fourth, and the bar now shares its row with the Album button, so the
    /// space it has is the screen less that button, the gap and both margins — 52 + 12 + 32 = 96.
    /// (It was 106 while the button was 62; his 2026-09-02 resize bought the bar ten points.)
    ///
    /// On his 428pt phone (measured, [[kulan-fill-image-sizes-its-parent]]):
    ///   1:1    4 × 72 = 288, + 6 spacing + 12 padding = 306, + 96 = 402 of 428.  Fits.
    ///   group  5 × 72 = 360, + 8      + 12            = 380, + 96 = 476 of 428.  Does NOT.
    ///   group  5 × 58 = 290, + 8      + 12            = 310, + 96 = 406 of 428.  Fits.
    ///
    /// ⚠️ A STATED NUMBER PER COUNT, NOT A FLEXIBLE FRAME. The note on the bar above says a finite
    /// `maxWidth` inflates this capsule rather than capping it, and that was paid for once already;
    /// a `ViewThatFits` inside an `HStack` that also holds a `Spacer` is the same argument with more
    /// moving parts. The tile count is known at build time, so the width can be too.
    private var attachTileWidth: CGFloat { isGroup ? 58 : 72 }

    @ViewBuilder private var sourceBar: some View {
        if !recentsHasSelection {
            // ⛔ THE ALBUM BUTTON IS LEFT, THE BAR IS RIGHT — owner, 2026-09-02, reversing his own
            // call from this morning ("bottom left side attach bar and bottom right side buttom
            // Album"): "album button make it left attach bar right". Seen on the phone, the round
            // button reads as the back control for the grid above it, and a back control belongs on
            // the leading edge — the same side the chat header puts its chevron. The bar is a set of
            // destinations, and destinations are what the trailing edge is for.
            // ⚠️ SPACING 0, AND THE GAP IS THE SPACER'S `minLength`. An HStack spacing of 12 with a
            // Spacer between the two would put 12 on EACH side of it, so the smallest gap the row
            // can reach is 24 — and the tile-width arithmetic above is written against 12. On a
            // group that four-point difference is the whole margin.
            HStack(spacing: 0) {
                albumButton
                Spacer(minLength: 12)
                HStack(spacing: 2) {
                    // Order: Camera · GIF · Files · Location · Poll (groups only). The Contacts tile
                    // is gone (user 2026-07-29): sharing "a contact" is a phone-book idea, and
                    // Fariin has no phone book — you introduce someone by sharing their profile from
                    // THEIR profile page, which is where the action still lives.
                    //
                    // ⛔ CAMERA IS A TILE IN HERE NOW — owner, 2026-09-02, and the tile that used to
                    // be the grid's first cell is DELETED rather than kept as a second door. It goes
                    // first because it is the only one of the five that makes something new; the
                    // other four go and fetch something that already exists.
                    attachTile("ic_gif_tile", "GIF", badge: "attach.gif") {
                        if !sendHeldBack(.sendStickers, .gifs) { attachGif = true }
                    }
                    attachTile("ic_file_tile", "Files", badge: "attach.files") {
                        if !sendHeldBack(.sendFiles, .files) { attachFiles = true }
                    }
                    attachTile("ic_location", "Location", badge: "attach.location") { if !sendHeldBack(nil, .location) { attachLocation = true } }
                    if isGroup { attachTile("ic_poll_tile", "Poll", badge: "attach.poll") { if !sendHeldBack(.sendPolls, .polls) { showPollComposer = true } } }
                }
                .padding(.horizontal, 6)
                .frame(height: Self.attachBarHeight)
                // ⛔ GLASS ON EVERY OS, AND THE PORTED BLUR IS GONE — owner, 2026-08-25, seeing it on
                // his 27 device: "attach bar and caption bar, you removed liquid glass, make it how
                // it was working before." He asked for their blur here earlier the same day, on 27
                // only; with it in front of him the answer changed, and this is the answer.
                //
                // The port is not left dormant behind a flag to rot — it is in the history, commits
                // `2b9bb0a5` (the blur, with their numbers and how they were read) and `c94bb7be`
                // (the 27 gate), if the 27 bottom-bar change ever does need answering.
                .liquidGlass(Capsule())   // the ONE piece of glass here, and the only background
            }
            .padding(.horizontal, 16)
            // Same gap to the SCREEN's sides at half and full, as the reference (2026-10-15).
            .modifier(AttachSheetSideMargin())
            // ⛔ NO NUMBER HERE AGAIN — owner, 2026-08-24, second look with the gap circled: "the
            // space between the bar and the bottom of the screen is too much."
            //
            // ⚠️ THIS BAR HAS HELD THREE POSITIONS TODAY AND THE RULE STATED ABOVE WAS RIGHT BOTH
            // TIMES. A flat 10 was dropped this morning so the bar could compose its bottom from the
            // sheet's own inset, the way the reference app does. He then asked for a stated 29, which
            // put a flat number straight back — and stacked it ON TOP of an inset already worth about
            // 34 on his phone, so the bar ended up roughly 63 off the edge. The words he sent with
            // both requests said what he actually wanted and I under-weighted them twice: system
            // chrome, attached to the edge. That is the inset alone, with nothing added.
            //
            // ⛔ AND THEN A 5pt DIP INTO THE BAND, WHICH IS WHERE HIS 29 CAME FROM. He reported the
            // gap as still too big with the inset alone, and sent the same words a third time on the
            // wallpaper sheet: system chrome, edge-attached, system-positioned.
            //
            // ⚠️ 29 WAS NEVER AN ARBITRARY NUMBER AND I TREATED IT AS ONE TWICE. This app already
            // states the rule, in `composer` above: a system-positioned control rests at the
            // safe-area line LESS `composerRestDip`, sinking into the indicator band exactly as the
            // system's own bars do. The band is 34 on his phone, so the resting gap is 29 — his
            // number, derived. Adding 29 to the inset was the mistake; this IS the 29.
            //
            // `safeAreaInset` gives the bar the whole band; the negative padding takes the dip back,
            // so the arithmetic stays device-derived and a phone with no band still collapses to the
            // layout's own margin rather than being pulled off the edge.
            .padding(.bottom, -Self.composerRestDip)
        }
    }

    /// THE WAY INTO ALBUMS, and the only thing the deleted header did that still had to live
    /// somewhere. Owner, 2026-09-02: "bottom right side buttom Album".
    ///
    /// It is a TOGGLE, which is also the way back out. The header used to turn its ✕ into a back
    /// chevron once you were inside an album; with no header, tapping this again reopens the list,
    /// and "Recents" is the first row of that list. So there is no state you can reach that you
    /// cannot leave, which is the thing the removed ✕ was quietly providing.
    ///
    /// ⚠️ IT DOES NOT CLOSE THE SHEET, which is why it cannot be an `attachTile`. Every tile in the
    /// bar dismisses the panel and opens something else 0.35s later; this one swaps what the panel
    /// is showing and must leave it standing.
    ///
    /// Round, and as tall as the bar beside it, so the two read as one row rather than two
    /// unrelated controls. The diameter is the bar's own height rather than a second number — the
    /// day the bar changes height, this follows it.
    private var albumButton: some View {
        Button {
            // ⛔ NO `withAnimation` HERE — owner, 2026-09-29, the bar and this button vanishing on
            // every tap of it. The transaction reached this button's own glass and the bar's; the
            // page slide is animated inside the strip now (`AttachRecentsStrip.body`).
            do {
                // ⛔ THE ARROW POPS ONE LEVEL, IT DOES NOT JUMP HOME — owner, 2026-09-02: "back
                // button is jumping recent page when i inside the folder… it must go back albums,
                // then if i click back again that time go recent".
                //
                // It used to reset to Recents from either depth, on the theory that one tap out from
                // anywhere is the simplest rule. It is a simpler rule and it is the wrong one: this
                // sheet has three places you can stand, so a back control has three places to go
                // back TO, and collapsing two of them loses the album list — the thing he was
                // looking at one tap ago and the only way to reach a DIFFERENT album without
                // starting over.
                //
                // ⚠️ INSIDE AN ALBUM, BOTH FLAGS MOVE AND THEY MOVE IN OPPOSITE DIRECTIONS. Lowering
                // `attachInAlbum` is what makes the strip drop the album and reload Recents into the
                // grid (its `.onChange` → `exitAlbumIfNeeded`); raising `attachShowAlbums` puts the
                // list back over that grid. So the next tap has a Recents grid already loaded
                // underneath it and only has to close the list.
                if attachInAlbum {
                    attachAlbumsInstant = false   // Back from a folder slides
                    attachInAlbum = false
                    attachShowAlbums = true
                } else if attachShowAlbums {
                    // Back from the album LIST to Recents: no slide either (owner, 2026-09-29, "on the
                    // album list, Back with no animation; don't touch the other animations"). The
                    // list ↔ Recents swap is instant both ways; a folder and Back from a folder slide.
                    attachAlbumsInstant = true
                    attachShowAlbums = false
                } else {
                    // ⛔ FROM RECENTS THE LIST JUST APPEARS — owner, 2026-09-29, twice: "first time,
                    // when I tap Album from Recents, no animation; keep the slide for a folder and
                    // for Back". The strip reads `albumsInstant` to pick no animation for this one
                    // swap (a disabling transaction, tried in 806, did not reach it).
                    attachAlbumsInstant = true
                    attachShowAlbums = true
                }
            }
        } label: {
            // ⛔ IT BECOMES A BACK ARROW ONCE THE ALBUM LIST IS OPEN — owner, 2026-09-02: "When i
            // click album then i want to go back User cant understand to go back, album button icon
            // make it arrow when user inter alpum".
            //
            // The button was already the way back; nothing about it SAID so. A control that toggles
            // has to say which way it is pointing, and this one had a picture-library glyph in both
            // states, so from inside the list it read as "open the album list" — the thing you were
            // already looking at.
            //
            // `chevron.left` rather than a drawn arrow: it is the exact glyph this sheet's own
            // header used for this exact job before the header was removed this morning, and it is
            // what the chat header's back button draws. The mark moved, its meaning did not.
            //
            // ⚠️ No symbol transition on the swap. The app has one (`.contentTransition`) and it is
            // deliberately not used here — a travelling glyph on a control the finger just pressed
            // reads as lag, which is written up against the voice note's play disc.
            // ⚠️ TWO DRAWING MECHANISMS IN ONE BUTTON, and they cannot share a modifier chain. The
            // album mark is one of HIS OWN SVGs (`ic_album`, supplied 2026-09-02) and an asset is
            // sized by a `frame`; the back chevron is an SF Symbol and is sized by `font`. Sizing an
            // asset with `font` does nothing at all, which is the quiet way this goes wrong.
            //
            // 24 against the symbol's 22 is not a mismatch: a symbol is drawn inset within its own
            // box while an asset fills the frame it is given, so equal numbers would leave the
            // drawing looking bigger than the chevron it replaces.
            Group {
                // ⛔ BIGGER — owner, 2026-09-02, with the album button ringed: "the icon looks
                // small, fix that icon". A 24pt drawing inside a 56pt circle is 43% of it; the
                // tiles beside it carry a 28pt glyph in a 48pt tile, which is 58%, so this one read
                // as a smaller mark on a bigger button. 29 puts it at 52% and beside them.
                //
                // ⚠️ BOTH STATES MOVE, and only because they are one icon slot. Sizing the album
                // drawing and leaving the arrow behind would make the back state the small one the
                // next time he opens it. The +3 between them is the existing rule, restated: an
                // asset fills the frame it is given while a symbol draws inset in its own box, so
                // equal numbers would leave the drawing looking bigger than the chevron.
                if attachShowAlbums || attachInAlbum {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 26, weight: .regular))
                } else {
                    Image("ic_album").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 29, height: 29)
                }
            }
                // ⛔ A PLAIN LABEL COLOUR AND THE BAR'S OWN GLASS — owner, 2026-09-28, with a
                // picture: "the Album button is blur, make it normal colour". His drawing is one
                // flat colour, yet it drew blue and hazy: `.primary` is a hierarchical style the
                // button's tint could reach, and the interactive glass adds its own highlight. A
                // concrete label colour, a plain button style and the same non-interactive glass
                // as the source bar beside it.
                .foregroundStyle(Color(.label))
                .frame(width: Self.attachBarHeight, height: Self.attachBarHeight)
                // ⚠️ The glass goes on the LABEL, not around the Button. That is how the removed
                // header's ✕ carried its circle, and it is the shape known to work here.
                .liquidGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
    }

    // Polls aren't built yet — a small "coming soon" sheet at a 60% detent (user request).
    private func comingSoonSheet(_ c: ComingSoonWrap) -> some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: c.icon).font(.system(size: 52, weight: .regular)).foregroundStyle(.secondary)
            Text(c.title).font(.title2.weight(.bold))
            Text("Coming soon.").font(.body).foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
    /// One source INSIDE the bar: icon over label, no glass of its own — the bar carries that now.
    /// The old spec (a 76×50 glass capsule per source with the label hanging below it) is what made
    /// three actions read as three loose blobs. See the row above.
    /// A page closed by its back button: the attach sheet comes back on the photos.
    private func reopenAttachIfAsked() {
        guard attachReopen else { return }
        attachReopen = false
        showAttachPanel = true
    }

    /// A location share, from the sheet or from the attach sheet's own page. The chat glides to the
    /// bottom as for any send (see the note at the picker sheet); `sendMarker` is the optimistic row.
    private func listenLive() {
        guard liveListener == nil, !cid.isEmpty else { return }
        liveListener = Firestore.firestore().collection("conversations").document(cid).collection("live")
            .addSnapshotListener { snap, _ in
                var next: [String: LiveDocState] = [:]
                for d in snap?.documents ?? [] {
                    guard let u = (d.data()["until"] as? Timestamp)?.dateValue() else { continue }
                    next[d.documentID] = LiveDocState(until: u, ended: (d.data()["ended"] as? Bool) == true,
                                                      at: (d.data()["updatedAt"] as? Timestamp)?.dateValue())
                }
                if next != liveDocs { liveDocs = next }
            }
    }

    /// Live location (2026-11-13): the card message (a marker that never changes), then this phone
    /// starts writing its position to conversations/{cid}/live/{me} until the end.
    private func startLiveShare(minutes: Int, note: String?, here: CLLocation) {
        let until = Date().addingTimeInterval(TimeInterval(minutes * 60))
        nativeScrollTarget = "BOTTOM"
        sendMarker(Message.liveMarkerText(lat: here.coordinate.latitude, lon: here.coordinate.longitude,
                                          until: until, note: note))
        let msgId = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        LiveLocationSharer.shared.start(cid: cid, msgId: msgId, until: until, first: here)
    }

    private func sendLocationShare(lat: Double, lon: Double, label: String?) {
        nativeScrollTarget = "BOTTOM"
        // 2026-09-24 decision D-composer-1: the optimistic row exists (sendMarker), so the glide fires
        // like any text send, and an offline location is queued and shown as failed.
        sendMarker(Message.locationMarkerText(lat: lat, lon: lon, label: label))
    }

    private func attachTile(_ icon: String, _ label: String, closesSheet: Bool = true, badge: String? = nil,
                            _ action: @escaping () -> Void) -> some View {
        Button {
            // A page that lives INSIDE the sheet (Location) opens in place; anything else opens once
            // the sheet is really gone (its `onDismiss`), not after a guessed 0.35s.
            guard closesSheet else { action(); return }
            attachAfterClose = action
            showAttachPanel = false
        } label: {
            // MEDIUM, HIS WORD (2026-08-14): the bar read thick beside the sheet it floats on. Not
            // thin either — these are the only three shortcuts on that screen and they have to stay
            // easy to hit. Icon 24→21, label caption→caption2, tile 80×58→72×48, which takes the bar
            // from about 70pt tall to about 56.
            VStack(spacing: 4) {
                // "ic_" names one of our own drawings; anything else is an SF Symbol.
                Group {
                    if icon.hasPrefix("ic_") {
                        Image(icon).renderingMode(.template).resizable().scaledToFit()
                            .frame(width: Self.attachIconSize, height: Self.attachIconSize)
                    } else {
                        // An SF Symbol draws smaller than the point size it is asked for, so the
                        // symbol case is sized by its frame like the drawings are — otherwise Poll
                        // would sit visibly smaller than the three beside it, which is what the old
                        // 18-against-21 pair did.
                        Image(systemName: icon)
                            .font(.system(size: Self.attachIconSize * 0.78, weight: .medium))
                            .frame(width: Self.attachIconSize, height: Self.attachIconSize)
                    }
                }
                .foregroundStyle(.primary)
                // 10pt medium, their `titleFont`. A stated size rather than `.caption2`, which is
                // about 11 and moves with Dynamic Type — this row is a fixed-height bar and a label
                // that grows would be clipped by it.
                Text(label).font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.primary).lineLimit(1)
            }
            .frame(width: attachTileWidth, height: Self.attachBarHeight - 8)
            .newBadgeCorner(badge)
            .contentShape(Capsule())
        }
        // The app's own press feel, rather than nothing at all — same style the story editor's
        // buttons use, so a tap here answers the way a tap does everywhere else.
        .buttonStyle(StoryPressStyle())
    }

    // Download the encrypted file, decrypt it, write to a temp file, and preview it (QuickLook).
    private func openFile(_ message: Message) {
        guard let s = message.fileUrl, let url = URL(string: s), let meta = message.enc else { return }
        // ONE OPEN AT A TIME — owner 2026-10-15: a file sometimes opened 3 times and needed 3 closes.
        // The download takes a moment, nothing showed, so the next taps each started their own open.
        // Taps while this file is still loading are ignored.
        guard FileOpenGate.begin(message.id) else { return }
        Task {
            defer { Task { @MainActor in FileOpenGate.end(message.id) } }
            // 2026-09-24 audit: ALREADY HERE? The Documents auto-download setting now fetches files
            // ahead of the tap into this same path (DocumentPrefetch); open that copy, no download.
            // ⛔ MY OWN FILE OPENS FROM MY OWN COPY — owner 2026-10-15: "opening the file takes time".
            // Every first open downloaded and decrypted the file, even one this phone had just sent,
            // and nothing showed meanwhile. The bytes kept at send (`sendDocument`) become the open
            // copy at once; later opens find that copy below.
            if DocumentPrefetch.cached(id: message.id, fileName: message.fileName) == nil,
               let ck = message.clientId,
               let mine = try? Data(contentsOf: FileManager.default.temporaryDirectory
                                        .appendingPathComponent("sent-file-\(ck)")) {
                DocumentPrefetch.write(mine, to: DocumentPrefetch.localURL(id: message.id, fileName: message.fileName))
            }
            if let local = DocumentPrefetch.cached(id: message.id, fileName: message.fileName),
               let head = try? FileHandle(forReadingFrom: local).read(upToCount: 4) {
                let safe = DocumentPrefetch.safeName(message.fileName)
                let isPDF = safe.lowercased().hasSuffix(".pdf") || head.elementsEqual([0x25, 0x50, 0x44, 0x46])
                // No extension: QuickLook needs a typed name to know what it is looking at.
                let preview = isPDF ? local : DocumentPrefetch.previewURL(for: local)
                await MainActor.run { showDocument(preview, isPDF: isPDF, title: safe) }
                return
            }
            guard let (cipher, _) = try? await MediaSession.shared.data(from: url),
                  let data = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) else {
                await MainActor.run { sendError = "Couldn't open the file. It may be damaged, or in a format this phone can't open." }; return
            }
            // ⛔ THE NAME COMES FROM THE SENDER, SO IT IS NOT A PATH. `appendingPathComponent` does
            // not reject "/" or "..", and nothing sanitises `fileName` on the way in or out — so a
            // crafted name could write outside the temporary directory, and an ordinary one could
            // collide: two people both sending "receipt.pdf" land on the same path, and because the
            // write is `try?` a failure leaves the PREVIOUS sender's file there and opens the wrong
            // document with no error.
            //
            // The name is reduced to its last component and stripped of separators, and the file
            // goes in a folder of its own per message, so two documents can never meet.
            let raw = (message.fileName ?? "file") as NSString
            var safe = raw.lastPathComponent
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: ":", with: "_")
            if safe.isEmpty || safe == "." || safe == ".." { safe = "file" }
            let box = FileManager.default.temporaryDirectory
                .appendingPathComponent("open-\(message.id)", isDirectory: true)
            try? FileManager.default.createDirectory(at: box, withIntermediateDirectories: true)
            let tmp = box.appendingPathComponent(safe)
            guard (try? data.write(to: tmp)) != nil else {
                await MainActor.run { sendError = "Couldn't open the file. It may be damaged, or in a format this phone can't open." }; return
            }
            // PDFs open in the custom PDFKit reader (Liquid Glass); everything else uses QuickLook.
            let isPDF = safe.lowercased().hasSuffix(".pdf") || data.prefix(4).elementsEqual([0x25, 0x50, 0x44, 0x46])   // "%PDF"
            // No extension: QuickLook needs a typed name to know what it is looking at.
            let preview = isPDF ? tmp : DocumentPrefetch.previewURL(for: tmp)
            await MainActor.run {
                // The sanitised name is also the one shown as the reader's title: what is on screen
                // should be the file that was actually opened.
                showDocument(preview, isPDF: isPDF, title: safe)
            }
        }
    }

    /// Apple's QuickLook page for every file, PDFs included (`SingleFilePreviewController`). In a
    /// Restricted chat (No Saving) the old pages stay: QuickLook's share button cannot be removed.
    /// For a PDF `url` is the file itself (see `openFile`).
    private func showDocument(_ url: URL, isPDF: Bool, title: String) {
        if savingAllowed { SingleFilePreviewController.present(url) }
        else if isPDF { pdfDoc = PDFDocWrap(url: url, title: title) }
        else { filePreview = PreviewFile(url: url) }
    }

    private func handlePickedFile(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        Task { await sendDocument(url) }
    }
    /// Add files > Photos (owner 2026-11-08): each picked photo goes out as its OWN file message, in
    /// the order it was ticked, through the same path as Upload files, so size limits, the pending
    /// bubble, retry and Recent all behave the same. One after another, so the order holds.
    private func sendPhotosAsFiles(_ assets: [PHAsset]) {
        guard !assets.isEmpty else { return }
        Task {
            var failed = 0
            for asset in assets {
                guard let url = await PhotoFileExport.export(asset) else { failed += 1; continue }
                await sendDocument(url)
                PhotoFileExport.cleanup(url)
            }
            if failed > 0 {
                let n = failed
                await MainActor.run {
                    sendError = n == 1 ? "A photo couldn't be opened. It may still be downloading from iCloud."
                                       : "\(n) photos couldn't be opened. They may still be downloading from iCloud."
                }
            }
        }
    }
    private func sendDocument(_ url: URL) async {
        // Demo: as sendPhoto — no local representation for media, so no-op (audit).
        if DemoMode.isDemoConversation(cid) { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        // Check the size BEFORE materializing the whole file (attributes, not a full read).
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > Limits.fileUploadBytes {
            await MainActor.run { sendError = "File too large (max \(Limits.fileUploadBytes / (1024*1024)) MB)." }; return
        }
        guard let data = try? Data(contentsOf: url) else { return }
        guard data.count <= Limits.fileUploadBytes else {
            await MainActor.run { sendError = "File too large (max \(Limits.fileUploadBytes / (1024*1024)) MB)." }; return
        }
        let name = url.lastPathComponent
        // The Add files page's "Recent" (owner 2026-10-15): a copy, so the row can send it again.
        FileRecents.note(name: name, data: data, chat: title)
        // Optimistic bubble FIRST (instant feedback) — the encrypt+upload then runs in the background and
        // the server echo reconciles it by clientId. Was: awaited the whole upload before anything showed.
        let clientId = UUID().uuidString
        // Persist the document bytes keyed by clientId so a failed send can actually retry (the old
        // retry path had nothing to re-send for files).
        let retryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pending-file-\(clientId)")
        try? data.write(to: retryURL)
        await MainActor.run {
            var pending = Message(localFileName: name, fileSize: data.count, authorId: me,
                                  clientId: clientId, sendState: .sending)
            pending.localMediaURL = retryURL.path
            // The preview is computed on THIS device (documentPreviewJPEG is a pure local render of
            // a PDF's first page / an image file's pixels), so the pending bubble can show the exact
            // tile the echo will carry. Without it the bubble was a 26pt spinner while sending and a
            // 44x58 page tile once it landed, so it visibly resized mid-send (owner report).
            pending.localImageData = ChatService.documentPreviewJPEG(fileName: name, data: data)
            repo.addPending(pending)
        }
        do {
            try await ChatService.sendFile(cid: cid, data: data, fileName: name, clientId: clientId, group: isGroup ? groupMembers : nil)
            // Kept, not deleted (owner 2026-10-15, "opening a file takes time"): the sender already
            // has these bytes, so `openFile` opens them from here instead of downloading and
            // decrypting its own upload. Temporary storage; the system clears it when it needs room.
            let sentURL = FileManager.default.temporaryDirectory.appendingPathComponent("sent-file-\(clientId)")
            try? FileManager.default.removeItem(at: sentURL)
            try? FileManager.default.moveItem(at: retryURL, to: sentURL)
        }
        catch { await MainActor.run { repo.markFailed(clientId: clientId); sendError = "Couldn't send the file. Try again." } }
    }

    // Live name: prefer the conversation's current displayName (which reads ContactNames observably), so
    // a nickname change in the profile updates the header INSTANTLY — the `title` passed at open is a
    // captured snapshot that never refreshed.
    private var liveTitle: String {
        listHead.title ?? title   // perf audit T5: read through `OneConversationWatch`
    }

    /// ⛔ THE PHOTO IS LIVE TOO — owner, 2026-09-25: "the profile picture sometimes shows, sometimes
    /// comes late". `photoUrl` is the value captured at the tap. If the conversation's `photos` map
    /// had no entry yet at that moment (a new chat, a fan-out still landing), the header kept the
    /// placeholder for the life of the screen while the live conversation already had the URL. Same
    /// fix `liveTitle` got: read the live record, fall back to the snapshot only when it has nothing.
    private var livePhotoUrl: String? {
        if let live = listHead.photo, !live.isEmpty { return live }   // perf audit T5
        return photoUrl
    }

    /// What the UIKit header shows. The reference app's `configure(threadViewModel:)` reads a thread
    /// record; ours reads the same live sources the old SwiftUI header read, so nothing about WHEN the
    /// header updates changed — only what draws it.
    private var headerModel: ChatHeaderModel {
        var m = ChatHeaderModel(name: liveTitle, photoUrl: livePhotoUrl)
        m.subtitle = presenceSubtitle
        m.subtitleIsStrong = isGroup
        m.squircle = conversation?.isChannel ?? guest?.preview.isChannel ?? false
        // No member faces in the chat header (owner 2026-10-26, reversing the same day's faces): only
        // "N members". The group page keeps its faces under the name.
        // ⛔ THE COLOUR IS AS MUCH A DISCLOSURE AS THE WORDS ARE.
        //
        // `presenceSubtitle` withholds "typing…" behind `typingPref`, `iBlocked` and, in a group, a
        // non-empty name list. This line was the raw flag, and it drives the subtitle's tint — so
        // with typing indicators turned OFF, "last seen 5m ago" flipped to accent blue exactly while
        // the other person typed and back to grey when they stopped. The setting hid the sentence
        // and published the same fact in colour instead.
        //
        // It now answers the narrower question the tint is actually for: is the subtitle currently
        // SAYING something live? Nothing can be inferred from a colour that the words do not already
        // state outright.
        m.subtitleIsLive = showsLiveTyping
        // Who you are actually talking to. The header is the surface that matters most for this
        // mark: it is on screen for the whole conversation, and it is the last thing somebody sees
        // before they answer a stranger.
        // Read the signal so the header redraws when the badge becomes known (2026-10-12: the header
        // was built before the other profile loaded and never showed the mark it should have).
        let _ = VerificationSignal.shared.tick
        if !isGroup, VerificationIndex.of(otherUid)?.showsBadge == true {
            m.titleIcon = ChatHeaderModel.verifiedMark(color: VerifiedMark.color(for: otherUid))
        }
        // 2026-10-18 group moderation: a Scam / Fake label (Fariin's moderators) wins over the badge,
        // with the word in front of the members line; otherwise the group's own verified tick.
        if isGroup, let conv = conversation {
            if !conv.groupMod.label.isEmpty {
                m.titleIcon = ChatHeaderModel.warningMark()
                let word = conv.groupMod.label == "scam" ? "Scam warning" : ChannelWords.forChat(cid, "Fake group warning")
                // Not while the line says "typing…": that one is drawn in the accent colour.
                if !m.subtitleIsLive {
                    m.subtitle = [word, m.subtitle].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                }
            } else if conv.groupVerified || guest?.preview.verified == true {
                m.titleIcon = ChatHeaderModel.verifiedMark(color: VerifiedMark.color(for: conv.groupVerifiedType))
            }
        }
        // Constant reminder that messages self-delete here — this timer being invisible is how a
        // whole chat history vanished unnoticed.
        if repo.disappearSeconds > 0 { m.secondaryIcon = ChatHeaderModel.disappearingTimer() }
        // Light text over a dark wallpaper, dark over a bright one, measured rather than hoped for.
        m.backdrop = chatHasWallpaper ? WallpaperBlur.headerBackdrop(for: cid, dark: dark) : .unspecified
        return m
    }

    // MARK: - @mentions (groups)

    // The "@token" currently being typed just before the caret, or nil.
    // 2026-09-24 decision D-composer-5: at the CARET, not the end of the whole text, so a mention
    // can be added to a message already written. With no caret report yet it is the end, as before.
    private var mentionQuery: String? {
        // Hidden while editing (audit): editMessage carries no mention/notify path, so a name picked
        // here would silently never notify anyone — better to not offer the picker at all than to
        // let it look like it did something.
        guard isGroup, editingMessage == nil else { return nil }
        return mentionToken   // perf audit T1: worked out on a text or caret change, not per render
    }

    private func refreshMentionToken() {
        var t: String?
        if isGroup {
            let head = mentionSplit.head
            if let r = head.range(of: "@[^\\s@]*$", options: .regularExpression) { t = String(head[r].dropFirst()) }
        }
        if t != mentionToken { mentionToken = t }
    }

    /// The text changed (typed in the bar, or set here). Recorded at once; what reacts to it runs
    /// once per change on the next turn, with the text as it was before the first write and as it
    /// is now: the same once-per-update, old-and-new contract the `.onChange(of: input)` handlers
    /// had (perf audit T1).
    private func setComposerText(_ v: String, fromBar: Bool) {
        let c = chrome.composer
        guard v != c.text else { return }
        if c.pendingOld == nil {
            c.pendingOld = c.text
            DispatchQueue.main.async { flushComposerText() }
        }
        c.text = v
        if !fromBar { inputRevision &+= 1 }
    }

    private func flushComposerText() {
        let c = chrome.composer
        guard let old = c.pendingOld else { return }
        c.pendingOld = nil
        let v = c.text
        guard old != v else { return }
        refreshMentionToken()
        // Draft follows every edit (so the chat list is correct the moment you leave), but
        // NOT while inline-editing a sent message — that text is the message, not a draft.
        // owner audit 2026-10-06 chat #44: `set` is cheap now; sealing and the disk write are
        // coalesced inside Drafts and flushed on pause, on leaving and on backgrounding.
        if editingMessage == nil { Drafts.shared.set(cid, v) }
        linkDetectOnInput(old, v)
        typingOnInput(v)
    }

    /// The input cut at the caret (2026-09-24 decision D-composer-5). The caret is reported a turn
    /// late, so it is clamped to the text and rounded to a character boundary.
    private var mentionSplit: (head: String, tail: String) {
        let n = input.utf16.count
        let c = min(max(composerCaret ?? n, 0), n)
        let i = String.Index(utf16Offset: c, in: input).samePosition(in: input) ?? input.endIndex
        return (String(input[..<i]), String(input[i...]))
    }

    // Members matching the current @query (excluding me).
    private var mentionCandidates: [(uid: String, name: String)] {
        guard let q = mentionQuery else { return [] }
        let names = conversation?.names ?? [:]
        return groupMembers.filter { $0 != me }.compactMap { uid -> (uid: String, name: String)? in
            let n = names[uid] ?? ""
            guard !n.isEmpty else { return nil }
            return (q.isEmpty || n.lowercased().contains(q.lowercased())) ? (uid, n) : nil
        }
    }

    private func insertMention(_ uid: String, _ name: String) {
        // 2026-09-24 decision D-composer-5: replaced at the caret, and the caret lands after it.
        let split = mentionSplit
        var head = split.head
        let tail = split.tail
        if let r = head.range(of: "@[^\\s@]*$", options: .regularExpression) {
            head.replaceSubrange(r, with: tail.first?.isWhitespace == true ? "@\(name)" : "@\(name) ")
            input = head + tail
            caretAfterMention = (input, head.utf16.count)
            composerCaret = head.utf16.count
        }
        var picks = mentionMap[name, default: []]
        picks.removeAll { $0 == uid }
        picks.append(uid)
        mentionMap[name] = picks
        UISelectionFeedbackGenerator().selectionChanged()
    }

    /// The uids whose "@name" is really in the text being sent (2026-09-24 audit). The old check was
    /// a bare `contains`, so a member picked and then erased ("@Sam") was still tagged and notified
    /// when a longer name was mentioned instead ("@Samir" contains "@Sam"). Longest names are matched
    /// first and taken out of the text, and a match must end at a word boundary.
    private func resolveMentions(in text: String) -> [String] {
        var rest = text
        var uids: [String] = []
        for (name, picks) in mentionMap.sorted(by: { $0.key.count > $1.key.count }) {
            let token = "@\(name)"
            var found = 0
            var from = rest.startIndex
            while let r = rest.range(of: token, range: from..<rest.endIndex) {
                if r.upperBound < rest.endIndex, rest[r.upperBound].isLetter || rest[r.upperBound].isNumber {
                    from = r.upperBound                  // "@Sam" inside "@Samir": not this one
                } else {
                    found += 1
                    rest.replaceSubrange(r, with: " ")   // taken; a shorter name can't match inside it
                    from = rest.startIndex
                }
            }
            // As many people as the name is still in the text, the latest picks first.
            for uid in picks.suffix(found) where !uids.contains(uid) { uids.append(uid) }
        }
        return uids
    }

    /// Text longer than one bubble holds (`Limits.messageBubbleChars`), cut into bubbles in reading
    /// order: at the last line break in the window, else the last space past its middle, else at a
    /// character boundary (never inside an emoji). Each piece is trimmed; empty pieces are dropped.
    static func splitForBubbles(_ text: String, max: Int = Limits.messageBubbleChars) -> [String] {
        var out: [String] = []
        var rest = Substring(text)
        while rest.count > max {
            let window = rest.prefix(max)
            var cut = window.endIndex
            if let nl = window.lastIndex(of: "\n"),
               window.distance(from: window.startIndex, to: nl) > max / 2 { cut = nl }
            else if let sp = window.lastIndex(where: { $0 == " " }),
                    window.distance(from: window.startIndex, to: sp) > max / 2 { cut = sp }
            let piece = rest[rest.startIndex..<cut].trimmingCharacters(in: .whitespacesAndNewlines)
            if !piece.isEmpty { out.append(piece) }
            rest = rest[cut...]
            rest = rest.drop(while: { $0.isWhitespace || $0.isNewline })
        }
        let last = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        if !last.isEmpty { out.append(last) }
        return out
    }

    /// The composer's words have left with the media (see `AttachDraftCaption`): the field empties.
    /// ⛔ ONLY WHEN A CAPTION REALLY WENT. A send with none (camera, View Once, a cleared caption)
    /// leaves the field alone, so typed words are never lost.
    @MainActor private func takeAttachDraft(caption: String) {
        guard !AttachDraftCaption.text.isEmpty, !caption.isEmpty else { return }
        AttachDraftCaption.text = ""
        input = ""
        mentionMap = [:]
    }

    /// The open quote leaves with the photo, album or video being sent (owner 2026-11-07), as it does
    /// with typed words: the bar closes and the media carries the quote's id. nil when there is none,
    /// or when the server could not make it (a toast says so and the media goes without it).
    @MainActor private func takeQuoteForMedia() async -> String? {
        guard let q = quoting, editingMessage == nil, !DemoMode.isDemoConversation(cid) else { return nil }
        withAnimation(.easeInOut(duration: 0.2)) { quoting = nil }
        if !q.qid.isEmpty { return q.qid }
        guard !q.token.isEmpty, let made = try? await QuoteStore.shared.made(q.token) else {
            showJumpToast("Couldn't quote this post. Try again.")
            return nil
        }
        return made.qid
    }

    private func send() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A staged forward goes first, words (if any) after it as their own message (owner 2026-11-15).
        if let f = stagedForward, f.cid == cid, editingMessage == nil {
            sendStagedForward(f, text: text)
            return
        }
        // A quoted channel post may go with no words (owner 2026-11-06); its own short path, which
        // also takes the slow-mode gate. A quote's words stay one bubble (up to the field's limit).
        if let q = quoting, editingMessage == nil, !DemoMode.isDemoConversation(cid), text.count <= 2500 {
            // Links off here applies to a quote's words too (5-angle check: it went round the rule).
            if LinkPreviewService.firstURL(in: text) != nil || text.range(of: "www.", options: .caseInsensitive) != nil,
               sendHeldBack(.sendLinks, .links) { return }
            if slowModeHeldBack() { return }
            sendQuote(q, text: text)
            return
        }
        guard !text.isEmpty else { return }
        // ⛔ ONE BUBBLE HOLDS 2,500 (owner 2026-10-29, the reference app's way): longer text goes out as
        // several bubbles, in order, each through this same path (the send line, `SendTurn`, keeps
        // the order). The reply quote and the link card ride the first one only.
        let parts = Self.splitForBubbles(text)
        if parts.count > 1 {
            let mentions = mentionMap   // a send clears it, and later parts have their @names too
            for (i, part) in parts.enumerated() {
                input = part
                mentionMap = mentions
                send()
                if !input.isEmpty {   // held back (slow mode, links off): everything unsent goes back in the field
                    input = parts[i...].joined(separator: "\n\n")
                    return
                }
            }
            return
        }
        // Links off for me (the group's switch or my own restriction): the server would refuse
        // the whole message, so it stays in the field and the notice says why (2026-10-19).
        if LinkPreviewService.firstURL(in: text) != nil || text.range(of: "www.", options: .caseInsensitive) != nil,
           sendHeldBack(.sendLinks, .links) { return }
        if slowModeHeldBack() { return }
        // A CHANNEL POST'S LINK SHOWS THE POST (owner 2026-11-08): the post is quoted on the way out,
        // so the bubble carries the quote card (the channel's photo and name, the post's words and
        // picture), checked by the server for each reader. Not with a reply open (a quote send has none).
        if !postLinkPlainOnce, replyingTo == nil, editingMessage == nil, Flags.groupsEnabled,
           !DemoMode.isDemoConversation(cid), let post = ChannelPostLink.first(in: text) {
            sendPostLink(post, text: text)
            return
        }
        // owner 2026-10-27: no vibration when a text message is sent.
        // ⛔ BEFORE THE COMPOSER IS TOUCHED. Everything below shrinks the bar — the input clears,
        // the reply banner animates away — and the list is pinned to the bottom, so it follows the
        // bar down and then the glide brings it back up: his "the messages move down under the
        // composer first, then scroll back". The list holds its offset from this tick until the row
        // lands. It must be raised here, above the first line that changes the bar's height.
        sendTick &+= 1
        lastSendAt = Date()
        // Demo: echo locally, no encryption and no Firestore. Keyed on the conversation, so typing
        // in a real chat is completely untouched by this — without it, a message typed into a demo
        // chat would be encrypted and sent to a person who does not exist.
        if DemoMode.isDemoConversation(cid) {
            input = ""; typingSent = false; mentionMap = [:]
            repo.addDemoMessage(text, from: me)
            return
        }
        // Resolve which inserted @mentions are still present in the final text.
        // 2026-09-24 decision D-composer-5: only people still in the group. A member picked and then
        // gone before Send was still tagged and notified.
        let mentions = resolveMentions(in: text).filter { groupMembers.contains($0) }
        // Bold spans from the field, on the trimmed text.
        let bold = ComposerFormat.bold(for: input)
        mentionMap = [:]
        input = ""
        let reply = replyingTo.map {
            ReplyRef(id: $0.id, authorId: $0.authorId,
                     text: replyQuoteText($0))
        }
        // Animated, exactly like the X button does it (see the reply banner's cancel). Clearing it
        // bare drops the banner's ~54pt out of the composer in one frame with no layout pass the
        // list can follow, so the inverted list kept the taller composer's bottom inset and left a
        // dead gap between the new bubble and the composer (owner: cancel lands right, send does
        // not). Same animation on every send path below.
        withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
        typingSent = false
        // Show the bubble INSTANTLY (optimistic), then reconcile when the server echoes it.
        // Native: the bubble just appears (no custom spring), like a plain list insert.
        let clientId = UUID().uuidString
        // owner audit 2026-10-06 chat #24: the tap time and this send's place in the chat's send line
        // are taken HERE, synchronously, so two quick sends reach the server in the order tapped.
        let tapTs = Date().timeIntervalSince1970 * 1000
        let turn = ChatService.SendTurn.take(cid)
        // The composer's link-preview draft rides the send: the pending bubble carries the plaintext
        // card (its image under a local draft key), and the sealed copy travels with the message.
        // 2026-09-24 feature-audit: not on a send the rules would refuse for it (see `linkCardAllowed`).
        let draft = linkCardAllowed ? linkDraft : nil
        // ⛔ SEND BEFORE THE CARD HAS LOADED STILL GETS THE CARD — owner 2026-10-13: a YouTube link
        // pasted and sent straight away went out as a bare link, because only a card already on
        // screen rode the send. Same conditions as the composer's fetch (cards allowed here, previews
        // on, the reader did not close this card); the fetch runs on beside the send and the card is
        // attached once it is in (see below). Neither the bubble nor the server write waits for it.
        let lateCardURL: URL? = {
            guard draft == nil, linkCardAllowed,
                  UserDefaults.standard.object(forKey: "linkPreviewsEnabled") as? Bool ?? true,
                  let u = LinkPreviewService.firstURL(in: text),
                  u.absoluteString != suppressedLinkUrl else { return nil }
            return u
        }()
        linkDetectTask?.cancel()
        linkDraft = nil
        linkLoadingUrl = nil
        suppressedLinkUrl = nil
        var pendingPreview: Message.LinkPreviewData?
        if let d = draft {
            var imageKey: String?
            if let img = d.image {
                imageKey = "lp-draft-\(clientId)"
                DiskImageCache.shared.store(img, for: imageKey!)
            }
            pendingPreview = Message.LinkPreviewData(url: d.url.absoluteString, title: d.title,
                                                    desc: d.desc, imageUrl: imageKey, imageEnc: nil)
        }
        var outgoing = Message(localText: text, authorId: me, clientId: clientId, replyTo: reply,
                               sendState: .sending, linkPreview: pendingPreview)
        // My style from the first frame (2026-11-06), taken once: the send carries this same one.
        let style = BubbleStyles.snapshotForSending(cid: cid)
        outgoing.bubbleStyle = style.id
        outgoing.bubbleDecor = style.decor
        outgoing.boldSpans = TextFormat.spans(bold)
        repo.addPending(outgoing)
        // 2026-10-23: the card is attached after the text lands; my bubble keeps it meanwhile.
        if let pendingPreview { repo.showLocalCard(clientId: clientId, card: pendingPreview) }
        broadcastTyping(false)   // serialized with any in-flight typing write (no stuck "typing…")
        // KILL THE KEEP-ALIVE HERE TOO. Sending clears typingSent directly, so the onChange flip
        // branch that normally invalidates this timer never runs, and clearing the field also
        // cancels the idle-stop that was the only other cleanup — the timer then re-broadcast
        // "typing…" every 10s forever and the other side never saw it stop (my own regression).
        typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
        // ⛔ THE TEXT DOES NOT WAIT FOR ITS CARD — owner 2026-10-23 (build 1014, group Juni): a
        // message with a link sat on the clock for seconds while the card was fetched, sealed and
        // its picture uploaded. Now, the reference app's way, the text is written at once and the
        // card (ready now, or fetched for up to 6 s alongside) is attached to that same message
        // a moment later (`ChatService.attachLinkPreview`).
        let lateCard: Task<LinkPreviewService.LinkDraft?, Never>? = lateCardURL.map { u in
            Task { await LinkPreviewService.draft(for: u, within: 6) }
        }
        Task {
            await deliver(text: text, reply: reply, clientId: clientId, mentions: mentions, draft: draft,
                          lateCard: lateCard, tapTs: tapTs, turn: turn, style: style, bold: bold)
        }
    }

    /// The post's picture for a quote, as this phone already has it open (owner 2026-11-06: quoted
    /// photo posts showed none; channel media is sealed, so the server cannot read it). The full
    /// picture from the cache when it has been seen, else the post's small inline thumbnail; a video
    /// gives its poster. At most 900px and about 380 KB, as a JPEG.
    private static func quotePicture(_ m: Message) async -> Data? {
        guard m.isImage || m.isVideo || m.isAlbum else { return nil }
        var img: UIImage?
        let key = m.isVideo ? (m.thumbUrl ?? "") : (m.imageUrl ?? m.thumbUrl ?? "")
        if !key.isEmpty {
            img = DiskImageCache.shared.memoryImage(key)
            if img == nil { img = await DiskImageCache.shared.image(for: key) }
        }
        if img == nil, let t = m.thumb, let d = Data(base64Encoded: t) { img = UIImage(data: d) }
        guard let img, img.size.width > 0, img.size.height > 0 else { return nil }
        // Off the main thread (2026-11-06 audit: a hitch while the chat was being pushed).
        return await Task.detached(priority: .userInitiated) { () -> Data? in
            let scale = min(1, 900 / max(img.size.width, img.size.height))
            let size = CGSize(width: (img.size.width * scale).rounded(), height: (img.size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
            var quality: CGFloat = 0.72
            var data = small.jpegData(compressionQuality: quality)
            while let d = data, d.count > 380_000, quality > 0.3 {
                quality -= 0.12
                data = small.jpegData(compressionQuality: quality)
            }
            return data
        }.value
    }

    /// Quote picked a chat: the server snapshots the post (it checks I may see it), then that chat
    /// opens with the quote above its composer. Quoting into the chat already open stays here.
    private func startQuote(_ m: Message, into dest: Conversation) {
        // The server makes the quote in the background; the chat opens NOW with the card drawn from
        // the post on screen (owner 2026-11-06: it waited seconds before opening).
        // Only an older SEALED post needs a picture from this phone (one shared copy per post on the
        // server); a plain one is pointed at as it is (2026-11-06 audit).
        let sealed = [m.enc, m.thumbEnc].compactMap { $0 }.contains { !$0.isPlain } || m.album.contains { !$0.enc.isPlain }
        // Only the post's author or the channel's admins may supply it (the server drops anyone
        // else's): a plain follower uploads nothing (audit Q8, the same rule as Android's
        // `QuoteRules.sendsPicture`).
        let mayPicture = m.authorId == me || conversation.map { $0.isOwner(me) || $0.admins.contains(me) } == true
        let sendsPicture = sealed && mayPicture
        let makePicture: () async -> Data? = { sendsPicture ? await Self.quotePicture(m) : nil }
        let token = QuoteStore.shared.start(cid: cid, mid: m.id, picture: makePicture)
        var card = QuoteCard(state: .ok)
        card.cid = cid
        card.mid = m.id
        card.title = conversation?.title ?? "Channel"
        card.photoUrl = conversation?.avatarUrl ?? ""
        card.text = m.text
        card.kind = !m.album.isEmpty ? "album" : (m.type == "video" ? "video" : (m.type == "image" ? "photo" : "text"))
        // The post's own picture, the one the server will point at, for the bar until it answers.
        if !sealed { card.image = (m.isVideo ? m.thumbUrl : (m.album.first?.imageUrl ?? m.imageUrl ?? m.thumbUrl)) ?? "" }
        if dest.id == cid {
            replyingTo = nil
            quoting = QuoteDraft(qid: "", card: card, token: token,
                                 makePicture: sendsPicture ? QuotePictureMaker(make: makePicture) : nil)
            inputFocused = true
            resolveQuote(token)
            return
        }
        let r = AppRouter.shared
        r.pendingQuote = (dest.id, token, card, nil)
        r.pendingChatName = dest.displayName(me)
        r.pendingChatPhoto = dest.displayPhoto(me)
        r.pendingChatPush = true
        r.pendingChatId = dest.id
    }

    /// The server's quote landing under a draft that is still open: its id, its card and the picture
    /// (seeded under the card's address, so my own bubble shows it at once). A refusal takes the
    /// draft away and says so.
    private func resolveQuote(_ token: String) {
        Task { @MainActor in
            do {
                let made = try await QuoteStore.shared.made(token)
                let shown = made.picture.flatMap { UIImage(data: $0) }
                if let shown, !made.card.image.isEmpty { DiskImageCache.shared.store(shown, for: made.card.image) }
                guard quoting?.token == token else { return }
                quoting?.qid = made.qid
                quoting?.card = made.card
                if let shown { quoting?.picture = shown }
            } catch {
                guard quoting?.token == token else { return }
                quoting = nil
                showJumpToast("Couldn't quote this post. Try again.")
            }
        }
    }

    /// A channel post's link on its way out (owner 2026-11-08): the post is quoted (the server checks
    /// I may see it and keeps a snapshot), then my words go with the quote, as Quote does. When it
    /// cannot be quoted (a private channel I am not in, a deleted post, Quotes off, no network) the
    /// words go as they are, with the channel's own card.
    private func sendPostLink(_ post: ChannelPostLink.Target, text: String) {
        input = ""
        linkDetectTask?.cancel()
        linkDraft = nil
        linkLoadingUrl = nil
        suppressedLinkUrl = nil
        // ⛔ THE BUBBLE SHOWS AT THE TAP (owner 2026-11-13: "a post link is sent late, after I tap
        // send it takes time"). It used to wait for three server answers first (which channel,
        // which post, then the quote being made, a cold function on the first one) before anything
        // appeared. Now my message is in the chat at once with the card's loading bars (an empty
        // quote id draws the skeleton), and goes out the moment the quote exists, in the place the
        // tap took (its send turn is taken now). A post that cannot be quoted goes as a plain link.
        let mentions = resolveMentions(in: text).filter { groupMembers.contains($0) }
        mentionMap = [:]
        typingSent = false
        let clientId = UUID().uuidString
        let tapTs = Date().timeIntervalSince1970 * 1000
        let turn = ChatService.SendTurn.take(cid)
        var bubble = Message(localText: text, authorId: me, clientId: clientId, replyTo: nil, sendState: .sending)
        bubble.quoteId = ""
        let style = BubbleStyles.snapshotForSending(cid: cid)
        bubble.bubbleStyle = style.id
        bubble.bubbleDecor = style.decor
        repo.addPending(bubble)
        broadcastTyping(false)
        typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
        let members = isGroup ? groupMembers : nil
        let local = repo.items
        // The quote started while the link sat in the field (`prefetchPostLink`), when it is this link.
        let key = LinkPreviewService.firstURL(in: text)?.absoluteString
        let early = postLinkPrefetch?.url == key ? postLinkPrefetch?.token : nil
        postLinkPrefetch = nil
        Task { @MainActor in
            var qid: String?
            var token = await early?.value
            if token == nil,
               let pcid = await ChannelPostLink.cid(for: post),
               let pmid = await ChannelPostLink.mid(for: post, cid: pcid, local: pcid == cid ? local : []) {
                token = QuoteStore.shared.start(cid: pcid, mid: pmid) { nil }
            }
            if let token { qid = (try? await QuoteStore.shared.made(token))?.qid }
            repo.setPendingQuote(clientId: clientId, qid: qid)
            do {
                try await ChatService.sendText(cid: cid, text: text, clientId: clientId, group: members,
                                               mentions: mentions, tapTs: tapTs, turn: turn, quote: qid,
                                               style: style)
            } catch {
                repo.removePending(clientId: clientId)
                if input.isEmpty { input = text }
                showJumpToast("Couldn't send the message. Try again.")
            }
        }
    }

    /// ⛔ MY WORDS WITH A QUOTED CHANNEL POST (owner 2026-11-06). The bubble shows at once with the
    /// card (the quote was seeded when it was made), then the message goes out carrying only the
    /// quote's id. A send that fails takes the bubble back and puts the quote and the words back in
    /// the composer, rather than leaving a Resend that would go without its quote.
    private func sendQuote(_ q: QuoteDraft, text: String, composerCleared: Bool = false) {
        if q.qid.isEmpty, !q.token.isEmpty {
            // The composer clears NOW (2026-11-06 audit: a second tap while the quote was still being
            // made sent it twice, and words typed meanwhile were wiped); a refusal puts both back.
            input = ""
            withAnimation(.easeInOut(duration: 0.2)) { quoting = nil; replyingTo = nil }
            Task { @MainActor in
                guard let made = try? await QuoteStore.shared.made(q.token) else {
                    // The failed attempt is dropped; Send again starts a fresh one (2026-11-06 audit:
                    // the same failed token was reused and every retry failed at once).
                    var again = q
                    // The same picture as the first try: a sealed post's own, or the one the bar shows
                    // (a quote brought from another chat), or none for a plain post.
                    let maker = q.makePicture?.make
                    let shown = q.card.image.isEmpty ? q.picture?.jpegData(compressionQuality: 0.85) : nil
                    again.token = QuoteStore.shared.start(cid: q.card.cid, mid: q.card.mid) {
                        if let maker { return await maker() }
                        return shown
                    }
                    if quoting == nil { quoting = again; resolveQuote(again.token) }
                    if input.isEmpty { input = text }
                    showJumpToast("Couldn't quote this post. Try again.")
                    return
                }
                var ready = q
                ready.qid = made.qid
                ready.card = made.card
                sendQuote(ready, text: text, composerCleared: true)
            }
            return
        }
        sendTick &+= 1
        lastSendAt = Date()
        let mentions = resolveMentions(in: text).filter { groupMembers.contains($0) }
        // The deferred pass (the quote was still being made) already cleared the composer; whatever was
        // typed or started since then is left alone (2026-11-06 audit).
        if !composerCleared {
            mentionMap = [:]
            input = ""
            withAnimation(.easeInOut(duration: 0.2)) { quoting = nil; replyingTo = nil }
        }
        typingSent = false
        let clientId = UUID().uuidString
        let tapTs = Date().timeIntervalSince1970 * 1000
        let turn = ChatService.SendTurn.take(cid)
        var bubble = Message(localText: text, authorId: me, clientId: clientId, replyTo: nil, sendState: .sending)
        bubble.quoteId = q.qid
        let style = BubbleStyles.snapshotForSending(cid: cid)   // taken once, the send carries the same
        bubble.bubbleStyle = style.id
        bubble.bubbleDecor = style.decor
        repo.addPending(bubble)
        broadcastTyping(false)
        typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
        let members = isGroup ? groupMembers : nil
        Task {
            do {
                try await ChatService.sendText(cid: cid, text: text, clientId: clientId, group: members,
                                               mentions: mentions, tapTs: tapTs, turn: turn, quote: q.qid,
                                               style: style)
            } catch {
                await MainActor.run {
                    repo.removePending(clientId: clientId)
                    quoting = q
                    if input.isEmpty { input = text }
                    showJumpToast("Couldn't send the quote. Try again.")
                }
            }
        }
    }

    /// 2026-09-24 decision D-composer-1: a poll or location marker goes through the same pipeline as
    /// typed text: an optimistic bubble at once (which is also what makes the list glide down), the
    /// durable SendQueue entry, and the failed state with Resend / Delete. They used to call
    /// `sendText` straight and throw the error away, so an offline poll or location vanished.
    private func sendMarker(_ marker: String) {
        guard !marker.isEmpty else { return }
        impact(.light)
        sendTick &+= 1
        lastSendAt = Date()
        if DemoMode.isDemoConversation(cid) { repo.addDemoMessage(marker, from: me); return }   // as send()
        let clientId = UUID().uuidString
        let tapTs = Date().timeIntervalSince1970 * 1000      // owner audit 2026-10-06 chat #24, as send()
        let turn = ChatService.SendTurn.take(cid)
        repo.addPending(Message(localText: marker, authorId: me, clientId: clientId, replyTo: nil,
                                sendState: .sending))
        Task { await deliver(text: marker, reply: nil, clientId: clientId, tapTs: tapTs, turn: turn) }
    }

    /// Delete-for-me that also CANCELS an unsent message (audit): a pending or failed text has
    /// `id == clientId`, so hiding it locally left its durable SendQueue entry behind, and the next
    /// chat open re-sent it — arriving under a NEW doc id the hide could never match, so a message
    /// the user deleted was delivered to the other person and reappeared. For those, drop the queue
    /// entry and the optimistic bubble instead. Delivered messages keep the plain local hide.
    private func deleteForMe(_ m: Message) {
        if m.sendState != nil {
            if let clientId = m.clientId {
                SendQueue.remove(clientId: clientId)
                MediaSend.shared.cancel(clientId)   // a media upload mid-flight dies with the bubble
                // owner audit 2026-10-06 chat #23: and a TEXT send still alive in this process. The
                // fix above covered the relaunch; an offline send suspended inside `sendText` still
                // wrote the deleted message when the signal came back. (A no-op for media: only the
                // text path ever reads this.)
                ChatService.cancelTextSend(cid: cid, clientId: clientId)
                repo.removePending(clientId: clientId)
            }
            return
        }
        repo.hideForMe(m.id)
    }

    /// Delete for Everyone from the photo viewer, the bubble's way: the message becomes a tombstone
    /// NOW and the server work runs behind it. The viewer used to await the server before closing,
    /// a whole round trip with nothing moving (owner 2026-10-16: "is taking time").
    private func deleteForEveryoneFromViewer(_ m: Message) {
        let undoable = repo.markDeletedLocally(m.id)
        Task {
            if await !ChatService.deleteMessage(cid: cid, messageId: m.id) {
                await MainActor.run {
                    if undoable { repo.restoreAfterFailedDelete(m.id) }
                    showJumpToast("Couldn't delete for everyone. Check your connection and try again.")
                }
            }
        }
    }

    /// The signal came back: everything that failed on the way down gets one more go, without
    /// anybody having to notice it failed.
    private func signalReturned() {
        autoRetried.removeAll()
        autoRetryFailedMedia()
    }

    /// 2026-10-20 (owner): `FirestoreHub.swapped`, the Firestore client froze and a fresh one took
    /// over. The repository re-attaches its own listeners (its own observer); this view's two go to
    /// `FirestoreHub.drop` (removed off the main thread) and attach again on the new client. Then the
    /// open chat's queued sends go out again: a send waiting on the stuck client never comes back, so
    /// its claim is released first (`SendQueue.releaseClaimsAfterSwap`, once per swap whichever
    /// observer runs first). No double message: a text is written at `messages/{clientId}` and
    /// `alreadySent` is asked before each one.
    private func firestoreSwapped() {
        if groupCallListener != nil {
            FirestoreHub.drop([groupCallListener])
            groupCallListener = nil
            startGroupCallListener()
        }
        if ownGroupDoc.reg != nil {
            FirestoreHub.drop([ownGroupDoc.reg])
            ownGroupDoc.reg = nil
            startOwnGroupDoc()
        }
        guard !quiet else { return }
        Task { @MainActor in
            SendQueue.releaseClaimsAfterSwap()
            await drainSendQueue()
        }
        signalReturned()
    }

    /// ⚠️ NOT `onAppear`. The pendings are restored by `repo.start()`, which is asynchronous, so a
    /// sweep on the way in reads an empty list and finds nothing to retry. This waits for the
    /// conversation to actually have contents and then runs once.
    private func sweepOnFirstLoad() {
        guard !sweptOnOpen, !repo.items.isEmpty else { return }
        sweptOnOpen = true
        autoRetryFailedMedia()
    }

    /// ⛔ A FAILED MEDIA SEND NOW RETRIES ITSELF (owner, 2026-08-25: "every corner, even bad
    /// network"). `resend` below has always known how to re-drive one; nothing ever called it except
    /// a finger. On a connection that drops several times an hour that means most sends sit reading
    /// "Not delivered" until somebody notices them, which is not a network problem, it is ours.
    ///
    /// Runs when the chat opens and again every time the signal comes back. ONE automatic attempt per
    /// message per reconnection: the set below is cleared by the notification, so a send that keeps
    /// failing cannot spin, and the retry button is still there for anyone who wants it sooner.
    ///
    /// Text is deliberately skipped — it has `drainSendQueue`, which is persisted and survives an app
    /// kill, and re-driving the same text twice is how duplicates are made.
    private func autoRetryFailedMedia() {
        guard NetworkState.shared.isOnline else { return }
        for m in repo.items where m.sendState == .failed {
            guard m.type != "text", let key = m.clientId, !autoRetried.contains(key) else { continue }
            if SendQueue.isRefused(clientId: key) { continue }   // 2026-09-24 decision D-composer-2
            autoRetried.insert(key)
            resend(m)
        }
        clearStuckSends()
    }

    /// ⛔ A MESSAGE OF MINE THAT WILL NEVER GET ITS MEDIA, cleared instead of left spinning on
    /// somebody else's phone for ever.
    ///
    /// Photos, and now videos, write the message BEFORE the upload so the recipient sees a real
    /// bubble immediately. The cost of that trade is this case: if the app dies between the two
    /// halves — swiped away, jetsammed, out of battery mid-transcode — nothing is left to attach the
    /// media or to take the promise back, and the recipient keeps a bubble that spins for ever.
    /// Nothing has ever cleaned those up.
    ///
    /// Only mine, only ones with no send running in this process (a slow upload is not a stuck one),
    /// and only after thirty minutes, which is far past any send that is still going to land. The
    /// sender's own retry, if there is one, writes a NEW message, so deleting the abandoned promise
    /// cannot race it.
    private func clearStuckSends() {
        let cutoff = Date().addingTimeInterval(-30 * 60)
        for m in repo.items where m.authorId == me && m.uploading && m.createdAt < cutoff {
            if let key = m.clientId, MediaSend.shared.isInFlight(key) { continue }
            // ⛔ AND NEVER ONE THAT IS STILL OWED AN UPLOAD. A killed app leaves the transfer's
            // address on disk and the next launch finishes it — deleting the message in the
            // meantime would throw away the very thing that upload is for, and the bytes with it.
            // The record is removed the moment the upload lands or is abandoned, so this only ever
            // spares a message that genuinely still has something coming.
            if PendingUploadStore.hasJob(messageId: m.id) { continue }
            let id = m.id
            Task { await ChatService.cancelAnnounced(cid: cid, messageId: id) }
        }
    }

    // Re-try a failed message — re-drives the SAME send path that produced it, with the SAME clientId.
    // Per-type routing (video checked BEFORE localImageData, which only holds its THUMBNAIL — the old
    // single-branch retry re-sent that thumbnail as a photo, and audio/file/album retries sent nothing).
    private func resend(_ m: Message) {
        let clientId = m.clientId ?? UUID().uuidString
        // The original send may have actually SUCCEEDED after the failure flip (slow network): if its
        // echo is already in the window, just drop the stale failed pending — never send a duplicate.
        if repo.messages.contains(where: { $0.clientId == clientId }) {
            repo.removePending(clientId: clientId)
            return
        }
        // ⛔ ONE MEDIA SEND PER clientId AT A TIME (2026-09-24 audit). The auto-retry on reconnect and
        // a Retry tap landing in the same moment both reached this line before either send's echo
        // was in the window, and each send path writes a FRESH document: two uploads, two messages,
        // two pushes. Same claim the text path takes in `deliver` (`SendQueue.beginSending`), plus
        // the original send if it is still running here. Text is left to `deliver`, which claims
        // for itself; a claim released below if nothing was handed off.
        let mediaRetry = m.type != "text"
        if mediaRetry {
            guard !MediaSend.shared.isInFlight(clientId), SendQueue.beginSending(clientId) else { return }
        }
        var handedOff = false
        defer { if mediaRetry && !handedOff { SendQueue.endSending(clientId) } }
        repo.forgetOrder(rowId: clientId)   // chat #76: a resend sorts by its new send, not the old one
        repo.removePending(clientId: clientId)

        if m.isVideo {
            // Video retry needs the transcoded bytes we persisted to tmp. If that file is gone (OS
            // purged tmp / relaunch), DO NOT fall through to the image branch — localImageData holds
            // only the POSTER thumbnail, so that path would silently send a still photo instead of the
            // video. Re-mark failed and surface it instead.
            guard let path = m.localMediaURL,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
                repo.addPending(m)   // keep the failed video bubble; the payload is unrecoverable
                repo.markFailed(clientId: clientId)
                sendError = "This video can't be re-sent — please pick it again."
                return
            }
            var p = Message(localVideoThumb: m.localImageData ?? Data(), duration: m.duration ?? 0,
                            width: m.width ?? 1, height: m.height ?? 1,
                            authorId: me, clientId: clientId, sendState: .sending)
            p.localMediaURL = path; p.text = m.text
            p.quoteId = m.quoteId   // a quoted channel post rides the retry too, as for photos
            repo.addPending(p)
            handedOff = mediaRetry
            Task {
                defer { if mediaRetry { SendQueue.endSending(clientId) } }
                do {
                    try await ChatService.sendVideo(cid: cid, video: data, thumbnail: m.localImageData ?? Data(),
                                                    duration: m.duration ?? 0, width: m.width ?? 1, height: m.height ?? 1,
                                                    caption: m.text, clientId: clientId, group: isGroup ? groupMembers : nil,
                                                    quote: m.quoteId)
                    try? FileManager.default.removeItem(atPath: path)
                } catch { await MainActor.run { repo.markFailed(clientId: clientId) } }
            }
        } else if m.isAudio, let data = m.localAudioData ?? m.clientId.flatMap({ AudioRecorder.inFlightData(clientId: $0) }) {
            // ⚠️ THE FALLBACK IS THE WHOLE POINT. After a relaunch `localAudioData` is nil — the bytes
            // are never written into the message cache — so this branch used to fail its pattern
            // match, fall past every other branch, and do nothing at all.
            // 2026-09-24 feature-audit: a one-time note stays one-time on Resend and on the automatic
            // retry (both land here). It went out as an ordinary, replayable note with a waveform.
            let once = m.viewOnce
            var again = Message(localAudioData: data, duration: m.duration ?? 0, waveform: once ? [] : m.waveform,
                                authorId: me, clientId: clientId, sendState: .sending)
            again.viewOnce = once
            // Carry the parked file forward, or a retry that fails AGAIN comes back after the next
            // restart with nothing to try — the bug this branch exists to fix.
            again.localMediaURL = m.localMediaURL ?? AudioRecorder.parkInFlight(data, clientId: clientId)
            repo.addPending(again)
            handedOff = mediaRetry
            Task {
                defer { if mediaRetry { SendQueue.endSending(clientId) } }
                do {
                    try await ChatService.sendAudio(cid: cid, data: data, duration: m.duration ?? 0,
                                                    waveform: once ? [] : m.waveform, replyTo: m.replyTo,
                                                    clientId: clientId, group: isGroup ? groupMembers : nil,
                                                    viewOnce: once)
                    AudioRecorder.dropInFlight(clientId: clientId)
                }
                catch { await MainActor.run { repo.markFailed(clientId: clientId) } }
            }
        } else if m.isAlbum, !m.localAlbum.isEmpty {
            var again = Message(localAlbum: m.localAlbum, caption: m.text,
                                authorId: me, clientId: clientId, sendState: .sending)
            again.quoteId = m.quoteId   // never written, so its quote is still unspent
            repo.addPending(again)
            let album = m.localAlbum, text = m.text, quote = m.quoteId
            handedOff = mediaRetry
            Task {
                defer { if mediaRetry { SendQueue.endSending(clientId) } }
                await runRegisteredSend(clientId) {
                    try await ChatService.sendAlbum(cid: cid, images: album, caption: text,
                                                    clientId: clientId, group: isGroup ? groupMembers : nil,
                                                    quote: quote)
                }
            }
        } else if m.isFile, let path = m.localMediaURL,
                  let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            var p = Message(localFileName: m.fileName ?? "Document", fileSize: m.fileSize ?? data.count,
                            authorId: me, clientId: clientId, sendState: .sending)
            p.localMediaURL = path
            repo.addPending(p)
            handedOff = mediaRetry
            Task {
                defer { if mediaRetry { SendQueue.endSending(clientId) } }
                do {
                    try await ChatService.sendFile(cid: cid, data: data, fileName: m.fileName ?? "Document",
                                                   clientId: clientId, group: isGroup ? groupMembers : nil)
                    try? FileManager.default.removeItem(atPath: path)
                } catch { await MainActor.run { repo.markFailed(clientId: clientId) } }
            }
        } else if let data = m.localImageData {
            // Plain photo — retry keeps the caption AND the view-once flag (both were stripped before).
            var p = Message(localImageData: data, width: m.width ?? 1, height: m.height ?? 1,
                            authorId: me, clientId: clientId, sendState: .sending)
            p.text = m.text; p.viewOnce = m.viewOnce; p.replyTo = m.replyTo   // retry keeps the quote too
            p.quoteId = m.quoteId   // and a quoted channel post (never written, so still unspent)
            repo.addPending(p)
            handedOff = mediaRetry
            Task {
                defer { if mediaRetry { SendQueue.endSending(clientId) } }
                // `prepared`: `localImageData` is the very JPEG `sendPhoto` made for the upload, so
                // a retry sends it as it is instead of shrinking it again.
                do { try await ChatService.sendImage(cid: cid, data: data, replyTo: m.replyTo, clientId: clientId,
                                                     group: isGroup ? groupMembers : nil,
                                                     viewOnce: m.viewOnce, caption: m.text, prepared: true,
                                                     quote: m.quoteId) }
                catch { await MainActor.run { repo.markFailed(clientId: clientId) } }
            }
        } else if !m.text.isEmpty || m.quoteId != nil {
            // A quote with no words is still something to resend; the quote goes with it.
            // 2026-09-24 fix-all #220: the retried bubble keeps its link card; `deliver` takes the
            // mentions and the card to send from the queued entry.
            // The bubble keeps the style it was written with, and the resend carries that same one.
            let kept = SendQueue.entry(clientId: clientId)?.style
                ?? BubbleStyles.Snapshot(id: m.bubbleStyle, decor: m.bubbleDecor)
            var again = Message(localText: m.text, authorId: me, clientId: clientId,
                                replyTo: m.replyTo, sendState: .sending, linkPreview: m.linkPreview)
            again.bubbleStyle = kept.id
            again.bubbleDecor = kept.decor
            again.quoteId = m.quoteId
            repo.addPending(again)
            if let lp = m.linkPreview { repo.showLocalCard(clientId: clientId, card: lp) }   // 2026-10-23
            Task { await deliver(text: m.text, reply: m.replyTo, clientId: clientId, style: kept, quote: m.quoteId) }
        }
        // (empty text + no payload: nothing to resend — drop the pending rather than recreate a ghost)
    }

    // Send a photo with an instant optimistic bubble, then reconcile on the echo.
    // Send 2+ photos as ONE album (grid + one caption). Optimistic album bubble shows immediately.
    /// TEN PER ALBUM, THEN A NEW ALBUM. Picking twelve photos used to make ONE message of twelve, which
    /// the bubble could only show as ten tiles and a "+2" badge — a message you cannot actually see the
    /// contents of. Every messenger caps the group and starts another; twelve becomes 10 + 2.
    ///
    /// Chunked at the SEND, not in the bubble, so the cap is a property of the message rather than of one
    /// view: the album screen, the pager, the media gallery and the chat-list preview all count the same
    /// ten without each needing their own clamp. The caption rides the FIRST chunk only, the way a
    /// caption belongs to one message.
    private func sendAlbum(_ images: [UIImage], caption: String, hd: Bool) async {
        await takeAttachDraft(caption: caption)
        let datas = images.compactMap { $0.jpegData(compressionQuality: hd ? 0.95 : 0.85) }
        guard !datas.isEmpty else { return }
        let quote = await takeQuoteForMedia()   // rides the first album, like the caption
        for (i, chunk) in stride(from: 0, to: datas.count, by: Limits.albumMaxItems)
            .map({ Array(datas[$0 ..< min($0 + Limits.albumMaxItems, datas.count)]) })
            .enumerated() {
            await sendOneAlbum(chunk, caption: i == 0 ? caption : "", quality: PhotoQuality(hd: hd),
                               quote: i == 0 ? quote : nil)
        }
    }

    private func sendOneAlbum(_ datas: [Data], caption: String, quality: PhotoQuality, quote: String? = nil) async {
        // Demo: as sendPhoto — no local representation for media, so no-op (audit).
        if DemoMode.isDemoConversation(cid) { return }
        let previews = datas.map { ChatService.downscaledJPEG($0) }
        let clientId = UUID().uuidString
        await MainActor.run {
            var pending = Message(localAlbum: previews, caption: caption, authorId: me,
                                  clientId: clientId, sendState: .sending)
            pending.quoteId = quote
            repo.addPending(pending)
        }
        await runRegisteredSend(clientId) {
            try await ChatService.sendAlbum(cid: cid, images: datas, caption: caption,
                                            clientId: clientId, group: isGroup ? groupMembers : nil,
                                            quality: quality, quote: quote)
        }
    }

    /// Run a media send with its Task REGISTERED, so Cancel Sending can reach in and stop it, and
    /// with the cancelled outcome told apart from a real failure: a cancelled bubble is removed
    /// quietly (the user asked for that), a failed one is marked so Tap-to-retry appears.
    /// `onFailure` runs only for REAL failures, after the mark — for paths that also surface a
    /// message (the mixed-group send names its error).
    /// Stop an in-flight media send and take its bubble down — ALL THREE PIECES, because there are
    /// three and cancelling used to do only two.
    ///
    /// ⛔ THE THIRD IS THE MESSAGE DOCUMENT, and leaving it behind is his 2026-08-28 report: the X
    /// on an uploading photo "does nothing", Cancel Sending on a video takes seconds, and two
    /// "Video" bubbles sit spinning afterwards. The transfer really was being cancelled all along —
    /// what stayed was the committed document. The media paths commit the message BEFORE they
    /// upload the bytes, on purpose, so the recipient sees the bubble straight away; cancelling
    /// removed only the LOCAL optimistic row, so the committed one came right back through the
    /// listener with `uploading: true` and no url, and span for ever on both phones.
    ///
    /// Deleting it here rather than when the send task unwinds is also why this is now immediate:
    /// the task can take seconds to notice (a transcode, a retry backoff), and the reader should
    /// not have to watch that happen.
    private func cancelMediaSend(_ m: Message) {
        guard let clientId = m.clientId else { return }
        MediaSend.shared.cancel(clientId)
        // The document, if the send got as far as committing one. `announcedId` is the send's own
        // record; `m.id` covers a row that has already reconciled to the server copy, where the
        // row id stays the clientId and `id` has become the document's.
        //
        // ONLY WHILE STILL `.sending` (audit): `announcedId` also comes back nil once a send has
        // ALREADY finished (MediaSend.finish clears it) — at that point `m.id` is a real, DELIVERED
        // message, and falling back to it here would hard-delete it via `cancelAnnounced` instead of
        // doing nothing, for a Cancel tapped at the exact moment the send landed.
        //
        // ⛔ OR A SERVER ROW OF MINE STILL MARKED `uploading` — owner, 2026-10-04 on 824: "at 99% I
        // tap X, the photo goes blurred and loads forever". Once the announced document comes back
        // through the listener the row IS the server copy, and a server copy's `sendState` is nil,
        // so the old fallback never matched it: the upload was cancelled, the document stayed, and
        // with no media ever attached it showed its blurred placeholder and spinner for good.
        // `uploading` is the server's own word that no media has been attached yet, so taking that
        // document down can never remove a delivered photo.
        let announced = MediaSend.shared.announcedId(clientId)
            ?? (m.sendState == .sending && m.id != clientId ? m.id : nil)
            ?? (m.uploading && m.authorId == me && m.id != clientId ? m.id : nil)
        if let announced {
            Task { await ChatService.cancelAnnounced(cid: cid, messageId: announced) }
        }
        repo.removePending(clientId: clientId)
    }

    private func runRegisteredSend(_ clientId: String,
                                   onFailure: (@MainActor (Error) -> Void)? = nil,
                                   _ body: @escaping () async throws -> Void) async {
        let task: Task<Void, Error> = Task { try await body() }
        await MainActor.run { MediaSend.shared.register(clientId, task) }
        do {
            try await task.value
            await MainActor.run { MediaSend.shared.finish(clientId) }
        } catch {
            await MainActor.run {
                let cancelled = MediaSend.shared.wasCancelled(clientId) || error is CancellationError
                // A Cancel that landed while the message write was in flight: the send committed its
                // document AFTER `cancelMediaSend` looked for it and found nothing. Take it down now,
                // before `finish` forgets its id (2026-10-04 audit; same stuck blur as the 99% report).
                if cancelled, let announced = MediaSend.shared.announcedId(clientId) {
                    Task { await ChatService.cancelAnnounced(cid: cid, messageId: announced) }
                }
                MediaSend.shared.finish(clientId)
                if cancelled {
                    repo.removePending(clientId: clientId)   // every-tile-X'd path; Cancel already removed it
                } else {
                    repo.markFailed(clientId: clientId)
                    onFailure?(error)
                }
            }
        }
    }

    // Send a MIXED media group (photos + videos in order) as ONE album message. A single lone item
    // takes its dedicated fast path (photo editor / video approval already handled those); this is the
    // 2+ / mixed case. Videos are transcoded first, then everything ships in one sendMixedAlbum call.
    /// `clientId` non-nil means the attach sheet ALREADY posted the bubble (from its grid thumbnails,
    /// on the Send tap) and this call must adopt it rather than post a second one.
    private func sendMixedGroup(_ ordered: [SendMedia], caption: String, hd: Bool,
                                clientId posted: String? = nil) async {
        // Demo: as sendPhoto — no local representation for media, so no-op. Still retire a bubble the
        // attach sheet already posted, or it would sit "sending" forever with nothing left to resolve
        // it (audit).
        if DemoMode.isDemoConversation(cid) {
            if let posted { await MainActor.run { repo.removePending(clientId: posted) } }
            return
        }
        await takeAttachDraft(caption: caption)
        // A lone item → the normal single-media send (keeps the existing UX). That path posts its own
        // bubble, so retire the group bubble first — otherwise it would sit "sending" forever (this
        // happens when several were picked but only one survived the resolve).
        if ordered.count == 1 {
            if let posted { await MainActor.run { repo.removePending(clientId: posted) } }
            switch ordered[0] {
            case .image(let ui):
                if let d = ui.jpegData(compressionQuality: hd ? 0.95 : 0.85) {
                    await sendPhoto(d, caption: caption, quality: PhotoQuality(hd: hd))
                }
            case .video(let url, _, _):
                await sendVideo(from: url, caption: caption, hd: hd)
            }
            return
        }
        let quote = await takeQuoteForMedia()

        // Optimistic grouped bubble: thumbnails in order + which are videos (play badge). Build BOTH
        // arrays in ONE pass so their indices ALWAYS align (a compactMap'd previews vs a map'd flags
        // list drifted apart when a thumbnail failed to encode → play badges on the wrong tiles).
        //
        // SKIPPED ENTIRELY when the sheet already posted the bubble: this loop is N full-resolution
        // JPEG encodes plus N decode-resize-re-encodes on the main thread, and doing it before first
        // paint was half of the delay the user timed. The sheet's grid thumbnails render the same grid.
        let clientId = posted ?? UUID().uuidString
        if posted == nil {
            var previews: [Data] = []
            var isVideoFlags: [Bool] = []
            for item in ordered {
                let (thumb, isVid): (UIImage, Bool) = {
                    switch item {
                    case .image(let ui): return (ui, false)
                    case .video(_, let t, _): return (t, true)
                    }
                }()
                let jpeg = thumb.jpegData(compressionQuality: 0.7).map { ChatService.downscaledJPEG($0) }
                    ?? Data()   // keep a placeholder so the index stays in lockstep with the flags
                previews.append(jpeg)
                isVideoFlags.append(isVid)
            }
            await MainActor.run {
                repo.addPending(Message(localAlbum: previews, caption: caption, authorId: me,
                                        clientId: clientId, sendState: .sending, localAlbumIsVideo: isVideoFlags))
            }
        }

        if let quote { await MainActor.run { repo.setPendingQuote(clientId: clientId, qid: quote) } }

        // Build the send items: images as-is, videos transcoded (HD toggle) to the delivery codec. If
        // ANY item fails to prepare, fail the WHOLE group (don't silently drop an item — the album
        // would ship with fewer items than the bubble showed).
        var sendItems: [ChatService.AlbumSendItem] = []
        for item in ordered {
            switch item {
            case .image(let ui):
                guard let d = ui.jpegData(compressionQuality: hd ? 0.95 : 0.85) else {
                    await MainActor.run { repo.markFailed(clientId: clientId); sendError = "Couldn't prepare one of the photos. Remove it and try again." }
                    return
                }
                sendItems.append(.image(d))
            case .video(let url, let thumb, let duration):
                // Same size check + standard-quality retry as the single-video path (audit): without
                // it a mixed album could ship a video the server would refuse, or refuse the whole
                // group for no visible reason.
                var exported = await VideoTranscoder.prepare(url, hd: hd)
                if hd, let big = exported, big.data.count > Limits.videoMessageBytes {
                    exported = await VideoTranscoder.prepare(url, hd: false)
                }
                guard let prepared = exported else {
                    try? FileManager.default.removeItem(at: url)   // audit: else left this temp file behind
                    await MainActor.run { repo.markFailed(clientId: clientId); sendError = "Couldn't process one of the videos. Remove it, or try a shorter clip." }
                    return
                }
                try? FileManager.default.removeItem(at: url)
                guard prepared.data.count <= Limits.videoMessageBytes else {
                    await MainActor.run {
                        repo.markFailed(clientId: clientId)
                        sendError = "One of the videos is \(prepared.data.count / 1_048_576) MB, and the most that can be sent is \(Limits.videoMessageBytes / 1_048_576) MB. Try a shorter clip."
                    }
                    return
                }
                let thumbData = thumb.jpegData(compressionQuality: 0.8) ?? prepared.thumbnail
                sendItems.append(.video(prepared.data, thumbnail: thumbData,
                                        duration: duration > 0 ? duration : prepared.duration,
                                        width: prepared.width, height: prepared.height))
            }
        }
        guard !sendItems.isEmpty else { await MainActor.run { repo.markFailed(clientId: clientId) }; return }
        let items = sendItems
        // Same reasoning as sendVideo's catch: a failure that names no cause cannot be acted on
        // by the sender or fixed by anybody. A CANCEL is not a failure — the helper removes the
        // bubble quietly and never reaches the failure hook.
        await runRegisteredSend(clientId, onFailure: { error in
            debugLog("sendMixedAlbum failed:", error)
            sendError = "Couldn't send. \(error.localizedDescription)"
        }) {
            try await ChatService.sendMixedAlbum(cid: cid, items: items, caption: caption,
                                                 clientId: clientId, group: isGroup ? groupMembers : nil,
                                                 quality: PhotoQuality(hd: hd), quote: quote)
        }
    }

    // MARK: Attach tile opens (the fly out of a grid tile; see MediaOpen.fly)

    /// `load`: the pictures still arriving for a photo tapped in the grid (nil = `ui` is already the
    /// full photo, as from a selection). The flight starts on `ui` at once; the sharper picture
    /// replaces the flying copy mid-air and reaches the editor; the full photo frees the tools.
    private func openAttachPhoto(_ ui: UIImage, assetId: String, load: AttachPhotoLoad? = nil) {
        // The editor opens OVER the media sheet (sheet stays underneath): X closes just the
        // editor and lands BACK on the sheet to pick another image (user request — closing
        // the sheet first meant X dumped you all the way to the chat).
        //
        // ⛔ OUT OF THE TILE, NOT UP FROM THE BOTTOM — owner, 2026-10-14. The cover's own
        // slide is what came up from the bottom edge. Now the chat viewer's pipeline does
        // it: the photo flies from the tile's live rect onto the editor's rest rect, and the
        // cover appears under the copy with no animation. The tile is hidden for the flight
        // so the photo is never on screen twice. The sheet itself is not touched.
        let key = MediaOpenRects.key(.attach, assetId)
        // The landing is sized from the photo's exact pixel size when the library gave it (the
        // rough preview's can be a pixel off in aspect; see `AttachPhotoLoad.pixelSize`).
        let size = (load?.pixelSize).flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil } ?? ui.size
        // liveRect asks the tile's own view (converted to the window), so the sheet
        // sitting part-way down the screen is measured, not assumed.
        OpenTrace.note("photo rects live=\(OpenTrace.r(MediaOpenRects.liveViewRect(key))) "
                       + "drawn=\(OpenTrace.r(MediaOpenRects.drawnRect(key))) "
                       + "recorded=\(OpenTrace.r(MediaOpenRects.recordedRect(key))) "
                       + "clip=\(OpenTrace.r(MediaOpenRects.attachClipRect)) "
                       + "to=\(OpenTrace.r(ChatImageEditor.restRect(size))) size=\(OpenTrace.s(size)) "
                       + "ui=\(OpenTrace.s(ui.size)) pixel=\(OpenTrace.s(load?.pixelSize)) "
                       + "radius=\(Int(ChatImageEditor.restCornerRadius(size)))")
        guard let from = MediaOpenRects.liveRect(key),
              let to = ChatImageEditor.restRect(size) else {
            OpenTrace.end("photo NO GEOMETRY: plain cover")
            // No geometry to fly from: the plain cover, still fed the better pictures as they come.
            let arrival = EditorArrival(landed: true, fullReady: load == nil)
            load?.onScreen = { arrival.image = $0 }
            load?.onFull = { arrival.image = $0; arrival.fullReady = true }
            panelEditImage = EditImageWrap(image: ui, arrival: arrival)
            return
        }
        MediaSourceVisibility.shared.hide(key)
        let arrival = EditorArrival(landed: false, fullReady: load == nil)
        let flight = MediaOpen.fly(image: ui, from: from, sourceCornerRadius: 0,
                      clip: MediaOpenRects.attachClipRect,
                      to: to, destinationCornerRadius: ChatImageEditor.restCornerRadius(size),
                      // ⛔ THE CHAT VIEWER'S OWN OPEN — owner 2026-10-15: "at the end it does a small
                      // pop; make it exactly like opening a photo someone sent me, which finishes
                      // clean". The pushed start this used (1 - e^-15t) rushed 90% of the way and then
                      // crept, and that change of pace read as a pop. Same spring as the received
                      // photo now (`MediaOpen.spring`: response 0.25, critically damped, from rest).
                      timing: MediaOpen.spring,
                      timingDuration: MediaOpen.duration,
                      backdropFade: MediaOpen.attachBackdropFade,
                      // ⛔ THE TOOLS FADE IN DURING THE FLIGHT — owner 2026-10-14: they
                      // "pop" when they appear after the photo lands. The reference picker
                      // puts its gallery up at the START, tools fading in 0.15s with the
                      // black, photo flying under them. So the editor is presented now,
                      // showing only its tools until `arrival` says the photo landed.
                      onStart: {
                          // Through the gate: a tap right after a close must not be
                          // dropped by SwiftUI. A queued open runs later, outside this
                          // no-animation transaction, so it carries its own: otherwise
                          // the cover would slide up from the bottom again.
                          OpenTrace.note("onStart (editor asked for)")
                          MediaPresentGate.present {
                              OpenTrace.note("editor presenting")
                              // ⛔ UIKIT'S OWN SWITCH TOO, NOT ONLY THE TRANSACTION — owner 2026-10-14:
                              // "sometimes the buttons come up from the bottom, sometimes not". The
                              // call screen hit the same thing (`InstantCover`): on device a
                              // no-animation transaction alone does not always stop the system
                              // cover's slide, so the tools slid up under the flying photo now and
                              // then. Same guard here, for every attach editor.
                              InstantCover.run {
                                  panelEditImage = EditImageWrap(image: ui, sourceKey: key, arrival: arrival)
                              }
                          }
                      }) {
            arrival.landed = true
            OpenTrace.note("landed (editor photo shown)")
            // The editor is opaque over the tile by now; give it back for the close to find.
            DispatchQueue.main.async { MediaSourceVisibility.shared.reveal() }
        }
        // The pictures that follow the tap (see `AttachRecentsStrip.pick`): the sharper one onto the
        // flying copy and into the editor, the full one into the editor, which frees its tools.
        load?.onScreen = { better in flight.replace(image: better); arrival.image = better }
        load?.onFull = { full in arrival.image = full; arrival.fullReady = true }
    }

    /// Two or more selected: the pager (or the all-video editor) opens ON the tapped item, flying out
    /// of its tile. A tap on a tile that is not in the selection opens on the first item, as before,
    /// and flies from that item's tile when it is on screen.
    private func openAttachSelection(_ items: [ApprovalMedia], tapped: String?) {
        let start = tapped.flatMap { t in items.firstIndex { $0.id == t } } ?? 0
        let item = items[start]
        let clips = ThreadView.videoClips(from: items)
        let key = MediaOpenRects.key(.attach, item.id)
        guard let still = item.thumb, let from = MediaOpenRects.liveRect(key),
              let to = clips != nil ? VideoApprovalView.restRect(still.size)
                                    : MediaApprovalView.restRect(still.size, video: item.isVideo) else {
            if let clips { panelMultiVideo = MultiVideoWrap(clips: clips, start: start) }
            else { panelMediaApprove = MediaWrap(items: items, start: start) }
            return
        }
        MediaSourceVisibility.shared.hide(key)
        let arrival = EditorArrival(landed: false)
        MediaOpen.fly(image: still, from: from, sourceCornerRadius: 0,
                      clip: MediaOpenRects.attachClipRect,
                      to: to, destinationCornerRadius: ChatImageEditor.restCornerRadius(still.size),
                      // The chat viewer's own open, as the single photo (owner 2026-10-15).
                      timing: MediaOpen.spring,
                      timingDuration: MediaOpen.duration,
                      backdropFade: MediaOpen.attachBackdropFade,
                      onStart: {
                          MediaPresentGate.present {
                              InstantCover.run {   // see openAttachPhoto
                                  if let clips {
                                      panelMultiVideo = MultiVideoWrap(clips: clips, start: start, arrival: arrival)
                                  } else {
                                      panelMediaApprove = MediaWrap(items: items, start: start, arrival: arrival)
                                  }
                              }
                          }
                      }) {
            arrival.landed = true
            DispatchQueue.main.async { MediaSourceVisibility.shared.reveal() }
        }
    }

    /// `load`: the video's pieces still arriving (see `AttachRecentsStrip.pick`). The flight starts
    /// on `poster` at once; the sharper poster replaces the flying copy mid-air and reaches the
    /// editor; the editor builds its player when the file can be played.
    private func openAttachVideo(poster: UIImage?, assetId: String, load: AttachVideoLoad) {
        // TAP a video → trim editor OVER the media sheet (sheet stays underneath): X closes just
        // the editor and lands BACK on the sheet to pick another (was closing the sheet first,
        // which dumped you all the way to the chat on a stray X).
        //
        // ⛔ VIDEOS TOO — owner 2026-10-14: "you forgot videos, it still comes from the
        // bottom". The photo's open exactly, with a still of the video as the flying copy.
        let key = MediaOpenRects.key(.attach, assetId)
        guard let poster, poster.size.width > 0, let from = MediaOpenRects.liveRect(key),
              let to = VideoApprovalView.restRect(poster.size) else {
            // No poster or no geometry to fly from: the plain cover, which waits for the file itself.
            panelVideoApprove = VideoWrap(url: VideoApprovalView.placeholderURL, poster: poster, load: load)
            return
        }
        MediaSourceVisibility.shared.hide(key)
        let arrival = EditorArrival(landed: false)
        let flight = MediaOpen.fly(image: poster, from: from, sourceCornerRadius: 0,
                      clip: MediaOpenRects.attachClipRect,
                      to: to, destinationCornerRadius: ChatImageEditor.restCornerRadius(poster.size),
                      // The chat viewer's own open, as the single photo (owner 2026-10-15).
                      timing: MediaOpen.spring,
                      timingDuration: MediaOpen.duration,
                      backdropFade: MediaOpen.attachBackdropFade,
                      onStart: {
                          MediaPresentGate.present {
                              InstantCover.run {   // see openAttachPhoto
                                  panelVideoApprove = VideoWrap(url: VideoApprovalView.placeholderURL, sourceKey: key,
                                                                poster: poster, arrival: arrival, load: load)
                              }
                          }
                      }) {
            arrival.landed = true
            DispatchQueue.main.async { MediaSourceVisibility.shared.reveal() }
        }
        // The sharper poster, when it comes: onto the flying copy and into the editor (its stand-in
        // and its fly-home read `arrival.image`).
        load.onScreen = { better in flight.replace(image: better); arrival.image = better }
    }

    private func sendPhoto(_ data: Data, viewOnce: Bool = false, caption: String = "",
                           quality: PhotoQuality = .default) async {
        // Demo: no local representation for media (repo.addDemoMessage, used by send()/sendMarker(),
        // is text-only), so short-circuit rather than run a real upload against a person who does
        // not exist — it would only hang or fail (audit).
        if DemoMode.isDemoConversation(cid) { return }
        await takeAttachDraft(caption: caption)
        // A view-once photo never carries a quote; the bar stays for the next send.
        let quote: String?
        if viewOnce { quote = nil } else { quote = await takeQuoteForMedia() }
        // ONE ENCODE, OFF THE MAIN THREAD (2026-10-23). The bubble's picture and the upload used to
        // be two separate decode-resize-encode passes over the full 12 MP photo, one for each. Now
        // the photo is made once at the send size and the bubble shows those same bytes, so the
        // upload starts sooner and a retry resends exactly what was shown.
        let preview = await Task.detached(priority: .userInitiated) {
            ChatService.sendJPEG(data, quality: quality)
        }.value
        let size = UIImage(data: preview)?.size ?? CGSize(width: 1, height: 1)
        let clientId = UUID().uuidString
        // A photo sent while replying carries the reply (like text/voice) and clears the bar.
        let reply = replyingTo.map {
            ReplyRef(id: $0.id, authorId: $0.authorId,
                     text: replyQuoteText($0))
        }
        await MainActor.run {
            var pending = Message(localImageData: preview, width: Double(size.width), height: Double(size.height),
                                  authorId: me, clientId: clientId, sendState: .sending)
            pending.viewOnce = viewOnce
            pending.text = caption   // caption rides inside the image bubble
            pending.replyTo = reply
            pending.quoteId = quote
            repo.addPending(pending)
            withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
        }
        // Registered like sendOneAlbum, so Cancel Sending can actually stop this upload instead of
        // letting it run to completion in the background (audit).
        await runRegisteredSend(clientId) {
            try await ChatService.sendImage(cid: cid, data: preview, replyTo: reply, clientId: clientId, group: isGroup ? groupMembers : nil, viewOnce: viewOnce, caption: caption,
                                            prepared: true, quote: quote)
        }
    }

    // Save a chat photo to the camera roll (decrypts if needed) with a success haptic.
    @MainActor private func saveImageToPhotos(_ m: Message) async {
        // Disable Sharing › No Saving, re-checked here so a menu opened before it was switched on
        // cannot save through it.
        guard savingAllowed else { return }
        // A still-UPLOADING album keeps its bytes in localAlbum — the single-image paths below are
        // all nil for it, so the menu's Save Image silently did nothing (audit). Save its photos
        // (video items skipped) with one shared authorization pass.
        if !m.localAlbum.isEmpty {
            let images = m.localAlbum.enumerated()
                .filter { i, _ in !(m.localAlbumIsVideo.indices.contains(i) && m.localAlbumIsVideo[i]) }
                .compactMap { UIImage(data: $0.element) }
            guard !images.isEmpty else { return }
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else { photosDenied = true; return }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for image in images { PHAssetChangeRequest.creationRequestForAsset(from: image) }
                }
                Haptics.notify(.success)
                showJumpToast("Saved")
            } catch {
                showJumpToast("Couldn't save photo")
            }
            return
        }
        var ui: UIImage?
        if let local = m.localImageData { ui = UIImage(data: local) }
        else if let s = m.imageUrl {
            if let cached = DiskImageCache.shared.memoryImage(s) { ui = cached }
            else if let cached = await DiskImageCache.shared.image(for: s) { ui = cached }
            else if let url = URL(string: s), let (cipher, _) = try? await MediaSession.shared.data(from: url) {
                if let meta = m.enc, let dec = await Crypto.shared.decryptBytes(cid, cipher: cipher, meta: meta) {
                    ui = UIImage(data: dec)
                } else { ui = UIImage(data: cipher) }
            }
        }
        guard let image = ui else { showJumpToast("Couldn't save photo"); return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { photosDenied = true; return }
        // Success haptic and "Saved" only when the photo really landed in the library.
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: image) }
            Haptics.notify(.success)
            showJumpToast("Saved")
        } catch {
            showJumpToast("Couldn't save photo")
        }
    }

    private func deliver(text: String, reply: ReplyRef?, clientId: String, mentions: [String] = [],
                         draft: LinkPreviewService.LinkDraft? = nil,
                         lateCard: Task<LinkPreviewService.LinkDraft?, Never>? = nil,
                         tapTs: Double? = nil, turn: ChatService.SendTurn? = nil,
                         style: BubbleStyles.Snapshot? = nil, bold: [NSRange]? = nil,
                         quote: String? = nil) async {
        // owner audit 2026-10-06 chat #24: a place in the send line taken at the tap is given back on
        // EVERY way out of here (the early return below included), or the next send would wait on it.
        defer { turn?.finish() }
        // DURABLE: persist the send BEFORE the network call so a mid-send app kill doesn't lose the
        // message — it's re-driven on the next chat open (drainSendQueue). Removed once it lands.
        // 2026-09-24 fix-all #220: a Retry or a re-drive used to send bare text, dropping the
        // mentions and the link card. The queued entry now keeps both; a call without them (Retry,
        // the reopen drain) takes them from the entry this same send wrote the first time.
        let prior = SendQueue.entry(clientId: clientId)
        let mentions = mentions.isEmpty ? (prior?.mentions ?? []) : mentions
        // The bubble style taken when the message was written; a retry keeps the queued one.
        let now = BubbleStyles.snapshotForSending(cid: cid)
        let style = style ?? prior?.style ?? now
        let bold = bold ?? TextFormat.ranges(prior?.bold)   // a retry keeps the queued spans
        // The quote too (audit Q10): the reopen drain passes none, and must not send it bare.
        let quote = quote ?? prior?.quote
        var storedPreview: (url: String, title: String, desc: String)?
        if let d = draft {
            storedPreview = (url: d.url.absoluteString, title: d.title, desc: d.desc)
        } else if let p = prior, let u = p.previewUrl {
            storedPreview = (url: u, title: p.previewTitle ?? "", desc: p.previewDesc ?? "")
        }
        var priorPreview: ChatService.OutgoingLinkPreview?
        if draft == nil, let p = prior { priorPreview = await SendQueue.outgoingPreview(for: p) }
        SendQueue.add(clientId: clientId, cid: cid, text: text, mentions: mentions, reply: reply,
                      ts: Date().timeIntervalSince1970, preview: storedPreview, style: style,
                      bold: TextFormat.spans(bold), quote: quote)
        // Already on its way (an offline send suspends, it does not fail): a Retry tap or a reopen
        // drain must not start a second copy (2026-09-24 audit, see `SendQueue.beginSending`). The
        // bubble stays; the original's echo or failure settles it.
        guard SendQueue.beginSending(clientId) else { return }
        defer { SendQueue.endSending(clientId) }
        // A card still loading shows on my bubble the moment it is in, landed or not.
        let cardKey = SendQueue.previewImageKey(clientId)
        if let lateCard {
            Task { @MainActor in
                guard let d = await lateCard.value else { return }
                if let img = d.image { DiskImageCache.shared.store(img, for: cardKey) }
                SendQueue.setPreview(clientId: clientId, url: d.url.absoluteString, title: d.title, desc: d.desc)
                repo.showLocalCard(clientId: clientId, card: Message.LinkPreviewData(
                    url: d.url.absoluteString, title: d.title, desc: d.desc,
                    imageUrl: d.image == nil ? nil : cardKey, imageEnc: nil))
            }
        }
        do {
            let preview = draft.map {
                ChatService.OutgoingLinkPreview(url: $0.url.absoluteString, title: $0.title,
                                                desc: $0.desc, imageJPEG: $0.imageJPEG)
            } ?? priorPreview   // 2026-09-24 fix-all #220
            // 2026-10-23 (owner, build 1014): the text goes WITHOUT its card, so nothing (fetch,
            // seal, image upload) stands between Send and the write. The card follows below.
            try await ChatService.sendText(cid: cid, text: text, replyTo: reply, clientId: clientId,
                                           group: isGroup ? groupMembers : nil, mentions: mentions,
                                           preview: nil, tapTs: tapTs, turn: turn, quote: quote,
                                           style: style, bold: bold)
            SendQueue.remove(clientId: clientId)   // landed → no re-drive needed
            let members = isGroup ? groupMembers : nil
            let convId = cid
            // Its own task: the send line (`turn`) is not held while the card is attached.
            Task {
                var card = preview
                if card == nil, let d = await lateCard?.value {
                    card = ChatService.OutgoingLinkPreview(url: d.url.absoluteString, title: d.title,
                                                           desc: d.desc, imageJPEG: d.imageJPEG)
                }
                var ok = false
                if let card {
                    ok = await ChatService.attachLinkPreview(cid: convId, clientId: clientId,
                                                             preview: card, group: members)
                }
                if !ok { await MainActor.run { repo.dropLocalCard(clientId: clientId) } }
            }
        } catch {
            // Keep the message as a failed bubble (tap to retry); flag the encryption case. The queue
            // entry stays so the next chat open retries it automatically.
            // 2026-09-24 decision D-composer-2: unless the server refused it (a rule said no). That
            // one is flagged so nothing retries it by itself; it stays a failed bubble with Resend /
            // Delete, and its "Message not sent" sheet says why (`refusedReason`, 2026-09-24 feature-audit).
            if SendQueue.isPermanentRefusal(error) {
                SendQueue.markRefused(clientId: clientId)
                noteRefused(clientId: clientId)   // owner 2026-10-21
            }
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                if error is MissingRecipientKeyError {
                    sendError = isGroup
                        ? "No one in this group has set up encryption yet. Your message will send once a member opens Fariin."
                        : "\(title) hasn't opened Fariin yet, so encryption isn't set up. Tap the message to send it again once they have."
                }
            }
        }
    }

    // Re-drive any persisted text sends for this chat that never completed (app killed mid-send). Skips
    // ones that actually landed (clientId already on the server) to avoid duplicates.
    private func drainSendQueue() async {
        for entry in SendQueue.pending(for: cid) {
            // 2026-09-24 decision D-composer-2: a queued VOICE note is not text. This loop read its
            // empty `text`, sent it as an empty text message and overwrote the voice entry. Voice is
            // re-driven by the launch drain and by the failed-media retry on reconnect.
            if entry.audioDuration != nil { continue }
            // Already reconciled in this session's window? skip.
            if repo.messages.contains(where: { $0.clientId == entry.clientId }) { SendQueue.remove(clientId: entry.clientId); continue }
            if await SendQueue.alreadySent(cid: cid, clientId: entry.clientId) { SendQueue.remove(clientId: entry.clientId); continue }
            let reply: ReplyRef? = entry.replyId.map { ReplyRef(id: $0, authorId: entry.replyAuthor ?? "", text: entry.replyText ?? "") }
            await MainActor.run {
                // `pending` too (2026-09-24 audit): the repo restores this chat's pending bubbles
                // from its cache on open, so checking only the server list drew the same message twice.
                if !repo.messages.contains(where: { $0.clientId == entry.clientId }),
                   !repo.pending.contains(where: { $0.clientId == entry.clientId }) {
                    // 2026-09-24 fix-all #220: redraw the link card the queued send carries.
                    let card = entry.previewUrl.map {
                        Message.LinkPreviewData(url: $0, title: entry.previewTitle ?? "", desc: entry.previewDesc ?? "",
                                                imageUrl: SendQueue.previewImageKey(entry.clientId), imageEnc: nil)
                    }
                    var redrawn = Message(localText: entry.text, authorId: me, clientId: entry.clientId,
                                          replyTo: reply, sendState: entry.refused == true ? .failed : .sending,
                                          linkPreview: card)
                    if let style = entry.style {   // the style it was written with, as it will land
                        redrawn.bubbleStyle = style.id
                        redrawn.bubbleDecor = style.decor
                    }
                    redrawn.boldSpans = entry.bold
                    redrawn.quoteId = entry.quote   // the quote card it was sent with (audit Q10)
                    repo.addPending(redrawn)
                    if let card { repo.showLocalCard(clientId: entry.clientId, card: card) }   // 2026-10-23
                }
            }
            // 2026-09-24 decision D-composer-2: a refused send is drawn as failed and waits for the
            // user's Resend or Delete; it is not sent again by itself.
            if entry.refused == true {
                await MainActor.run { repo.markFailed(clientId: entry.clientId) }
                continue
            }
            await deliver(text: entry.text, reply: reply, clientId: entry.clientId, mentions: entry.mentions)
        }
    }

    // Call record as a message bubble. Outgoing = right-aligned accent
    // bubble; incoming & missed = left-aligned received bubble. Inside: a circular call
    // A newer-version feature this build can't render: a centered, system-notification-style card (icon +
    // explanation) — deliberately distinct from any chat bubble so it can't be read as normal content.
    private func unsupportedRow(_ m: Message) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.circle.fill").font(.system(size: 15))
            Text("This message was sent using a newer version of the app. Update to the latest version to view it.")
                .font(.system(size: 12, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.leading)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Theme.received(dark).opacity(0.7),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(Color.secondary.opacity(0.25), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        .frame(maxWidth: 300)
        .frame(maxWidth: .infinity)   // centered in the thread
        .padding(.vertical, 6)
    }

    // Centered gray system event ("X added Y", "Z left", "renamed to…") — group only.
    // reference-style pin notice: "X pinned "snippet…"" / "X pinned a photo" — the system-row capsule
    // with the pinner's name bolded; tapping jumps to the pinned message (pages history in if needed).
    private func pinNoticeRow(_ m: Message, _ pin: PinNoticeCard,
                              jumpTo: @escaping (String) -> Void) -> some View {
        Button { jumpTo(pin.messageId) } label: {
            // ONE uniform line, exactly the day pill's treatment (user: make it the same, no
            // difference). The old per-word weight split is gone with it — "Today" is one weight,
            // so this is too.
            Text("\(m.authorId == me ? "You" : personName(m.authorId)) pinned \(pin.label)")
                .lineLimit(1)
                .modifier(ChatNoticePill(dark: dark, onWallpaper: chatHasWallpaper, blur: wallpaperBlur))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
    }

    private func systemRow(_ m: Message) -> some View {
        systemText(m)
            .multilineTextAlignment(.center)
            .modifier(ChatNoticePill(dark: dark, onWallpaper: chatHasWallpaper, blur: wallpaperBlur))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
    }

    /// ⛔ "(icon) You set disappearing message time to 1 week." — owner, 2026-08-25. The timer notice
    /// is worded HERE, per reader, from the value the writer attached: "You" when I set it, the
    /// person's name when they did, the timer glyph in front. The stored sentence (with the writer's
    /// name baked in) is still what the chat list and older builds show; every other system notice
    /// still renders its stored text unchanged.
    private func systemText(_ m: Message) -> Text {
        guard let secs = m.disappearSeconds else { return Text(m.text) }
        let who = personName(m.authorId)
        let line = secs > 0
            ? " \(who) set disappearing message time to \(ChatService.disappearLabel(secs))."
            : " \(who) turned off disappearing messages."
        return Text(Image(systemName: "timer")) + Text(line)
    }

    // DISPLAY-TIME guard for reply-quote snippets: quotes persisted BEFORE the safeText fix carry the
    // raw "fariin-…:" marker forever (they're encrypted snapshots) — map them to friendly labels when
    // rendering, so old quotes clean up too.
    static func quoteLabel(_ t: String) -> String { quoteSafeLabel(t) }
    private static func _unusedQuoteLabelBody(_ t: String) -> String {
        if t.hasPrefix(Message.contactMarker) { return "Contact" }
        if t.hasPrefix(Message.locationMarker) { return "Location" }
        if t.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil { return "Message" }
        return t
    }

    // icon, bold status, a muted subtitle (duration or "Tap to call back"), and the
    // timestamp bottom-right. Tap anywhere to call back.
    private func callRow(_ m: Message) -> some View {
        let mine = m.callerUid == me
        // LIVE STATES (owner's 2026-08-12 reference): the row exists from the first ring — "Ringing",
        // then "Ongoing" at connect — and recordCall finalises the SAME row in place. The age
        // fallbacks are the safety net for a writer that died mid-call: an orphan "ringing" renders
        // as a normal unanswered call, a stale "ongoing" as a plain ended one.
        let age = Date().timeIntervalSince(m.createdAt)
        let ringing = m.callOutcome == "ringing" && age < 120
        let ongoing = m.callOutcome == "ongoing" && age < 4 * 3600
        // Legacy "declined" records (written before declines were removed from the log — his
        // 2026-08-12 order) render exactly as missed: the caller reads "No answer",
        // the decliner reads the same red "Missed call" as an ignored ring.
        let missed = m.callOutcome == "missed" || m.callOutcome == "declined"
            || (m.callOutcome == "ringing" && age >= 120)
        let video = m.callVideo
        // Call semantics (user spec): "Missed call" (red) is ONLY for calls I RECEIVED and didn't
        // answer. When I was the CALLER and nobody picked up, it's an outgoing call with "No answer" —
        // neutral colors, outgoing arrow — never red, never "tap to call back" (I was the one calling).
        let incomingMissed = missed && !mine
        let statusText: String = {
            if video { return incomingMissed ? "Missed video call" : "Video call" }
            return incomingMissed ? "Missed voice call" : "Voice call"
        }()
        let time = m.createdAt.formatted(date: .omitted, time: .shortened)
        // Second line: status + time, kept short so the bubble stays compact.
        let detail: String = {
            if ringing { return "Ringing · \(time)" }
            if ongoing { return "Ongoing · \(time)" }
            if incomingMissed { return "Call back · \(time)" }   // short: the bubble wears the COMPACT width now
            if missed { return "No answer · \(time)" }            // MY unanswered outgoing call
            if let d = m.callDuration, d > 0 { return "\(callLogDuration(d)) · \(time)" }
            return "\(mine ? "Outgoing" : "Incoming") · \(time)"
        }()
        let iconName: String = {
            if video { return incomingMissed ? "video.slash.fill" : "video.fill" }
            if incomingMissed { return "phone.arrow.down.left" }
            return mine ? "phone.arrow.up.right" : "phone.arrow.down.left"
        }()
        // Match the REGULAR bubble palette so the call bubble follows the user's chosen chat colour instead
        // of always being the brand accent (user report: "call bubble is a different colour even when I
        // change the bubble colour"). myFill = the per-chat colour or the default bubble; text is white on it,
        // exactly like every other sent bubble (onMyBubble).
        let myBubbleFill: AnyShapeStyle = chatColorSpec?.fill ?? AnyShapeStyle(Theme.defaultBubble(dark))
        let iconColor: Color = incomingMissed ? .red : (mine ? .white : Theme.accent(dark))
        let circleBg: Color = mine ? Color.white.opacity(0.22)
            : (incomingMissed ? Color.red.opacity(0.14) : Theme.accent(dark).opacity(0.14))

        return HStack(spacing: 0) {
            if mine { Spacer(minLength: 60) }
            // No flexible Spacer inside -> the bubble hugs its content (compact, not a banner).
            // SIZE HISTORY: first cut thin (15/12/34); his side-by-side bumped it up (17/14/40);
            // 2026-08-12 he called that long and the height pieces came down (title 16, detail 13,
            // disc 34); 2026-08-13 he measured 220 × 60 off his own screenshot; and later the same
            // day, beside theirs, the width stopped being a number at all. See the block below the
            // content for where those numbers come from now.
            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    Circle().fill(circleBg).frame(width: 34, height: 34)
                    Image(systemName: iconName)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(iconColor)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(statusText)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(mine ? Color.white : .primary)
                        .lineLimit(1)
                    Text(detail)
                        .font(.system(size: 13))
                        .foregroundStyle(mine ? Color.white.opacity(0.75) : .secondary)
                        .lineLimit(1)
                }
            }
            // FIFTH CALIBRATION, AND THE WIDTH IS NOT A NUMBER ANY MORE (2026-08-13, "ours still
            // looks long… make it what size they use"). Read from their call bubble rather than
            // guessed: title medium 16, label regular 13, content height 47 inside 6pt top and
            // bottom insets — 59 — and a width of `max(titleWidth, labelsWidth + 14) + 22 + 54`.
            // Every term of that is content. Theirs HUGS, and that is the whole difference: at a
            // fixed 220 a short label like "Video call · 3:01 AM" leaves a stretch of empty bubble
            // to the right of itself, which is exactly what reads as long.
            //
            // ⚠️ THIS REVERSES HIS OWN "one width for every call bubble" FROM 2026-08-12, deliberately
            // and on his newer word. If tidy-and-equal ever matters more than matching them, that is
            // the rule to come back to. The floor and the ceiling keep the old order's spirit: a
            // one-word call cannot draw a stubby bubble, and "Missed video call" cannot run away.
            // ⚠️ NO `maxWidth`, AND THAT IS THE BUG HE CAUGHT ON 571 ("I told you to make it smaller
            // and you made it longer"). A finite `maxWidth` in SwiftUI is GREEDY: it does not cap a
            // hugging view, it fills whatever the parent offers up to the number. So the bubble that
            // was meant to shrink to its text stretched to 260 — forty points WIDER than the fixed
            // 220 it replaced. `fixedSize` is what actually says "take your ideal width", and the
            // floor stays as a floor, which is not greedy.
            //
            // No ceiling is needed: every title is one line and the longest of them
            // ("Missed video call") lands near 208 with the disc and the padding.
            .frame(minWidth: 122, alignment: .leading)   // 122 + 28 padding = 150 at its narrowest
            .padding(.horizontal, 14)
            .frame(height: 60)
            .fixedSize(horizontal: true, vertical: false)
            .background {
                if mine { Rectangle().fill(myBubbleFill) }
                else { ReceivedBubbleSurface(dark: dark, onWallpaper: chatHasWallpaper, blur: wallpaperBlur) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            // The rim, exactly as on every other incoming bubble — see Theme.bubbleRim.
            .overlay {
                if !mine, chatHasWallpaper {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Theme.bubbleRim(dark), lineWidth: Theme.bubbleRimWidth)
                        .allowsHitTesting(false)
                }
            }
            // Tap target is ONLY the bubble — NOT the full-width row. The old .contentShape/
            // .onTapGesture sat on the outer HStack (which includes the empty-side Spacer), so
            // tapping the blank space anywhere on the row placed a call (accidental-call bug).
            .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            // The long press lifts THIS, not the full-width row. Without a published rect the menu
            // falls back to lifting the whole row, which is why the call row's menu never looked
            // like the one every other bubble gets.
            .modifier(CMBubbleRectReporter(id: m.id, radius: 16))
            // CONFIRM before calling back (user spec): a stray tap on a call row must never place a
            // call instantly. Native centered alert → Call / Cancel. A LIVE row (ringing/ongoing)
            // offers no call-back — that call is still happening.
            .onTapGesture { if !ringing, !ongoing { pendingCallBack = video ? .video : .voice } }
            .frame(maxWidth: UIScreen.main.bounds.width * 0.7, alignment: mine ? .trailing : .leading)
            if !mine { Spacer(minLength: 60) }
        }
    }

    // Call-log duration phrasing: "43 sec", "1:31", or "1:31:00".
    private func callLogDuration(_ s: Int) -> String {
        if s < 60 { return "\(s) sec" }
        if s < 3600 { return String(format: "%d:%02d", s / 60, s % 60) }
        return String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
    }

    // "Unread Messages" divider (our design) — a thin accent line + label.
    private var unreadDivider: some View {
        HStack(spacing: 8) {
            Rectangle().fill(Color.fariinAction.opacity(0.3)).frame(height: 1)
            Text("Unread Messages").font(.caption.weight(.semibold))
                .foregroundStyle(Color.fariinAction).fixedSize()
            Rectangle().fill(Color.fariinAction.opacity(0.3)).frame(height: 1)
        }
        .padding(.vertical, 8)
    }

    // Where the chat should land when it opens: the saved in-session spot if that message is still
    // loaded, otherwise the newest. Cold start / first open this session → no saved anchor → newest.
    // ⚠️ THE LANDING IS THE LIST CONTROLLER'S NOW. This answers "the newest"
    // unconditionally: the saved reading position is applied through `initialScrollId` /
    // `initialScrollOffset` in UIKit, where the exact on-screen offset can be honoured. A
    // `ScrollViewProxy.scrollTo` cannot reach the hosted list at all, so every use of this is
    // inert; it stays only because `revealed` is sequenced off it.
    private var openAnchor: (id: String, edge: UnitPoint) { ("BOTTOM", .bottom) }

    // Remember (in RAM) where we're looking so reopening this chat lands here. Only after the open
    // has SETTLED — during the load we're programmatically pinning, and saving then would feed the
    // pin back into itself. Called from row/BOTTOM onAppear only (teardown-safe).
    // Trailing-debounced save (0.5s after the last row appearance): per-appearance saves ran an O(n)
    // scan + a store write on every scroll tick — pure churn during scrolling (anti-the reference app pattern).
    private func schedulePersistScrollPosition() {
        visibleRows.persistWork?.cancel()
        let work = DispatchWorkItem { persistScrollPosition() }
        visibleRows.persistWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    // (The reading position is written by the list controller now, from its own settle points —
    // `onReadingPosition` at the call site above.)
    private func persistScrollPosition() {}

    // Reveal the chat exactly at the open anchor with NO jump. LazyVStack row heights aren't final on
    // the first scrollTo (offscreen rows are unmeasured), so it lands approximately; a second pass on
    // the next runloop — after layout — corrects it. We reveal only after both passes, so a cold/first
    // open lands in its FINAL position instead of scrolling-then-settling visibly (the "jump"). A warm
    // reopen already has measured rows, so pass 2 is just a harmless no-op there.
    private func revealAtOpenAnchor(_ proxy: ScrollViewProxy, settlePasses: Int = 11) {
        let a = openAnchor
        // Re-pin to the anchor while hidden so the LazyVStack finishes building rows / async heights
        // settle, then reveal already-at-rest (no jump). WARM opens (measured rows) settle in 1 pass,
        // so they pass a small settlePasses -> revealed in ~60ms instead of ~280ms (kills the "blink"
        // on cached chats). COLD opens keep the full ~280ms so unmeasured rows don't jump.
        var passes = 0
        func tick() {
            proxy.scrollTo(a.id, anchor: a.edge)
            passes += 1
            if passes < settlePasses {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { tick() }
            } else {
                proxy.scrollTo(a.id, anchor: a.edge)   // final exact pin
                withAnimation(.easeOut(duration: 0.12)) { revealed = true }   // soft fade, not a pop
            }
        }
        DispatchQueue.main.async { tick() }
        enableSlideInAfterReveal()
    }

    // Pin to the newest message across two frames: the first pin lands on the pre-insert layout, the
    // second (next runloop, after the new row is measured) corrects it — so a freshly-arrived bubble
    // can never leave a visible jump. Used for both my sends and received-while-at-bottom.
    private func pinBottomStable(_ proxy: ScrollViewProxy) {
        // Re-pin to the newest message over a few frames — a freshly-inserted bubble (especially a
        // voice/media widget whose height finalizes late) shifts the bottom a runloop or two after
        // insert, so a single pin left a visible jump. Pinning ~5x across ~0.1s absorbs that.
        var passes = 0
        func tick() {
            proxy.scrollTo("BOTTOM", anchor: .bottom)
            passes += 1
            if passes < 5 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { tick() } }
        }
        DispatchQueue.main.async { tick() }
    }

    // Turn on the message-row slide-in transition a beat AFTER the chat has revealed, so the
    // opening batch appears with zero movement and only genuinely-new messages slide in.
    private func enableSlideInAfterReveal() {
        guard !settled else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            settled = true
            // 2026-09-24 fix-all #75: the badge counted only live arrivals, so a chat that opened
            // (or was restored) above the bottom with unread waiting showed a bare arrow. Seed it
            // from the thread's real unread count, like the reference app; reaching the bottom
            // zeroes it through the same isAtBottom path as live arrivals.
            if !isAtBottom, unreadOnOpen > 0 { newWhileAway = max(newWhileAway, unreadOnOpen) }
        }
    }

    /// The server window may never land (offline), and a tapped notification's message may be gone
    /// for good (deleted), so `openAwaitsServer` would hold the divider back for the whole visit.
    /// ~5 s after the open, stop waiting: place the divider from the loaded rows, or none while they
    /// are still behind the chat (`anchorUnread`). Called from the reveal safety-net `.task`.
    private func giveUpServerAwait(_ proxy: ScrollViewProxy) async {
        try? await Task.sleep(nanoseconds: 4_500_000_000)
        guard !Task.isCancelled, openAwaitsServer else { return }
        openAwaitGaveUp = true
        anchorUnread(proxy)
    }

    // Anchor the unread divider above the first unread message and land there on open.
    // Runs once; the last `unreadOnOpen` messages are treated as the unread block.
    private func anchorUnread(_ proxy: ScrollViewProxy) {
        guard !didAnchorUnread, unreadOnOpen > 0, !DemoMode.storeShots else { return }
        // Rows behind the chat would put the divider above messages already read. It waits for the
        // server's window (`.onChange(of: repo.serverWindowSettled)` asks again).
        if openAwaitsServer { dividerWaited = true; return }
        // Gave up waiting (`giveUpServerAwait`) with rows that are still behind the chat: no divider
        // for now. A server window that lands later still places it through the onChange above.
        if openAwaitGaveUp, !repo.serverWindowSettled, rowsBehindChat { return }
        guard let boundary = unreadBoundary() else { return }
        // Just mark WHERE the unread divider goes — do NOT scroll to it. The chat always opens at
        // the BOTTOM (newest), like a standard messenger; the divider is a marker you scroll up to.
        // (Scrolling to the first unread dropped the user into old history / old missed calls.)
        firstUnreadId = boundary.id
        didAnchorUnread = true
    }

    /// The first unread row: the divider sits above it and the first open lands on it.
    /// owner audit 2026-10-06 chat #3: ONE computation for both, so they can never disagree again.
    /// ⛔ THE SAVED ROW IS OLDER THAN THE WARM WINDOW — his report, build 832: scroll up through
    /// older messages, leave, come back, and the chat opens somewhere else every time.
    ///
    /// The repository is freed when the last screen leaves it (`ThreadRepository.close`), so a
    /// reopen starts a fresh one seeded from `ThreadMessageCache`, which keeps the newest 200, plus
    /// the live page of 60. A reader who paged back past that left a row that is not in
    /// `repo.items` on return, and the saved tier of `initialScrollId` rightly refuses a row it
    /// cannot see, so the open fell through to the newest (or to an unread row).
    ///
    /// True when that is the case and nothing outranks the saved tier: the list's first land is then
    /// held (`holdFirstLand`) while the `.task` next to the focus-message one pages the row back in,
    /// and the chat reveals once, already on the saved row at its saved offset. Same tiers as
    /// `initialScrollId`, same unread rule as `initialScrollOffset`, so a focus or unread landing is
    /// never held. A row the paging could not reach leaves this true, which is why the hold is
    /// `&& !savedRowPagingDone` at the call site: the land then goes to the newest, as before.
    private var savedRowNeedsPaging: Bool {
        guard !quiet, !openedOnFocusMessage, openMid == nil, unreadOnOpen == 0, firstUnreadId == nil, !openCacheBehind,
              let saved = ChatScrollStore.shared.position(for: cid) else { return false }
        return !repo.items.contains(where: { $0.rowId == saved.rowId })
    }

    /// ⛔ THE ROWS ON SCREEN ARE OLDER THAN THE CHAT (owner 2026-11-07). The rows come from
    /// `ThreadMessageCache` first; the unread counter comes from the conversation, which already
    /// counts what arrived while the chat was closed. Until the server's window lands, an unread
    /// landing or divider worked out from those rows names a message already read. True while:
    ///   · a tapped notification's message is not in the rows yet, or
    ///   · with unread waiting, the newest row is older than the conversation's last change, or one
    ///     of the last `unreadOnOpen` rows is mine (an unread block is only other people's messages).
    /// False once the server's window is in, for a preview, and for a channel follower (whose count
    /// is the post sequence, not a block at the end of these rows).
    private var openAwaitsServer: Bool {
        guard !quiet, !repo.serverWindowSettled, !openAwaitGaveUp else { return false }
        if let mid = openMid, !repo.items.contains(where: { $0.id == mid }) { return true }
        return rowsBehindChat
    }

    /// ⛔ THE CACHED ROWS ARE OLDER THAN THE CHAT, unread or not, on every open path (owner
    /// 2026-11-07: opened from the chat list, the message from a quarter of an hour ago was missing
    /// and popped in a moment later). `ChatHistoryPreloader` keeps the cache current before the tap;
    /// this is the net for what it has not reached (a channel, a chat below the top 20, a tap inside
    /// the debounce). While true and the server's window is out, the first land is held up to 1.5 s
    /// (`behindHoldSpent`), then goes to the newest; the window then glides in below. False with no
    /// cached rows at all (a cold open has its own reveal) and once the server's window is in.
    private var openCacheBehind: Bool {
        guard !quiet, !repo.serverWindowSettled, focusMessageId == nil, !openedOnFocusMessage,
              let conv = cachedConv, let newest = repo.items.map(\.createdAt).max() else { return false }
        // ⛔ NOT FOR A CHANNEL I ONLY FOLLOW (owner 2026-11-08: a followed channel opened on an empty
        // wallpaper for 1.2 s, its cached posts then popped in). A channel's `updatedAt` moves on
        // writes a follower never sees as a row: its notices are hidden from followers
        // (`hidesChannelNotices`) and settings writes carry no message. `ChatHistoryPreloader` never
        // warms a channel, so `knownCurrent` never answers for one either, and every such open was
        // held here until the server's window settled. A new post glides in after the land instead.
        // ⛔ AND NOT FOR A CHANNEL I RUN EITHER (owner 2026-11-08, second video: his own channel VE3
        // opened empty for half a second). The same false alarm: a settings change ("turned off
        // Restricted"), an edit or a deleted post moves `updatedAt` with no new row, and the
        // preloader skips every channel, so nothing ever cleared it. A real new post glides in.
        if conv.isChannel { return false }
        // 2s of slack: `updatedAt` is the server's clock, a pending row's `createdAt` the phone's.
        guard conv.displayUpdatedAt(me) > newest.timeIntervalSince1970 * 1000 + 2000 else { return false }
        // A background warm-up already found nothing newer for this `updatedAt` (a settings write):
        // no hold, the saved position stands.
        return !ChatHistoryPreloader.shared.knownCurrent(conv, me: me)
    }

    /// ⛔ THE BEHIND-CACHE HOLD IS ONLY FOR UNREAD (owner 2026-11-11: "when I open user chats,
    /// messages are appearing late"). His chat with kream opened on the bare wallpaper for about
    /// 1.7 s every time (LAND# held=true id=nil, REVEALWAIT# hold=true): its `updatedAt` stood
    /// 16 minutes past its newest message, moved by a write that carries no row, so
    /// `openCacheBehind` was true and the land waited the whole 1.5 s with 60 cached rows hidden.
    /// The reference app never hides rows it already has. With nothing unread, whatever is newer
    /// is mine from another device or no row at all: land on the cache now (at the newest, as
    /// `openCacheBehind` still decides) and let the window glide in. With unread waiting, the
    /// hold stays, so a new message is not drawn a beat late (owner 2026-11-07).
    private var behindHoldsLand: Bool {
        guard openCacheBehind else { return false }
        return max(unreadOnOpen, cachedConv?.unread(me) ?? 0) > 0
    }

    /// The second half of `openAwaitsServer`: with unread waiting, the cached rows are older than
    /// the conversation (or the unread block holds one of mine). Read on its own after the wait gave up.
    private var rowsBehindChat: Bool {
        guard unreadOnOpen > 0, let conv = cachedConv, !conv.isFollower(me) else { return false }
        // Any row, notices included: a group change writes `updatedAt` and its notice together.
        guard let newest = repo.items.map(\.createdAt).max() else { return false }
        // 2s of slack: `updatedAt` is the server's clock, a pending row's `createdAt` the phone's.
        if conv.updatedAtMillis > newest.timeIntervalSince1970 * 1000 + 2000 { return true }
        let msgs = repo.items.filter { !$0.isSystem && $0.pinNotice == nil }
        return msgs.suffix(unreadOnOpen).contains { $0.authorId == me }
    }

    private func unreadBoundary() -> Message? {
        guard unreadOnOpen > 0 else { return nil }
        // ⛔ THE ROWS THE LIST ACTUALLY RENDERS, not `repo.messages`.
        //
        // `messages` is the sorted server window; the delete-for-me filter, the block filter and the
        // expiry filter all run LATER, on the way to `items`. So the anchor could name a row that
        // never renders — and `didAnchorUnread` below then guarantees it is never recomputed, so
        // there was no divider at all and the jump arrow's first branch failed too. Delete one of
        // four unread messages for yourself and the whole marker silently disappeared.
        //
        // Those same three filters are also why the INDEX was drifting: `unreadOnOpen` is a
        // server-side counter, and every filtered-out message shrank the local list without
        // decrementing it, sliding the divider one row up per dropped message until it sat above
        // things already read. Counting in the same list the divider is placed in removes both
        // faults at once, because the two numbers finally describe the same thing.
        //
        // (The landing in `nativeList` (`initialScrollId`) asks this same function now; it used to
        // count in `repo.messages`, and the two sites disagreed about the same question.)
        let msgs = repo.items.filter { !$0.isSystem && $0.pinNotice == nil }
        guard !msgs.isEmpty else { return nil }
        // More unread than the loaded window (40 a page) → the real boundary is further up than
        // anything we hold, and `max(0, …)` used to clamp to the OLDEST LOADED row and label it the
        // start of unread, which is a claim about a message that isn't the boundary at all (audit).
        // Say nothing rather than mark the wrong message; the divider appears once enough is paged in.
        guard unreadOnOpen <= msgs.count else { return nil }
        let idx = msgs.count - unreadOnOpen
        guard idx < msgs.count else { return nil }
        return msgs[idx]
    }

    /// owner audit 2026-10-06 chat #13: how many controllers are presented on top of each window's
    /// root, deepest window wins (a sheet, a cover, an alert). One being dismissed no longer counts.
    private static func presentationDepth() -> Int {
        var deepest = 0
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                var depth = 0
                var top = window.rootViewController
                while let next = top?.presentedViewController, !next.isBeingDismissed {
                    depth += 1
                    top = next
                }
                deepest = max(deepest, depth)
            }
        }
        return deepest
    }

    /// owner audit 2026-10-06 chat #13: something was presented over the chat after it appeared, so
    /// the newest rows are not what the reader is looking at. Sheets fire no onDisappear, which is
    /// why the receipt paths could not tell before.
    private var chatCovered: Bool { Self.presentationDepth() > baseCoverDepth }

    /// owner audit 2026-10-06 chat #13: an arrival at the bottom while covered still owes its receipt
    /// once the cover closes. Checked twice a second, only while one is owed and this chat is still
    /// the active one; leaving the chat drops it (the next open stamps on its own landing).
    private func armCoveredRead() {
        guard !coveredReadPending else { return }
        coveredReadPending = true
        Task { @MainActor in
            while true {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard coveredReadPending, AppRouter.shared.activeChatId == cid else {
                    coveredReadPending = false
                    return
                }
                if chatCovered { continue }
                coveredReadPending = false
                guard isAtBottom, !repo.iBlocked,
                      UIApplication.shared.applicationState == .active else { return }
                ChatService.markReadThrottled(cid)
                Task { await ChatService.resetUnread(cid) }
                return
            }
        }
    }

    private func react(_ m: Message, _ emoji: String) {
        // 2026-09-24 feature-audit: the live row and the same `canReact` as the quick bar. The picker
        // held the snapshot from when it opened and checked only "still sending", so a delete that
        // landed while it was up wrote onto the tombstone.
        let live = repo.items.first(where: { $0.id == m.id }) ?? m
        guard canReact(live) else { return }
        // Same emoji with or without the U+FE0F presentation mark (an older ❤ against the bar's ❤️)
        // is the same reaction, so the tap takes it back instead of re-sending it.
        let new = Self.sameEmoji(myReaction(live), emoji) ? nil : emoji
        sendReaction(messageId: live.id, emoji: new, toAuthor: live.authorId)
    }

    /// Every reaction write in this screen goes through here (2026-09-24 audit): a refused one
    /// (message deleted meanwhile, server said no) used to vanish with nothing said. Same brief toast
    /// the forward and jump paths use.
    private func sendReaction(messageId: String, emoji: String?, toAuthor: String) {
        MessageRowCell.ReactDiag.tap(messageId, "chat \(emoji == nil ? "off" : "on")")
        if emoji != nil { ReactionFlight.markLocal() }   // the landing animation is for picks made here
        if conversation?.isChannel == true { sendChannelReaction(messageId, emoji); return }
        RxTrace.begin("sendReaction \(emoji ?? "remove")")   // TEMPORARY, see RxTrace
        // 2026-09-24 feature-audit: every pick feeds the quick bar's recents (bar, picker and
        // double-tap alike); only the full picker used to record one.
        if let e = emoji { ReactionRecents.add(e) }
        let members = isGroup ? groupMembers : nil
        // What the reaction is on, in the words a reply quote uses ("🎤 Voice message", the text).
        let targetMessage = repo.items.first(where: { $0.id == messageId })
        let target = targetMessage.map { quoteSafeLabel(replyQuoteText($0)) }
        // ⛔ AND ITS PICTURES — owner, 2026-10-03: the chat list said 'reacted ❤️ to "📷 Photos"'
        // with an icon; he wants the real picture, an album as up to three overlapping. The same
        // url + key pair the list already uses for a photo message's own thumbnail. Never for a
        // one-time photo, whose picture must not be copied anywhere.
        let thumbs: [(url: String, enc: EncMeta?)] = {
            guard let m = targetMessage, !m.viewOnce else { return [] }
            if m.isAlbum {
                return m.album.prefix(3).compactMap { item -> (url: String, enc: EncMeta?)? in
                    let url = item.imageUrl
                    return url.isEmpty ? nil : (url: url, enc: Optional(item.enc))
                }
            }
            if m.isImage, let url = m.imageUrl, !url.isEmpty { return [(url: url, enc: m.enc)] }
            if m.isVideo, let url = m.thumbUrl, !url.isEmpty { return [(url: url, enc: m.thumbEnc)] }
            return []
        }()
        // On screen now, on any message (old ones are outside the live listener), and undone below if
        // the server refuses (owner, 2026-10-06: reactions on old messages looked dead).
        let previous = repo.setMyReactionLocally(messageId, uid: me, emoji: emoji)
        Task {
            let ok = await ChatService.setReaction(cid: cid, messageId: messageId, emoji: emoji,
                                                   toAuthor: toAuthor, group: members,
                                                   targetText: target, targetImages: thumbs)
            if !ok {
                DiagLog.add("REACT# write refused cid=\(cid) remove=\(emoji == nil)")
                await MainActor.run {
                    repo.revertMyReaction(messageId, uid: me, to: previous)
                    showJumpToast("Couldn't update the reaction. Check your connection and try again.")
                }
            }
        }
    }


    // Page in older history and keep the user's position (anchor the current top
    // message to the top after the older page prepends, so the list doesn't jump).
    private func loadOlderWithAnchor(_ proxy: ScrollViewProxy) {
        // Never paginate while the open is still settling: on a short history the top sentinel
        // is visible immediately, and the prepend + anchor-scroll fought the bottom pinning -
        // the conversation visibly jumped up and down right after opening (user report).
        guard settled else { return }
        guard repo.canLoadOlder, !repo.loadingOlder else { return }
        let anchor = repo.items.first?.id
        let pinnedAtBottom = isAtBottom
        repo.loadOlder {
            // Pinned at the bottom, a top-prepend doesn't move what you see — the anchor
            // scroll was the thing CAUSING the lurch ~1s after opening (user video). Only
            // preserve position when the user is actually reading history.
            guard let anchor, !pinnedAtBottom else { return }
            DispatchQueue.main.async { proxy.scrollTo(anchor, anchor: .top) }
        }
    }

    // Scroll to a message (e.g. the original of a tapped reply) and flash it briefly.
    private func jump(to id: String, _ proxy: ScrollViewProxy) {
        flashAndScroll(id)   // the UIKit list scrolls via the collection view (nativeScrollTarget)
    }

    // Tapped a "Status" reply quote → open that status if it's still live, else say it's gone.
    // The repo only holds unexpired stories, so "found" == still viewable.
    private func openStory(_ storyId: String, _ authorId: String, anchorId: String = "") {
        let repo = StoriesRepository.shared
        let active = (repo.others + [repo.mine].compactMap { $0 })
            .first { $0.authorUid == authorId && $0.stories.contains { $0.id == storyId } }
        guard var group = active else { statusUnavailable = true; return }
        // OPEN THE STORY THAT WAS ACTUALLY REPLIED TO (audit). The viewer positions each author's
        // bucket at its first UNSEEN item, so with several active stories a reply quote opened a
        // different one — losing the very context ("what did I reply to?") the tap is asking for.
        // The quote is a deep link to ONE item, so hand the viewer exactly that item.
        if let one = group.stories.first(where: { $0.id == storyId }) {
            group.stories = [one]
        }
        // The quote thumbnail is the flight's source. `deliveredToMe: true` — a reply quote only
        // exists because this story was sent to me and I answered it, which is a stronger proof of
        // audience than the chat list.
        StoryDoor.open(group, from: anchorId, deliveredToMe: true)
    }

    private func sendPicked(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        defer { photoItem = nil }
        if let data = try? await item.loadTransferable(type: Data.self) {
            await sendPhoto(data)
        }
    }

    // Multi-select (attachment-approval flow): one photo → the full editor; 2+ photos → the
    // approval screen (swipeable zoomable pages, ordered thumb rail, ONE caption, send in order).
    // Videos go straight into the send pipeline (separate transcode path), same as before.
    private func sendPickedMulti(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        let picked = items
        await MainActor.run { photoItems = [] }
        if picked.count == 1, !isVideoItem(picked[0]),
           let data = try? await picked[0].loadTransferable(type: Data.self),
           let ui = UIImage(data: data) {
            await MainActor.run { editImage = EditImageWrap(image: ui) }
            return
        }
        // Load every picked item IN ORDER (selection order = send order) into the unified
        // media list: a lone photo/video keeps its dedicated editor; anything else (multiple photos,
        // multiple videos, or a MIX) opens the mixed approval pager — swipe all, edit each, one caption.
        var items: [ApprovalMedia] = []
        // Videos the picker could not hand over. Copying a large clip out of the library needs its
        // full size free on disk, and on a nearly full phone that copy throws; the `try?` below used
        // to drop the clip without a word, so the picker closed and nothing happened, or the photos
        // went and the video silently did not.
        var droppedVideos = 0
        for item in picked {
            if isVideoItem(item) {
                guard let movie = try? await item.loadTransferable(type: PickedMovie.self) else {
                    droppedVideos += 1
                    continue
                }
                let asset = AVURLAsset(url: movie.url)
                let dur = (try? await asset.load(.duration).seconds) ?? 0
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: 320, height: 320)
                let thumb = (try? await gen.image(at: .zero).image).map { UIImage(cgImage: $0) }
                items.append(.video(UUID().uuidString, movie.url, thumb, dur))
            } else if let data = try? await item.loadTransferable(type: Data.self),
                      let ui = UIImage(data: data) {
                items.append(.image(UUID().uuidString, ui))
            }
        }
        // 2026-09-24 fix-all #149: said in the partial case too. The alert and the approval sheet
        // presented in the same pass would drop one of them, so the alert goes first and the
        // approval screen for what did attach opens when it is dismissed (`afterSendError`).
        let what = droppedVideos == 1 ? "the video" : "\(droppedVideos) videos"
        if droppedVideos > 0, items.isEmpty {
            await MainActor.run {
                sendError = "Couldn't attach \(what). Your phone may be low on storage."
            }
        }
        guard !items.isEmpty else { return }
        let ready = items
        if droppedVideos > 0 {
            await MainActor.run {
                afterSendError = { presentApproval(ready) }
                sendError = "Couldn't attach \(what). Your phone may be low on storage."
            }
            return
        }
        await MainActor.run { presentApproval(ready) }
    }

    /// The approval step for picked media (split out 2026-09-24 fix-all #149 so it can wait for the
    /// dropped-video alert).
    private func presentApproval(_ items: [ApprovalMedia]) {
        if items.count == 1, case .image(_, let ui) = items[0] {
            editImage = EditImageWrap(image: ui)
        } else if items.count == 1, case .video(_, let url, _, _) = items[0] {
            videoToApprove = VideoWrap(url: url)
        } else if let clips = ThreadView.videoClips(from: items) {
            multiVideoApprove = MultiVideoWrap(clips: clips)   // all videos → single-editor page + rail
        } else {
            mediaToApprove = MediaWrap(items: items)
        }
    }

    private func isVideoItem(_ item: PhotosPickerItem) -> Bool {
        item.supportedContentTypes.contains { $0.conforms(to: .movie) }
    }

    // Transcode → optimistic thumbnail bubble → E2EE upload (ChatService.sendVideo keeps
    // the sender's copy on-device; the recipient's player deletes the server object).
    private func sendVideo(from url: URL, caption: String = "", hd: Bool = false) async {
        // Demo: as sendPhoto — no local representation for media, so no-op (audit). Still clean up
        // the picked/recorded clip, which every other exit from this function also does.
        if DemoMode.isDemoConversation(cid) {
            try? FileManager.default.removeItem(at: url)
            return
        }
        await takeAttachDraft(caption: caption)
        let quote = await takeQuoteForMedia()
        // THE BUBBLE COMES FIRST, BEFORE THE TRANSCODE. It used to come after: this function awaited
        // `VideoTranscoder.prepare` and only then had a thumbnail to draw with, so tapping send on a
        // video did nothing visible for as long as the compression took — the owner timed it at 3.88
        // seconds on an eighteen second clip and it reads as the app ignoring the tap.
        //
        // A poster is one decoded frame, tens of milliseconds. Everything expensive now happens with
        // the bubble already on screen and its ring already turning, which is what every other send
        // path in this file does and the video path never did.
        guard let poster = await VideoTranscoder.poster(url) else {
            try? FileManager.default.removeItem(at: url)
            await MainActor.run { sendError = "Couldn't process this video. Try a shorter clip or a different video." }
            return
        }
        let clientId = UUID().uuidString
        await MainActor.run {
            var pending = Message(localVideoThumb: poster.jpeg, duration: poster.duration,
                                  width: poster.width, height: poster.height,
                                  authorId: me, clientId: clientId, sendState: .sending)
            pending.text = caption
            pending.quoteId = quote
            repo.addPending(pending)
        }

        // ⛔ AND THE OTHER PERSON'S BUBBLE COMES NEXT, STILL BEFORE THE TRANSCODE (owner, 2026-08-25).
        //
        // The note above fixed this for the SENDER only. Their bubble appeared instantly while the
        // recipient had nothing at all for the whole compression — the message could not be written
        // until `ChatService.sendVideo` was called, and that cannot be called until there is a clip.
        // Which means the person being sent a video saw nothing for the 3.88 seconds he timed, and
        // then nothing more until the upload finished on top of that.
        //
        // Everything their bubble needs is in `poster`: the frame, the duration, the real pixel size.
        // So the message goes now and the clip is attached at the bottom of this function. If
        // anything below fails, the announced message MUST be cancelled or they are left with a
        // bubble that spins for ever — hence the `cancelAnnounced` on every exit path from here on.
        // Declared without a value and assigned in the `do`: the `catch` returns, so by the line
        // after it this is definitely a real id and never an optional to unwrap.
        //
        // Registered like sendOneAlbum, so Cancel Sending can actually reach in and stop the upload
        // below instead of letting it run to completion in the background (audit): before this,
        // `MediaSend.cancel` had no task to cancel for a single photo or video.
        await runRegisteredSend(clientId) {
        let announcedId: String
        do {
            announcedId = try await ChatService.announceVideo(
                cid: cid, poster: poster.jpeg, duration: poster.duration,
                width: poster.width, height: poster.height, caption: caption,
                clientId: clientId, group: isGroup ? groupMembers : nil, quote: quote)
        } catch {
            // The announcement itself failing is a dead send: nothing was written, so there is
            // nothing to clean up, and the transcode below would only be wasted work.
            debugLog("announceVideo failed:", error)
            try? FileManager.default.removeItem(at: url)
            let cancelled = await MediaSend.shared.wasCancelled(clientId)
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                if !cancelled { sendError = "Couldn't send the video. \(error.localizedDescription)" }
            }
            return
        }

        // Per-send HD button OR the global Sent Media Quality "High" → 1080p.
        //
        // AND IF THAT COMES OUT TOO BIG, GO AGAIN AT STANDARD RATHER THAN REFUSING TO SEND.
        //
        // Our "compression" can make a file BIGGER than the one it started with. A modern iPhone
        // records HEVC; the export writes H.264, which is roughly half as efficient. So at 1080p the
        // output can exceed the input — the owner's 18 second clip was a 23.7 MB HEVC source at 60fps
        // and came back over the 25 MB storage limit, which refused it with a message about
        // "permission" that named neither size nor quality.
        //
        // Telling somebody their video is too large when we could simply have sent it smaller is a
        // bad answer. Standard is 540p, which for the same clip is a few megabytes.
        let wantHD = hd || ChatService.highQualitySends
        // The ring fills from the first second (owner 2026-11-12): compressing is its first 30%,
        // the upload the rest (`UploadProgress.stage`).
        await MainActor.run { UploadProgress.shared.stage(clientId, from: 0, span: 0.3) }
        let compressing: @Sendable (Double) -> Void = { f in
            Task { @MainActor in UploadProgress.shared.report(clientId, f) }
        }
        // VIDEO TIMINGS (owner 2026-11-12, "why is the reference app faster"): how long the compress and the
        // upload each take, as info telemetry, so the slow step is measured instead of guessed.
        let compressStart = Date()
        var exported = await VideoTranscoder.prepare(url, hd: wantHD, progress: compressing)
        if wantHD, let big = exported, big.data.count > Limits.videoMessageBytes {
            debugLog("sendVideo: HD export was \(big.data.count / 1_048_576)MB, over the limit — retrying at standard")
            exported = await VideoTranscoder.prepare(url, hd: false, progress: compressing)
        }
        // ⛔ NO SECOND ENCODE (owner 2026-11-13): a long clip is sent as the export made it, up to
        // Limits.videoMessageBytes (100 MB). His 10 minute clip (68.2 MB) failed at the old 64 MB cap.
        await MainActor.run { UploadProgress.shared.stage(clientId, from: 0.3, span: 0.7) }
        if let exported {
            Telemetry.event(.info, component: "media", code: "video_compress",
                            detail: ["ms": String(Int(Date().timeIntervalSince(compressStart) * 1000)),
                                     "mb": String(format: "%.1f", Double(exported.data.count) / 1_048_576),
                                     "count": String(Int(exported.duration)),
                                     "kind": wantHD ? "hd" : "sd"])
        }
        guard let prepared = exported else {
            try? FileManager.default.removeItem(at: url)
            await ChatService.cancelAnnounced(cid: cid, messageId: announcedId)
            // The bubble is already on screen, so a failure has to be shown ON it. Before this the
            // function could return with only an alert, which would have been correct when nothing
            // had been drawn yet and is not correct now.
            let cancelled = await MediaSend.shared.wasCancelled(clientId)
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                if !cancelled { sendError = "Couldn't process this video. Try a shorter clip or a different video." }
            }
            return
        }
        try? FileManager.default.removeItem(at: url)
        guard prepared.data.count <= Limits.videoMessageBytes else {
            await ChatService.cancelAnnounced(cid: cid, messageId: announcedId)
            let cancelled = await MediaSend.shared.wasCancelled(clientId)
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                // Says the actual size it reached, because "too long" was misleading: the owner's
                // clip was 18 seconds. Length is not what fails, weight is, and a 60fps 1080p clip
                // is heavy at any length. By the time this shows, the standard-quality retry above
                // has already been tried, so there is genuinely nothing smaller left to offer.
                if !cancelled {
                    sendError = "This video is \(prepared.data.count / 1_048_576) MB, and the most that can be sent is \(Limits.videoMessageBytes / 1_048_576) MB. Try a shorter clip."
                }
            }
            return
        }
        // Persist the transcoded bytes to tmp keyed by clientId so a FAILED send can retry the REAL
        // video (the old retry path only had the thumbnail and re-sent it as a photo — data loss).
        let retryURL = FileManager.default.temporaryDirectory.appendingPathComponent("pending-video-\(clientId).mp4")
        try? prepared.data.write(to: retryURL)
        await MainActor.run { repo.attachRetryPayload(clientId: clientId, path: retryURL.path) }
        do {
            // Phase two. The bubble, its poster and its inline thumbnail have been on the other
            // person's screen since before the compression started.
            let uploadStart = Date()
            try await ChatService.attachVideo(cid: cid, messageId: announcedId, video: prepared.data,
                                              clientId: clientId, group: isGroup ? groupMembers : nil)
            Telemetry.event(.info, component: "media", code: "video_upload",
                            detail: ["ms": String(Int(Date().timeIntervalSince(uploadStart) * 1000)),
                                     "mb": String(format: "%.1f", Double(prepared.data.count) / 1_048_576)])
            try? FileManager.default.removeItem(at: retryURL)   // delivered → retry payload no longer needed
        } catch {
            await ChatService.cancelAnnounced(cid: cid, messageId: announcedId)
            // SAY WHY. This used to swallow the error and leave the bubble reading "Not delivered"
            // with no reason anywhere — which is a dead end for the person sending (they cannot tell
            // whether to retry, wait for signal, or give up) and a dead end for anyone trying to fix
            // it, since the one fact that would identify the cause was thrown away at the moment it
            // was known. An 18s clip failing while a 7s clip in the same chat minutes later
            // succeeded is exactly the case this silence made impossible to diagnose.
            //
            // A CANCEL lands here too (aborting the upload throws), and is not a real failure: the
            // bubble is already gone (Cancel Sending removed it), so say nothing.
            let cancelled = await MediaSend.shared.wasCancelled(clientId)
            if !cancelled { debugLog("sendVideo failed:", error) }
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                if !cancelled { sendError = "Couldn't send the video. \(error.localizedDescription)" }
            }
        }
        }
    }

    // When I've blocked this contact, the composer is replaced by an unblock bar —
    // you genuinely can't send while blocked (real enforcement, not cosmetic).
    // Top search bar: rounded field with inline clear + a circular X to close search.
    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 16)).foregroundStyle(.secondary)
                // perf audit T4: the field owns its text; the chat gets the term after a pause.
                InChatSearchField(focus: $searchFocused,
                                  onTerm: { t in
                                      guard t != searchTerm else { return }
                                      searchTerm = t
                                      updateSearchMatches()
                                  },
                                  // The blue Search key was decorative: the label was set and nothing handled
                                  // the submit, so it neither stepped through results nor dropped the keyboard
                                  // — which is the one gesture that lets you see the conversation behind them.
                                  onSubmit: {
                                      searchFocused = false
                                      // A term handed over just now (Search pressed inside the
                                      // 250 ms pause) is still being matched, and its answer jumps
                                      // to the match itself; stepping now would move on the OLD
                                      // matches (2026-11-11).
                                      if searchRun.pendingNavigate { return }
                                      if !searchMatches.isEmpty { stepSearch(1) }
                                  })
        // ⛔ AND WHENEVER THE CONVERSATION ITSELF CHANGES. Matches used to recompute on keystroke and
        // on nothing else, so a message that arrived, was edited, was deleted for everyone or expired
        // while search was open left the results untouched: the pill still said "3 of 7", and
        // stepping onto a message that no longer exists silently did nothing, which reads as the
        // arrow being broken. Theirs re-runs the search against the database on every update pass.
        .onChange(of: repo.itemsVersion) { _, _ in
            guard searchActive else { return }
            updateSearchMatches(force: true, navigate: false)   // owner audit 2026-10-06 chat #4
        }
            }
            .padding(.horizontal, 12).frame(height: 44)   // substantial native search field (matches the X)
            .liquidGlass(Capsule(), interactive: false)
            Button { closeSearch() } label: {
                Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.primary)
                    .frame(width: 44, height: 44).liquidGlass(Circle(), interactive: true)   // 44pt Apple tap target
                    // Whole circle is the tap target — without a contentShape only the thin ✕ glyph
                    // hit-tested, so taps on the glass circle fell through ("X not working").
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close search")   // audit: an icon-only button had nothing for VoiceOver
        }
        .padding(.horizontal, 12).padding(.top, 6).padding(.bottom, 8)
    }

    // Bottom bar shown during search (replaces the composer, sits above the keyboard).
    //
    // ⛔ THE REFERENCE'S PANEL (owner 2026-10-14: "add Show as List, copy it"), from its
    // `ChatTagSearchInputPanelNode`: 40pt high; on the left a glass pill with the count in 15pt
    // secondary ("3 of 12", counted from the NEWEST match as 1; "12 messages" in list mode, where
    // tapping it goes back to the chat; "No results"); on the right a glass pill with "Show as List"
    // or "Show as Chat" in 15pt, shown only when there are results. The up/down arrows are not in the
    // panel: they float where the jump-to-bottom arrow sits (see the bottom-trailing overlay).
    private var searchNavBar: some View {
        HStack(spacing: 12) {
            // NOTHING IS SHOWN FOR A QUERY THAT WAS NEVER RUN. Matches are only computed at two
            // characters and up; one letter must not produce a confident "No results".
            if !searchMatches.isEmpty || searchTermIsSearchable {
                Button { if searchAsList { setSearchAsList(false) } } label: {
                    Text(searchCountText)
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                        .padding(.horizontal, 16).frame(height: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(searchAsList)
                .liquidGlass(Capsule(), interactive: false)
            }
            Spacer()
            if !searchMatches.isEmpty {
                Button { setSearchAsList(!searchAsList) } label: {
                    Text(searchAsList ? "Show as Chat" : "Show as List")
                        .font(.system(size: 15)).foregroundStyle(.primary)
                        .padding(.horizontal, 16).frame(height: 40)
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .liquidGlass(Capsule(), interactive: true)
            }
        }
        // ⛔ SYSTEM-POSITIONED UI, LIKE THE COMPOSER (owner 2026-11-08: the pills sat on a flat
        // 16/6 and looked off against the screen's rounded corners). The bar stands in the
        // composer's slot, so it takes the composer's device-derived sides and bottom.
        .modifier(KeyboardUpChrome(keyboard: keyboard))   // perf audit T8
    }

    /// ⛔ THE KEYS GO DOWN WHEN MEDIA OPENS — owner, build 1150: keyboard up, tap a photo, and the
    /// viewer opened UNDER the keyboard (the keyboard has its own window above the app's, so it is
    /// drawn over the flight copy and the cover alike). Nothing resigned the field, so the keys only
    /// left a second later and the viewer's bottom bar re-laid down with them. As the reference app
    /// does: end editing at the tap, while the media flies. Called AFTER `flyOrPresent`, so the
    /// bubble's rect is read before the list moves for the keyboard close. One run-loop turn later,
    /// never inside the cell's tap handler (see `openGroupLink`: resigning there ran the stack out).
    private func lowerKeysForMedia() {
        DispatchQueue.main.async { [self] in
            if inputFocused { inputFocused = false }
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        }
    }

    /// ⛔ A GROUP'S OR CHANNEL'S PHOTOS SWIPE (owner 2026-11-08: "if user open one photo, swipe
    /// shows the other photo, swipe again the next, until all the photos in the group or channel are
    /// done"). Reverses the 2026-07-29 "a single photo opens alone" for groups and channels only: a
    /// photo there opens in a pager over every photo the chat has loaded, oldest to newest, album
    /// photos in their place. A 1:1 chat keeps the single photo. View-once, GIFs, unsent and
    /// deleted messages are never in the pager.
    private func openChatPhoto(_ m: Message) {
        if !m.viewOnce, let conv = conversation, conv.isGroup || conv.isChannel {
            let gallery = chatPhotoGallery()
            if gallery.count > 1, gallery.contains(where: { $0.id == m.id }) {
                MediaPresentGate.present { albumViewer = AlbumViewerWrap(gallery: gallery, startId: m.id) }
                return
            }
        }
        MediaPresentGate.present { viewerImage = m }
    }

    /// Every delivered photo in the loaded chat, oldest first. An album's photos become the same
    /// synthetic messages its own pager uses ("<id>-<index>"), so their tiles' rects still match.
    private func chatPhotoGallery() -> [Message] {
        var items = repo.items
        if let f = items.first, let l = items.last, f.createdAt > l.createdAt { items.reverse() }
        var out: [Message] = []
        for m in items where !m.deleted && !m.viewOnce && m.sendState == nil {
            if !m.album.isEmpty {
                for (idx, im) in m.album.enumerated() where !im.isVideo {
                    let data: [String: Any] = ["type": "image", "imageUrl": im.imageUrl, "enc": im.enc.asDict,
                                               "authorId": m.authorId, "width": im.width, "height": im.height]
                    out.append(Message(id: "\(m.id)-\(idx)", data: data, cid: cid, crypto: Crypto.shared))
                }
            } else if m.isImage, !m.isGif {
                out.append(m)
            }
        }
        return out
    }

    private var searchCountText: String {
        if searchMatches.isEmpty { return "No results" }
        let n = searchMatches.count
        if searchAsList { return n == 1 ? "1 message" : "\(n) messages" }
        return "\(n - searchIndex) of \(n)"
    }

    private func setSearchAsList(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) { searchAsList = on }
    }

    /// The up/down arrows during search, stacked where the jump-to-bottom arrow sits. Up is the older match.
    @ViewBuilder private var searchArrows: some View {
        if searchActive && !searchAsList && !searchMatches.isEmpty {
            VStack(spacing: 10) {
                searchArrow("chevron.up", enabled: searchIndex > 0) { stepSearch(-1) }
                searchArrow("chevron.down", enabled: searchIndex < searchMatches.count - 1) { stepSearch(1) }
            }
            // The jump arrow's own edge gap (owner 2026-10-15: the search arrows touched the edge;
            // they replace the jump arrow but never took its trailing padding).
            .padding(.trailing, composerSide)
            .animation(keyboard.systemAnimation, value: composerSide)
        }
    }

    private func searchArrow(_ symbol: String, enabled: Bool, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .bold))
                .foregroundStyle(dark ? .white : .black)
                .opacity(enabled ? 1 : 0.35)
                .frame(width: 40, height: 40)
                .liquidGlass(Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }

    /// The list rows, newest first, in the chat list's shape.
    private var searchListRows: [InChatSearchRow] {
        let byId = Dictionary(repo.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let myPhoto = ProfileStore.shared.me?.photoUrl
        return searchMatches.reversed().map { m in
            let mine = m.authorId == me
            let live = byId[m.id]
            let photo = conversation?.photos[m.authorId] ?? (mine ? myPhoto : (isGroup ? nil : photoUrl))
            let media = live.flatMap { ($0.type == "image" || $0.type == "video") && !$0.viewOnce ? $0.previewImage : nil }
            // ⛔ A CHANNEL'S POSTS ARE THE CHANNEL'S (owner 2026-10-30): the list showed the admin who
            // posted, name and face. The channel's name and photo, in its shape, and no read ticks.
            if let c = conversation, c.isChannel {
                return InChatSearchRow(id: m.id, name: c.title, photoUrl: c.avatarUrl, date: m.date,
                                       text: m.text, outgoing: false, read: false, thumb: media, squircle: true)
            }
            return InChatSearchRow(id: m.id, name: personName(m.authorId), photoUrl: photo, date: m.date,
                                   text: m.text, outgoing: mine,
                                   read: mine && m.date.timeIntervalSince1970 * 1000 <= repo.otherLastReadMillis,
                                   thumb: media)
        }
    }

    /// A row tapped: that message becomes the current match, the chat comes back and jumps to it.
    private func openSearchResult(_ id: String) {
        if let i = searchMatches.firstIndex(where: { $0.id == id }) { searchIndex = i }
        setSearchAsList(false)
        searchFocused = false
        goToCurrentMatch()
    }

    // Bottom action bar during selection (reference design): Delete (glass circle, leading), "N Selected"
    // (glass pill, centre), Forward (glass circle, trailing) — all real Liquid Glass, icons only.
    private var selectionActionBar: some View {
        // ⛔ THE COUNT COMES FROM THE SAME PLACE THE BUTTONS DO. It used to be the raw id set while
        // the enable gates and the actions all resolved against the live list, and nothing pruned
        // the set when a selected message was deleted remotely, hidden, or expired. Tick three, let
        // the sender delete one, and the pill still said "3 Selected", the confirm still said
        // "Delete 3 messages?", and two were acted on.
        //
        // Theirs cannot drift this way: every consumer — the count, the delete gate, the forward
        // gate and the forward payload — reads one selection map, and removal is an explicit
        // operation on it. `liveSelection` is our version of asking that one source.
        SelectionToolbar(count: liveSelection.count,
                         deleteEnabled: selectionCanBeDeleted,
                         forwardEnabled: selectionIsForwardable,
                         showsDelete: selectionShowsDelete,
                         // owner 2026-10-18: other members' messages, as a group admin → the sheet.
                         onDelete: {
                             let picked = liveSelection
                             if conversation?.isChannel == true, !picked.isEmpty,
                                picked.allSatisfy({ canDeleteForEveryone($0) }) {
                                 // owner 2026-11-11: a channel's posts get the centred glass confirm.
                                 let n = picked.count
                                 GlassConfirmDoor.show(
                                     title: n == 1 ? "Delete this post?" : "Delete \(n) posts?",
                                     message: n == 1 ? "It will be removed for all followers."
                                                     : "They will be removed for all followers.",
                                     confirm: "Delete") { bulkDelete(everyone: true) }
                             } else if let r = adminDeleteRequestFor(picked) { adminDeleteRequest = r }
                             else { showBulkDeleteConfirm = true }
                         },
                         onForward: { bulkForwardStart() })
            .frame(height: 44)
    }

    /// ONE SHAPE FOR EVERY BAR THAT STANDS IN FOR THE COMPOSER.
    ///
    /// Owner: "dont use that Border design, use Apple design, follow apple and liquid glass… all
    /// redesign". Every one of these used `.background(.bar)`, a full-width system strip pinned to
    /// the bottom edge with a hairline along its top — the outlined slab he circled. It is the one
    /// thing on this screen that did not look like the rest of the app: the composer floats over the
    /// conversation as glass, the selection bar is a glass capsule, and then these arrived as a flat
    /// bordered panel.
    ///
    /// They are glass now, in the composer's own shape and its own inset, so swapping between typing
    /// and any of these states changes the words and nothing else about the furniture.
    /// `liquidGlass` takes a concrete `some Shape`, so the two shapes cannot be a ternary at the
    /// call site — one modifier picking between them keeps a single glass call for both notices.
    /// ⛔ THE SHAPE AND HEIGHT OF A NOTICE'S PRIMARY BUTTON — owner, 2026-09-11: "this bar, add
    /// rounded corners, corners still not looks smooth rounded corner, Apple iOS 26 design".
    ///
    /// ⚠️ A CAPSULE IS NOT THE SMOOTH CORNER, IT IS THE OPPOSITE END OF THE SCALE. Its ends are
    /// exact half-circles, so the curve meets the straight edge at a hard change of curvature — the
    /// very thing the squircle exists to remove, and at a 44pt height it is the widest that gap can
    /// be. `.continuous` at half the height keeps the same silhouette and draws Apple's own curve
    /// into it, which is what every iOS 26 control on this screen is using.
    ///
    /// Named, not typed in twice: this notice bar has two of these buttons (Accept on a request, Use
    /// Chat Key on the locked one) and they sit one screen apart, which is exactly how two shapes
    /// drift a point at a time.
    enum ChatNoticeButton {
        static let height: CGFloat = 44
        static var shape: RoundedRectangle {
            RoundedRectangle(cornerRadius: height / 2, style: .continuous)
        }
    }

    private struct ComposerNoticeGlass: ViewModifier {
        let hugsContent: Bool
        @ViewBuilder func body(content: Content) -> some View {
            if hugsContent {
                // A capsule, because a pill sized to two short lines is nearly as round as it is wide
                // and a 26pt corner on it reads as a rectangle that lost its nerve.
                content.liquidGlass(Capsule())
            } else {
                content.liquidGlass(RoundedRectangle(cornerRadius: 26, style: .continuous))
            }
        }
    }

    /// `hugsContent` draws the pill around its words instead of across the bar, centred in the slot.
    private func composerNotice<Content: View>(hugsContent: Bool = false,
                                               @ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: hugsContent ? nil : .infinity)
            .padding(.horizontal, hugsContent ? 30 : 18)
            // ⛔ THE HUGGING PILL IS 48pt, STATED — owner, 2026-08-25. It carries one short word now,
            // and vertical padding around one line lands wherever the font does; a height says what
            // he asked for and keeps saying it if the label ever changes. The full-width notices keep
            // their padding, because their text wraps and a fixed height would clip it.
            .frame(height: hugsContent ? 48 : nil)
            .padding(.vertical, hugsContent ? 0 : 14)
            .modifier(ComposerNoticeGlass(hugsContent: hugsContent))
            // A hugging pill still occupies the whole slot, so it lands centred rather than leading.
            .frame(maxWidth: .infinity)
            // ⛔ THE COMPOSER'S OWN INSETS, NOT HAND-WRITTEN ONES — owner, 2026-08-25: "make it like
            // input bar". See `SystemBarChrome`.
            .systemBarChrome()
    }

    private var blockedBar: some View {
        // ⛔ A PILL AROUND THE WORDS, NOT A STRIP ACROSS THE BAR — owner, 2026-08-25, with the shape
        // drawn out. The other notices state a rule about the room; this one names a person and
        // offers the one action that undoes it, so it reads as a card rather than as furniture.
        // ⛔ THE ACTION ALONE — owner, 2026-08-25: "remove this (you blocked ty)". The line above the
        // button was saying what the empty composer already says, and it said it with a name in it,
        // which is the one thing on this screen nobody needs reminding of.
        //
        // ⚠️ THE LABEL IS NOW THE WHOLE BAR, so it carries the accessibility meaning on its own.
        // "Unblock" alone reads as an action without a subject to a screen reader, hence the hint.
        // ⛔ TWO BUTTONS, IN THE TEXT COLOUR — owner, 2026-09-27: "Unblock in the normal text
        // colour, not red; show 2 buttons, Clear Chat and Unblock". Clear Chat is the chat list's
        // own "delete for me" (`ChatService.deleteForMe`), asked first. A refused unblock says so
        // instead of leaving the button looking dead.
        // ⛔ TWO PILLS, NOT ONE — owner, 2026-09-27: "Unblock and Clear Chat make it 2 buttons, now
        // is one group", and "Clear Chat text colour red". Each is its own 48pt glass capsule, the
        // same one the hugging notice draws, side by side and centred in the composer's slot.
        HStack(spacing: 12) {
            blockedPill("Clear Chat", color: .red) { confirmClearBlocked = true }
            blockedPill("Unblock", color: .primary) {
                Task {
                    if !(await ChatService.setBlocked(cid, false)) {
                        await MainActor.run { unblockFailed = true }
                    }
                }
            }
            .accessibilityHint("Unblocks \(title)")
        }
        .frame(maxWidth: .infinity)
        .systemBarChrome()
        .confirmationDialog("Clear this chat?", isPresented: $confirmClearBlocked, titleVisibility: .visible) {
            Button("Clear Chat", role: .destructive) { Task { await ChatService.deleteForMe(cid) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every message is removed from this chat on your phone. The other person's copy is not affected.")
        }
        .alert("Couldn't unblock", isPresented: $unblockFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The server did not accept it. Try again in a moment.")
        }
    }
    @State private var confirmClearBlocked = false
    @State private var unblockFailed = false

    private func blockedPill(_ label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.body)
                .foregroundStyle(color)
                .padding(.horizontal, 26)
                .frame(height: 48)
                .modifier(ComposerNoticeGlass(hugsContent: true))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    // A group I'm no longer in (removed by an admin, or left on another device): the conv is
    // still cached but I'm not in `users`. Show a non-interactive bar instead of the composer.
    private var notAMember: Bool {
        guard !cid.contains("_") else { return false }       // 1:1 chats are never "removed"
        guard let conv = conversation else { return false }  // not loaded yet → don't assume
        return !conv.users.contains(AuthService.shared.uid ?? "")
    }

    /// 2026-10-19: the group left the chat list. The rules refuse a non-member's read, so a refusal
    /// (or a missing doc, or `users` without me) means removed; a good read means it only fell
    /// below the list's window and the cached copy stays.
    private func confirmRemovedFromGroup(_ old: Conversation) async {
        let gone: Bool
        do {
            let snap = try await FirestoreHub.db.collection("conversations").document(cid)
                .getDocument(source: .server)
            gone = !snap.exists || !((snap.data()?["users"] as? [String] ?? []).contains(me))
        } catch {
            let e = error as NSError
            gone = e.domain == FirestoreErrorDomain && e.code == FirestoreErrorCode.permissionDenied.rawValue
        }
        guard gone, cachedConv?.id == old.id,
              !ConversationsRepository.shared.conversations.contains(where: { $0.id == cid }) else { return }
        var c = old
        c.users.removeAll { $0 == me }
        FormerGroups.removed[cid] = c
        cachedConv = c
    }

    private var removedBar: some View {
        composerNotice {
            Text(ChannelWords.forChat(cid, "You're no longer a member of this group"))
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    // 2026-10-18 group moderation: Fariin's moderators suspended or disabled this group. Nobody
    // sends (the rules refuse the message), so the bar is a plain line with the reason instead.
    // Members still read everything they have.
    private var groupModBlocked: Bool {
        guard let conv = conversation, conv.isGroup else { return false }
        return conv.groupMod.blocksSending()
    }

    private var groupModBar: some View {
        composerNotice {
            Text(ChannelWords.forChat(cid, conversation?.groupMod.noticeText ?? ""))
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    /// No Reply where I cannot send (2026-10-29): a channel I follow, an admins-only group.
    private var mayReplyHere: Bool {
        guard let conv = conversation, conv.isGroup else { return true }
        return conv.canSend(AuthService.shared.uid ?? "")
    }

    // Announcement mode: a non-admin member can't send (enforced server-side too).
    private var cannotSendAnnouncement: Bool {
        guard let conv = conversation, conv.isGroup else { return false }
        return !conv.canSend(AuthService.shared.uid ?? "")
    }

    private var announcementBar: some View {
        composerNotice {
            Label("Only admins can send messages", systemImage: "megaphone")
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    // A member an admin has restricted (reference-style timed mute) can't send until it expires.
    private var iAmMuted: Bool {
        _ = muteLiftTick   // read so the expiry tick redraws whatever asks this
        guard let conv = conversation, conv.isGroup else { return false }
        return conv.isMutedMember(AuthService.shared.uid ?? "", now: Date().timeIntervalSince1970 * 1000)
    }

    private var restrictedBar: some View {
        composerNotice {
            Label("You're muted in this group", systemImage: "speaker.slash")
                .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
        }
    }

    // 2026-09-24 decision D15: a 1:1 whose other person deleted their account (purged, or inside
    // the deletion grace period) shows this in the composer's place, styled like the bars above.
    private var otherAccountDeleted: Bool { !isGroup && repo.otherAccountDeleted }

    /// ⛔ OWNER 2026-10-18: the composer is gone entirely and a SOLID bar takes its place, black in
    /// light mode and white in dark (`Color.primary` behind, the page colour for the words).
    private var deletedAccountBar: some View {
        Text("This person is no longer on Fariin")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color(.systemBackground))
            .lineLimit(1).minimumScaleFactor(0.85)
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background(Color.primary, in: Capsule())
            .accessibilityAddTraits(.isStaticText)
            .systemBarChrome()
    }

    // Do we already share this chat (either side has sent something)? If so, messaging
    // always stays open — the Messages-privacy gate only blocks COLD new chats.
    private var hasChatHistory: Bool {
        // An ACCEPTED conversation is the whole definition of "we have talked", and it is the same
        // test the rules make. It used to be "any message exists", which under message requests would
        // have let a stranger's own unanswered request count as history and unlock the very gate it
        // was supposed to be waiting behind.
        if let c = conversation, !c.startedBy.isEmpty { return c.accepted }
        return !(conversation?.lastMessageCipher ?? "").isEmpty
            || repo.items.contains { !$0.text.isEmpty || $0.isImage || $0.isVideo || $0.isAudio || $0.isFile || $0.isGif }
    }

    /// Where this conversation stands as a message request. One value; see [MessageRequests].
    private var requestStance: MessageRequests.Stance {
        guard !isGroup, let c = conversation else { return .open }
        return MessageRequests.stance(c, myUid: me)
    }

    /// 2026-09-24 feature-audit: why the server refused a send, for the "Message not sent" sheet.
    /// The bars' own wording where one applies.
    private func refusedReason(for m: Message?) -> String { refusal(for: m).text }

    /// ⛔ HONEST REFUSAL TEXT — owner 2026-10-21. A 1:1 refusal is one of four things, told apart
    /// with the switch as the database read it (`MsgPolicy.refreshAfterRefusal` re-reads it after
    /// every refusal, so this is the live answer, not the one the composer was drawn with):
    ///   policy  requests are on for them: a first message that was not a short text, or a second
    ///           message before they accept;
    ///   limit   a first message of the right shape: the day's knocks are spent;
    ///   chatKey their "People Who Know My Chat Key" setting;
    ///   generic anything else.
    /// `code` goes into the DiagLog line (`noteRefused`); `text` is what the sheet says.
    private func refusal(for m: Message?) -> (code: String, text: String) {
        if notAMember { return (ChannelWords.forChat(cid, "group"), ChannelWords.forChat(cid, "You're no longer a member of this group")) }
        if groupModBlocked, let conv = conversation { return ("group", ChannelWords.forChat(cid, conv.groupMod.noticeText)) }
        if cannotSendAnnouncement { return ("group", "Only admins can send messages") }
        if iAmMuted { return ("group", "You're muted in this group") }
        // owner 2026-10-18: a partial restriction (AdminDeleteSheet's switches) says which kinds.
        if isGroup, let conv = conversation {
            let off = conv.blockedSendWords(me, now: Date().timeIntervalSince1970 * 1000)
            if !off.isEmpty { return ("group", "An admin has turned off \(ListFormatter.localizedString(byJoining: off)).") }
        }
        if cannotMessageThem {
            return ("chatKey", otherHasKey
                    ? "\(title) only accepts messages from people who know their Chat Key."
                    : "You can't message \(title)")
        }
        if !isGroup, let c = conversation, !c.reqOff, MsgPolicy.shared.requestsOn(for: otherUid) {
            switch MessageRequests.rawStance(c, myUid: me) {
            case .awaitingReply:
                return ("policy", "You can send more once \(title) accepts.")
            case .firstMessage:
                let shortText = m.map {
                    ($0.type ?? "").isEmpty && !$0.isImage && !$0.isAudio && !$0.isVideo && !$0.isFile
                        && $0.text.count <= MessageRequests.firstMessageLimit
                } ?? true
                return shortText
                    ? ("limit", "That's today's limit for message requests. Try again tomorrow.")
                    : ("policy", "\(title) only accepts message requests. Your first message must be a short text.")
            default:
                break
            }
        }
        return ("generic", "This message can't be sent here.")
    }

    /// owner 2026-10-21: after a refusal, read the switch and the recipient again, then record which
    /// of the four cases it was ("REQ# refused reason=..."), so a device report says why.
    private func noteRefused(clientId: String) {
        let chat = cid
        Task {
            await MsgPolicy.shared.refreshAfterRefusal(cid: chat)
            await MainActor.run {
                let m = repo.items.first { $0.clientId == clientId }
                DiagLog.add("REQ# refused reason=\(refusal(for: m).code) cid=\(chat)")
            }
        }
    }

    /// 2026-09-24 feature-audit: whether a message sent now may carry a link card. The rules refuse
    /// one on a request's first message (plain short text only) and count it as media in a group
    /// (`sendMedia`). `ChatService` strips it on the same terms; this keeps the composer honest.
    private var linkCardAllowed: Bool {
        if requestStance == .firstMessage { return false }
        guard isGroup, let conv = conversation else { return true }
        // owner 2026-10-18: `sendLinks` (the old all-media `sendMedia` still counts, Models).
        return !conv.isRestricted(me, .sendLinks, now: Date().timeIntervalSince1970 * 1000)
    }

    /// THEIR request, waiting for me. Accept or Delete, in the conversation itself — his spec was
    /// explicit that there is no separate requests inbox to go and find.
    // ⛔ ACCEPT OR DELETE A NEW PERSON, WITH REQUESTS OFF — owner 2026-10-21: "when a new user
    // messages me, add Delete and Accept; once I accept we see each other's stories". With Message
    // Requests switched off in the panel the chat opens with a composer (`stance` says .open), but
    // underneath it is still an unanswered request (`rawStance` .incoming), and friendship (stories,
    // "My Chats" privacy) only begins at Accept or a reply. The two buttons sit above the composer;
    // typing a reply accepts too, as it always has.
    private var newPersonUnanswered: Bool {
        guard !isGroup, let c = conversation, requestStance == .open else { return false }
        return MessageRequests.rawStance(c, myUid: me) == .incoming && !c.isBlockedByMe(me)
    }

    // ⛔ owner 2026-10-23 (build 1014, two screenshots): the buttons stacked over the composer
    // overlapped it and the last message, and the keyboard could still come up. No composer now:
    // Delete and Accept alone, in the same measured notice bar as `requestBar`, so the list's bottom
    // inset makes room for them. Accept opens the composer (the chat is no longer a request).
    private var newPersonComposer: some View {
        composerNotice {
            HStack(spacing: 10) {
                Button {
                    let id = cid
                    dismiss()
                    Task { try? await MessageRequests.decline(id) }
                } label: {
                    Text("Delete").font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(height: ChatNoticeButton.height)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .liquidGlass(ChatNoticeButton.shape, interactive: true)
                Button {
                    Task { try? await MessageRequests.accept(cid) }
                } label: {
                    Text("Accept").font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(height: ChatNoticeButton.height)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.onAccent(dark))
                .liquidGlass(ChatNoticeButton.shape, interactive: true, tint: Theme.accent(dark))
            }
        }
    }

    private var requestBar: some View {
        composerNotice {
            VStack(spacing: 10) {
                // ONE LINE, his reference's wording. Who is asking, and their picture, are now the card
                // at the top of the conversation — saying the name again down here, plus a sentence
                // explaining what two labelled buttons already say, was three lines to answer yes or no.
                // ⛔ "STAY SAFE" ON THE SAME LINE — 2026-10-15: a request from a stranger is where
                // scams start, so the line links to fariin.com/safety's "when something is wrong"
                // part. Appended, not a line of its own: the owner cut this bar down to one line.
                Button { if let u = URL(string: "https://fariin.com/safety#help") { WebLink.open(u) } } label: {
                    (Text("Accept message request from \(title)? ")
                        .foregroundStyle(.secondary)
                     + Text("Stay safe").foregroundStyle(Theme.defaultBubble(dark)).fontWeight(.semibold))
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                }
                .buttonStyle(.plain)
                HStack(spacing: 10) {
                    Button {
                        // Close first (2026-09-24 audit): the await only returns on the server's
                        // answer, so offline the thread never closed. The batch is queued locally
                        // at once and lands on reconnect; the unstructured Task outlives the view.
                        let id = cid
                        dismiss()
                        Task { try? await MessageRequests.decline(id) }
                    } label: {
                        Text("Delete").font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity).frame(height: ChatNoticeButton.height)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.red)
                    // Its neighbour's shape exactly. These two sit side by side, and one capsule
                    // beside one squircle is more visible than either shape is on its own.
                    .liquidGlass(ChatNoticeButton.shape, interactive: true)

                    Button {
                        Task { try? await MessageRequests.accept(cid) }
                    } label: {
                        Text("Accept").font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity).frame(height: ChatNoticeButton.height)
                    }
                    .buttonStyle(.plain)
                    // The glass is tinted with the accent, which is white at night, and on the
                    // pre-26 fallback that tint is laid down at 0.85 opacity — so a hardcoded white
                    // "Accept" was white on near-white. `onAccent` tracks the tint in both modes.
                    .foregroundStyle(Theme.onAccent(dark))
                    // TINTED GLASS, not a flat accent fill. Beside a glass Delete, a solid capsule
                    // read as a different material from a different app — and in light mode it
                    // photographed as a hard black slab. Apple's own tint keeps it clearly the
                    // primary action while both buttons stay the same substance.
                    //
                    // ⛔ `Theme.accent(dark)`, NOT `Color.accentColor` — see the twin of this button
                    // on `cannotMessageBar`, where he photographed the failure. The two must be read
                    // from the SAME answer or the label and the pill end up the same colour.
                    .liquidGlass(ChatNoticeButton.shape, interactive: true, tint: Theme.accent(dark))
                }
            }
        }
    }

    /// MY request, unanswered. One message is the whole allowance, so there is nothing to type into —
    /// a live composer here would only let someone write a second message and watch it fail.
    static func dismissKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private var awaitingReplyBar: some View {
        composerNotice {
            VStack(spacing: 3) {
                Label("Message request sent", systemImage: "paperplane")
                    .font(.subheadline.weight(.semibold))
                Text("You can send another message once \(title) replies.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                // The pin goes past the wait too (owner's spec, 2026-09-11 §5): a friend who told
                // you their number should not have to notice your request first.
                if otherHasKey {
                    Button("Use Chat Key") { showPinEntry = true }
                        .font(.subheadline.weight(.semibold))
                        .padding(.top, 4)
                }
            }
        }
    }

    // The other person's Messages privacy (Settings > Privacy > Messages). "My Contacts" /
    // "No One" blocks me from starting a NEW chat with them if we've never talked. Enforced
    // here on the sender's client; existing chats are unaffected.
    private var cannotMessageThem: Bool {
        guard !isGroup, !repo.iBlocked else { return false }
        // owner 2026-10-18: the admin panel has their Chat Key requirement off (or the key hidden),
        // so their "People Who Know My Chat Key" choice is not enforced; the rules agree.
        guard MsgPolicy.shared.chatKeyRequired(for: otherUid) else { return false }
        let audience = Audience(rawValue: repo.otherPrivacy["messages"] ?? "") ?? .everyone
        if audience == .everyone { return false }
        return !hasChatHistory
    }

    private var cannotMessageBar: some View {
        composerNotice {
            VStack(spacing: 10) {
                VStack(spacing: 3) {
                    Label("You can't message \(title)", systemImage: "lock.fill")
                        .font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    // "Their contacts" named something this app does not have, the same mistake the
                    // Settings audit found in the auto-archive footer. The audience this reads is
                    // Everyone or My Friends, and only the second one lands you here.
                    // ⛔ AND THE WAY IN — owner's spec, 2026-09-11, with the reference app's
                    // "doesn't follow you. If you know their X Number you can message them now"
                    // screenshot. The sentence names the one door that is still open.
                    Text(otherHasKey
                         ? "They only accept messages from people who know their Chat Key. If you know it, you can message them now."
                         : "They only accept messages from people in their chats.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                if otherHasKey {
                Button { showPinEntry = true } label: {
                    Text("Use Chat Key").font(.body.weight(.semibold))
                        .frame(maxWidth: .infinity).frame(height: ChatNoticeButton.height)
                }
                .buttonStyle(.plain)
                // The same tinted glass as the request bar's Accept, for the same reason: the one
                // primary action on a notice, in the app's own material.
                //
                // ⛔ BLACK LETTERS ON A BLACK PILL — owner, 2026-09-11, with the button photographed
                // and ringed: "enter Chat Key bar, fix when text is black".
                //
                // ⚠️ THE LABEL AND THE PILL WERE ASKING TWO DIFFERENT QUESTIONS. The label reads
                // `Theme.onAccent(dark)`, and `dark` on this screen is `chatHasWallpaper || scheme ==
                // .dark` — a CHAT with a dark wallpaper counts as dark whatever the phone is set to.
                // The pill read `Color.accentColor`, which is the app's `.primary` tint resolved
                // against the ENVIRONMENT's scheme, and knows nothing about the wallpaper. So on a
                // light-mode phone in a dark-wallpapered chat the label went black for the wallpaper
                // and the pill went black for the phone, and the button disappeared into itself.
                //
                // Both sides read `dark` now. `Theme.accent` and `Theme.onAccent` are a matched pair
                // — white-on-black or black-on-white — and neither can be right on its own.
                .foregroundStyle(Theme.onAccent(dark))
                .liquidGlass(ChatNoticeButton.shape, interactive: true, tint: Theme.accent(dark))
                }
            }
        }
    }

    // The reply preview nests INSIDE the input pill (see `ChatComposerView` / `ComposerBannerView`).
    private var composerArea: some View {
        // perf audit T1: the text is not this view's state any more, so the three reactions to
        // it that hung here as `.onChange(of: input)` run from `flushComposerText` instead, once
        // per change and in the same order, for typed and programmatic text alike.
        composer
    }

    /// ⛔ A POST LINK'S QUOTE IS MADE WHILE IT SITS IN THE COMPOSER (owner 2026-11-13, his screenshot:
    /// the sent post link showed loading bars for seconds). The quote used to start only at Send,
    /// and making it (channel, post, then `createQuote`, often a cold start) is that wait. Now it
    /// starts the moment the link is in the field; `sendPostLink` takes the ready token, so the card
    /// is usually filled at the tap. A link removed unsent leaves one unused quote on the server.
    private func prefetchPostLink(_ text: String) {
        guard Flags.groupsEnabled, replyingTo == nil, editingMessage == nil,
              !DemoMode.isDemoConversation(cid),
              let post = ChannelPostLink.first(in: text),
              let key = LinkPreviewService.firstURL(in: text)?.absoluteString else { return }
        if postLinkPrefetch?.url == key { return }
        let local = repo.items
        let here = cid
        let task = Task { @MainActor () -> String? in
            guard let pcid = await ChannelPostLink.cid(for: post),
                  let pmid = await ChannelPostLink.mid(for: post, cid: pcid, local: pcid == here ? local : [])
            else { return nil }
            return QuoteStore.shared.start(cid: pcid, mid: pmid) { nil }
        }
        postLinkPrefetch = PostLinkPrefetch(url: key, token: task)
    }

    // LINK DETECTION while typing (debounced): resolve the first https link into a draft
    // preview card. Cleared when the text no longer holds a link; the X suppresses one URL.
    private func linkDetectOnInput(_ old: String, _ text: String) {
        prefetchPostLink(text)
        linkDetectTask?.cancel()
        // 2026-09-24 feature-audit: a spinner for a link no longer in the text goes with it.
        if let l = linkLoadingUrl, l != LinkPreviewService.firstURL(in: text) { linkLoadingUrl = nil }
        guard let url = LinkPreviewService.firstURL(in: text) else {
            if linkDraft != nil { withAnimation(.easeInOut(duration: 0.2)) { linkDraft = nil } }
            suppressedLinkUrl = nil
            return
        }
        // 2026-09-24 feature-audit: no card where the rules refuse one (a knock, or a group
        // member kept from sending media). The link goes as plain text, as it will be sent.
        guard linkCardAllowed else {
            if linkDraft != nil { linkDraft = nil }
            return
        }
        if url.absoluteString == suppressedLinkUrl { return }
        if url == linkDraft?.url { return }
        // A PASTE arrives whole and complete, so there is nothing to wait for and the debounce
        // was pure dead time before the card appeared (owner report: "the preview is late").
        // TYPING still needs it, or every keystroke fires a fetch at a half-written url. The
        // jump in length is what separates them: a keystroke moves it by one.
        // ⛔ AND NOTHING IS FETCHED IF THE READER HAS TURNED PREVIEWS OFF. Building a preview
        // means THIS DEVICE contacting the linked site — with a browser User-Agent — before
        // anything is sent, so it is a request the person makes whether they meant to or not:
        // paste a link into the composer to ask somebody about it, delete it unsent, and the
        // site already has your address and the time. Theirs puts the whole feature behind a
        // setting and checks it before the fetch, which is the only way to make that
        // avoidable. Default on, as theirs is.
        guard UserDefaults.standard.object(forKey: "linkPreviewsEnabled") as? Bool ?? true else { return }
        let pasted = text.count - old.count > 1
        linkDetectTask = Task {
            if !pasted { try? await Task.sleep(nanoseconds: 400_000_000) }   // let typing settle
            guard !Task.isCancelled else { return }
            // 2026-09-24 feature-audit: the loading card, once typing has settled (so a
            // half-typed address does not flash one per keystroke).
            await MainActor.run {
                if LinkPreviewService.firstURL(in: input) == url { linkLoadingUrl = url }
            }
            let d = await LinkPreviewService.shared.draft(for: url)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if linkLoadingUrl == url { linkLoadingUrl = nil }
                guard let d else { return }   // no card for this page: the spinner just goes
                // The text may have changed while fetching — only show a still-current link.
                guard LinkPreviewService.firstURL(in: input) == url else { return }
                withAnimation(.easeInOut(duration: 0.2)) { linkDraft = d }
            }
        }
    }


    // TYPING BROADCAST + the first-message cap. This sat on the SwiftUI field's own
    // `.onChange`; the field is UIKit now and reports through `input`, so the composer
    // slot is the one place that sees every change, typed or programmatic.
    private func typingOnInput(_ v: String) {
        // A first message to a stranger is capped. Trimmed as it is typed rather than
        // refused on send, so you can see the limit instead of losing what you wrote to it.
        // 2026-09-24 decision D-composer-4: and by bytes too. The rules measure the SEALED
        // text (880), which 150 of the widest single characters fit, but 150 joined emoji
        // (a family, a flag with a tag) are several times that and were refused only after
        // Send. 4 bytes a character is exactly what the rule's 880 was sized for.
        let byteCap = MessageRequests.firstMessageLimit * 4
        if requestStance == .firstMessage,
           v.count > MessageRequests.firstMessageLimit || v.utf8.count > byteCap {
            var t = String(v.prefix(MessageRequests.firstMessageLimit))
            while t.utf8.count > byteCap { t.removeLast() }
            input = t
            return
        }
        // Programmatic set (draft restore / edit teardown) — no typing implications (audit M6).
        if typingBox.suppressNext { typingBox.suppressNext = false; return }
        // Don't broadcast "typing" while we're seeding the field for an inline EDIT.
        let now = editingMessage == nil && !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if now != typingSent {
            typingSent = now
            broadcastTyping(now)   // serialized — writes can't land out of order
            // Receivers self-clear at 15s and composing produces no doc changes — the 10s
            // refresh (a changing "text-<seconds>" value) keeps a long burst alive (audit).
            typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
            if now {
                typingBox.typingRefresh = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
                    broadcastTyping(true)
                }
            }
        }
        // Idle pause timer: typing auto-stops after 3s of no keystrokes (even with text still
        // in the field), so a parked draft doesn't show "typing…" forever on the other side.
        typingIdleStop?.cancel()
        if now {
            let work = DispatchWorkItem {
                guard typingSent else { return }
                typingSent = false
                broadcastTyping(false)
                typingBox.typingRefresh?.invalidate(); typingBox.typingRefresh = nil
            }
            typingIdleStop = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
    }

    private func cancelEdit() {
        withAnimation(.easeInOut(duration: 0.2)) { editingMessage = nil }
        setInputSilently(Drafts.shared.text(cid))   // bring back whatever was drafted before the edit began (no phantom typing)
        inputFocused = false
    }

    // Save the inline edit, then clear the edit state (replaces the old full-screen sheet).
    private func saveEdit() {
        guard let e = editingMessage else { return }
        let newText = input.trimmingCharacters(in: .whitespacesAndNewlines)
        // A change of bold alone is an edit too (channel posts).
        let newBold = ComposerFormat.bold(for: input)
        let changed = newText != e.text || newBold != TextFormat.normalized(e.boldRanges, length: (e.text as NSString).length)
        // Empty text = cancel the edit (an edit can't erase a message) — the old silent return
        // left the composer STUCK in edit mode with no way out.
        // Unchanged text = nothing to save; just leave edit mode.
        // 2026-09-24 feature-audit: eligibility is re-checked at Save against the LIVE copy — the
        // window can close while typing, and the message can be deleted or the sender muted
        // meanwhile. Too late reads as the same refusal the server would give.
        // The typed words are not thrown away: they stay in the composer as an ordinary draft, so
        // they can still go out as a new message.
        if !newText.isEmpty && changed,
           !canEdit(repo.items.first(where: { $0.id == e.id }) ?? e) {
            sendError = "Couldn't save your edit. The message still has its original text for both of you."
            withAnimation(.easeInOut(duration: 0.2)) { editingMessage = nil }
            Drafts.shared.set(cid, newText)
            setInputSilently(newText)   // no phantom typing
            return
        } else if !newText.isEmpty && changed {
            // 2026-09-24 audit: a refused edit (message deleted meanwhile, or the server said no) was
            // dropped by `try?` and edit mode closed as if it had saved. Say so, the way Delete for
            // Everyone does. The original text needs no restoring by hand: the edit is only a pending
            // local write until the server answers, and a refused write is rolled back by the store.
            // Offline is not a failure here: the write waits and lands on reconnect.
            let mid = e.id, members = isGroup ? groupMembers : nil
            // 2026-09-24 feature-audit: pending state. `updateData` returns only when the server
            // answers (offline, on reconnect), so the footer's sending clock shows for exactly that long.
            editPendingIds.insert(mid)
            Task {
                do { try await ChatService.editMessage(cid: cid, messageId: mid, newText: newText, group: members, bold: newBold) }
                catch {
                    await MainActor.run {
                        sendError = "Couldn't save your edit. The message still has its original text for both of you."
                    }
                }
                await MainActor.run { _ = editPendingIds.remove(mid) }
            }
        }
        withAnimation(.easeInOut(duration: 0.2)) { editingMessage = nil }
        setInputSilently(Drafts.shared.text(cid))   // the pre-edit draft (if any) was never sent — restore it (no phantom typing)
        inputFocused = false
    }

    /// What the reply card says under "Reply to …" — the branches the old SwiftUI row drew.
    private func replyDetail(_ r: Message) -> ChatComposerBanner.Detail {
        if r.isAudio {
            return .voice(bars: r.waveform.isEmpty ? Array(repeating: 30, count: 16) : Array(r.waveform.prefix(28)),
                          duration: replyVoiceDuration(r))
        } else if r.isAlbum {
            let n = r.album.isEmpty ? r.localAlbum.count : r.album.count
            return .labelled(symbol: "photo.on.rectangle", text: r.text.isEmpty ? "\(n) Photos" : r.text)
        } else if r.isImage {
            return .text(r.viewOnce ? "View-once photo" : "Photo")
        } else if r.isGif {
            return .text("GIF")
        } else if r.isSticker {   // 2026-10-17 chat stickers
            return .text(StickerSend.label(emoji: r.stickerEmoji))
        } else if r.isCall {
            // A call carries no text at all; its own glyph, like the file and voice rows.
            return .labelled(symbol: r.callVideo ? "video.fill" : "phone.fill",
                             text: r.callVideo ? "Video call" : "Voice call")
        } else if r.isVideo {
            return .text("Video")
        } else if r.isFile {
            return .labelled(symbol: "doc.fill", text: r.fileName ?? "File")
        }
        // quoteSafeLabel: a contact/location card's text is a raw kulan-…: marker (uid + storage
        // URL) — the card must show "Contact"/"Location", never the payload.
        return .text(quoteSafeLabel(r.text))
    }

    /// The reply card's thumbnail when replying to a photo / GIF / video.
    /// The little picture in the composer's reply card.
    ///
    /// ⛔ AN ALBUM HAD NO CASE HERE — his screenshot, 2026-08-28: replying to a GIF shows a preview
    /// and replying to photos shows only the words "2 Photos". A photo, a gif and a video were each
    /// handled and the one message type that is BY DEFINITION pictures was not, so the reply card
    /// fell back to its symbol-and-label line. Its first tile is the picture, which is the same tile
    /// the grid draws first and the same one the chat list shows.
    ///
    /// ⚠️ `localAlbum` / `localImageData` are checked too, so replying to something still uploading
    /// shows the bytes already in hand rather than nothing — the cached branch can only find a url
    /// that has finished.
    private func replyThumb(_ r: Message) -> ChatComposerBanner.Thumb? {
        // 2026-10-17 (owner): a sticker shows itself in the reply card, not just "🙂 Sticker". The
        // app's own art is on this phone; one I made or saved is too. Its first frame is enough.
        if r.isSticker, let s = r.sticker, let url = StickerStore.shared.fileURL(for: s) {
            // owner 2026-10-21: a .tgs has no picture of its own; its first frame, drawn once and cached.
            if TGSSticker.isTGS(url), let ui = TGSSticker.still(url: url, side: 96) { return .image(ui) }
            if let ui = UIImage(contentsOfFile: url.path) { return .image(ui) }
        }
        if r.isGif, let url = r.imageUrl { return .gif(url: url) }
        if let local = r.localImageData, let ui = UIImage(data: local) { return .image(ui) }
        if let firstLocal = r.localAlbum.first, let ui = UIImage(data: firstLocal) { return .image(ui) }
        if r.isImage, let url = r.imageUrl { return .cached(url: url) }
        if r.isAlbum, let first = r.album.first { return .cached(url: first.imageUrl) }
        if r.isVideo, let url = r.thumbUrl { return .cached(url: url) }
        return nil
    }

    private func replyVoiceDuration(_ r: Message) -> String {
        let d = MediaDuration.whole(r.duration); return String(format: "%d:%02d", d / 60, d % 60)
    }

    // True while the finger is held down recording (not yet locked).
    // Driven by holdStarted (set on touch-down) NOT recorder.isRecording, so the recording
    // UI appears the instant you press — no waiting for the audio session to warm up.
    /// The REVEALED hold — see `holdRevealed`. Everything that hides or appears for a held
    /// recording keys off this, so a quick tap (which is never shown as a hold) moves nothing.
    private var recordingHeld: Bool { holdStarted && holdRevealed && !recordLocked }

    /// ⛔ THE INPUT ROW'S SHAPE MUST NOT CHANGE AT THE MOMENT OF LOCKING — owner, 2026-08-25:
    /// recording with the keyboard up works, but locking made "the keyboard jump down immediately and
    /// then instantly come back up".
    ///
    /// ⚠️ THAT BOUNCE IS A FIRST RESPONDER BEING REBUILT, AND `recordingHeld` IS WHY. It is
    /// `holdStarted && !recordLocked`, so locking flips it FALSE — the same instant the row it
    /// controls is fading to invisible. Every `!recordingHeld` branch inside the input row therefore
    /// fires on lock: the "+" and the GIF button are re-INSERTED into the composer's
    /// `GlassEffectContainer`, and the text field un-hides. Rebuilding that subtree costs the field
    /// its responder, and because `inputFocused` is still `true` SwiftUI immediately puts it back —
    /// which is precisely a keyboard that drops and returns in one motion. Nothing ever asked for the
    /// keyboard to go; it was collateral from a tree changing shape underneath it.
    ///
    /// So the row's contents key off "a recording is happening at all" instead. Locking then changes
    /// nothing structural — the "+" and GIF stay away, the field stays hidden, and the row simply
    /// fades out — which is also more honest: a composer has no reason to rebuild its buttons behind
    /// a layer the person cannot see.
    ///
    /// ⚠️ NOT a replacement for `recordingHeld`. That one still means "a finger is holding the mic
    /// right now" and is exactly right for the big red overlay and the hold row, which must both go
    /// the moment the finger is off. This one means "the composer is not the composer at the moment".
    private var recordingActive: Bool { holdStarted || recordLocked }
    // Live finger translation, rubber-banded to up/left (the two meaningful directions). The SAME
    // function the bar draws the mic with, so the cancel and lock thresholds fire exactly where the
    // eye sees the mic reach them.
    private var clampedDrag: CGSize {
        CGSize(width: ChatComposerView.rubberband(recordDrag.width, limit: 90),
               height: ChatComposerView.rubberband(recordDrag.height, limit: 100))
    }

    // ⛔ THE COMPOSER'S POSITION IS APPLE'S NOW, NOT OURS — owner, 2026-08-24: "go make it like
    // iMessage, native Apple". The sides come from the LAYOUT-MARGIN system (16/20 per device),
    // the bottom is EDGE-ATTACHED CHROME that dips into the home-indicator band, and the only
    // numbers still ours are the two design gaps (8 above the keys, the 5pt rest dip).
    //
    // ⛔ ALL OF THAT IS DECIDED IN `MessageListController.positionBottomBar` NOW, from the keyboard
    // band, inside the keyboard's own animation. This view computes none of it any more: it
    // receives `composerLift` and `composerSide` from that controller and places its floating
    // overlays on them. The dip is kept here only for the stand-in bars (blocked / request / muted)
    // that SwiftUI still draws in the composer's slot.
    private static let composerRestDip: CGFloat = 5

    /// ⛔ THE FLOATING BUTTONS SIT ON THE COMPOSER'S OWN EDGE — owner, 2026-08-24: the down-arrow
    /// "is using old padding on the right side, use the padding the composer is using… both when
    /// the keyboard is open and when it is closed". They read `composerSide`, the inset the
    /// controller actually gave the bar, so the two edges are one number by construction.
    /// iOS's layout margin, reported by `SystemChromeReader`; the default only covers the first frame.
    @State private var chromeMargin: CGFloat = 20
    /// The keyboard's own notifications, for two things only: `onceHidden` (the "+" and GIF sheets
    /// wait for the keys to be GONE, not told to go) and `systemAnimation` (the keys' own duration
    /// and curve, for the floating overlays that follow `composerLift` / `composerSide`). No
    /// geometry is derived from it here any more — that is the list controller's.
    /// ⛔ HELD, NOT OBSERVED (perf audit T8). As a `@StateObject` each of its four published values
    /// re-ran this whole screen at every keyboard show and hide, though the screen reads them only
    /// in actions and on the overlays' curve. The one place that must follow it live, the search
    /// bar's `keyboardUp`, observes it itself (`KeyboardUpChrome`).
    private var keyboard: KeyboardWatcher { chrome.keyboard }
    /// The keyboard watcher and the composer lift, made once per screen, published by nothing.
    @StateObject private var chrome = ThreadChrome()

    private var composer: some View {
        VStack(spacing: 0) {
            // ⛔ ABOVE THE COMPOSER, NOT ON IT. This slot's own content is a zero-height spacer now
            // that the bar is UIKit's, so anything left in it lands exactly where the bar is drawn
            // and the picker covered the pill. `composerLift` is the bar's height plus its pad
            // and its gap, reported by the controller that places it; less the pad, it is the
            // distance from this slot's bottom (the keyboard's top, or the safe-area line) to the
            // bar's top edge, so the picker sits on that edge rather than a guessed distance above.
            if !mentionCandidates.isEmpty {
                LiftReader(box: composerLift) { lift, _ in
                    mentionPicker
                        .padding(.horizontal, composerSide)
                        .padding(.bottom, max(0, lift - 8))
                }
            }
            // ⛔ THE BAR IS UIKIT — owner, 2026-08-25: "The Composer input text is currently
            // implemented in SwiftUI. Please completely convert it to UIKit." Everything drawn — the
            // "+", the pill and its field, the reply / edit / link cards, GIF, mic, send, the hold
            // row, the locked recording bar, the big mic and the toasts — is `ChatComposerView`.
            // SwiftUI keeps this slot and the insets below, which are about WHERE the bar sits and
            // were settled on 2026-08-24/25. See the note at the top of `ChatComposerState.swift`.
            // ⛔ THE BAR IS NOT DRAWN HERE ANY MORE — it is placed by `MessageListController`,
            // pinned to the keyboard, so it and the list ride ONE animation. See that controller's
            // `bottomBarContainer` and the reference's own `ConversationViewController+BottomBar`.
            //
            // A zero-height spacer keeps this slot's SHAPE: the mention popup above it still needs
            // something to sit on, and the surrounding notice wrappers still measure a bar here.
            // The real bar's height reaches the list directly from the controller.
            Color.clear.frame(height: 0)
                // The review strip's waveform is sampled from the paused FILE (the reference app's
                // way — see `SampledWaveform`), re-sampled whenever the file changes: the first
                // pause, and every later pause after a resume, when the stitch is a new file. This
                // rode the old SwiftUI strip as its `.task`; the strip is UIKit now and only draws
                // what it is handed, so the sampling lives on the slot.
                .task(id: previewURL) {
                    guard let url = previewURL else { previewDecibels = []; return }
                    let db = await SampledWaveform.decibels(of: url)
                    if !Task.isCancelled, previewURL == url { previewDecibels = db }
                }
        }
        // ⛔ NO PADDING OF ITS OWN. This slot used to carry the bar's side and bottom insets, computed
        // here from the keyboard notification — a second copy of the controller's arithmetic that
        // arrived a pass later, and a 1pt/14pt sliver of safe area that moved the floating overlays
        // by a different amount at rest and with the keyboard up. The controller owns all of that
        // now; this slot is exactly zero tall when the popup is away.
        .background { SystemChromeReader(margin: $chromeMargin) }
    }

    /// Everything the bar draws, from this view's state. Cheap to build; the bar diffs it.
    private var composerState: ChatComposerState {
        var s = ChatComposerState()
        _ = inputRevision   // perf audit T1: a text set here (not typed) reaches the bar through this pass
        s.text = input
        // 2026-09-24 decision D-composer-5: only for the very text the insertion produced.
        if let m = caretAfterMention, m.text == input { s.caret = m.at }
        // An admin writing to the channel: "Broadcast" (owner 2026-10-29; was "Post", 2026-10-28).
        s.placeholder = conversation?.isChannel == true ? "Broadcast"
            : requestStance == .firstMessage ? "Say hello" : "Message"
        s.focused = inputFocused
        s.editing = editingMessage != nil
        s.attachBusy = sendingPhoto
        // The one message to a stranger is text only (owner's spec, 2026-09-11 §9; the rules
        // refuse anything else on it). No "+", no GIF, no mic while it is being written.
        s.textOnly = requestStance == .firstMessage
        // Stickers off in this group (owner 2026-10-20): no sticker button, nothing else moves.
        s.stickersOff = heldBackText(.sendStickers, .stickers) != nil
        // A channel I post in: the bell, with sound or silent (2026-10-28).
        if conversation?.isChannel == true && conversation?.users.contains(me) == true {
            ChannelPosting.shared.load(cid)   // once per launch; the answer lands a moment later
            s.channelSilent = ChannelPosting.shared.isSilent(cid)
            s.canSchedule = true
        } else {
            s.channelSilent = nil
            s.canSchedule = false
        }
        // Bold everywhere a person writes (owner 2026-11-11): channels, groups and 1:1 chats. Not
        // in a channel I only follow, where there is no composer to write in.
        s.canFormat = conversation?.isChannel != true || conversation?.users.contains(me) == true
        s.banners = composerBanners
        // A quote, or a staged forward, may go with no words.
        s.sendsWithoutText = (quoting != nil || stagedForward?.cid == cid) && editingMessage == nil
        // The bar is shown the REVEALED hold, not the raw touch-down — see `holdRevealed`.
        s.holdStarted = holdStarted && holdRevealed
        s.recordLocked = recordLocked
        s.recordDrag = recordDrag
        s.cancelArmed = recordCancelArmed
        s.reviewing = reviewingNote
        s.previewPlaying = previewPlaying
        s.previewProgress = previewProgress
        s.previewDecibels = previewDecibels
        s.voiceOnce = voiceViewOnce
        s.holdHint = holdHint
        s.voiceOnceToast = voiceOnceToast
        s.dark = dark
        // ⛔ THE CHAT'S OWN COLOUR, NOT A FIXED BLUE — the same expression the bubbles resolve, so a
        // chat colour cannot reach the bubble and miss the send button.
        s.sendTint = UIColor(chatColorSpec?.swatch ?? Theme.defaultBubble(dark))
        s.noticeSurface = Theme.receivedSurface(dark, onWallpaper: chatHasWallpaper, blur: wallpaperBlur)
        s.onWallpaper = chatHasWallpaper
        if let until = slowModeUntil() {
            s.slowUntil = until
            s.slowTotal = Double(conversation?.slowModeSeconds ?? 0)
        }
        s.slowTip = slowTip
        return s
    }

    /// The cards above the field, in the order the old SwiftUI pill stacked them. None while a
    /// recording is running — the pill is one row then.
    private var composerBanners: [ChatComposerBanner] {
        // The REVEALED state, not raw touch-down: banners vanishing for the length of a tap was
        // the same flicker as the hold row appearing for it.
        guard !((holdStarted && holdRevealed) || recordLocked) else { return [] }
        var out: [ChatComposerBanner] = []
        if let r = replyingTo {
            out.append(ChatComposerBanner(id: "reply:\(r.id)", style: .reply,
                                          title: "Reply to \(r.authorId == me ? "yourself" : personName(r.authorId))",
                                          detail: replyDetail(r), thumb: replyThumb(r), footnote: nil))
        }
        // A channel post being quoted here (owner 2026-11-06): its channel and words, its picture.
        if let q = quoting, editingMessage == nil {
            out.append(ChatComposerBanner(id: "quote:\(q.token.isEmpty ? q.qid : q.token)", style: .quote, title: "Quote from \(q.card.heading)",
                                          detail: .text(q.card.body),
                                          thumb: q.picture.map { .image($0) } ?? (q.card.image.isEmpty ? nil : .cached(url: q.card.image)),
                                          footnote: nil))
        }
        // Messages from the Forward sheet, waiting for Send (owner 2026-11-15).
        if let f = stagedForward, f.cid == cid, editingMessage == nil {
            out.append(forwardBanner(f))
        }
        if let e = editingMessage {
            out.append(ChatComposerBanner(id: "edit:\(e.id)", style: .edit, title: "Edit Message",
                                          detail: .text(e.text), thumb: nil, footnote: nil))
        }
        // Link-preview draft rides the same slot as the reply preview (reference behaviour).
        if let d = linkDraft, editingMessage == nil {
            out.append(ChatComposerBanner(id: "link:\(d.url.absoluteString)", style: .link, title: d.title,
                                          detail: .text(d.desc), thumb: d.image.map { .image($0) }, footnote: d.host))
        } else if let u = linkLoadingUrl, editingMessage == nil {
            // 2026-09-24 feature-audit: the page is still loading: a spinner in the image slot and
            // the host, replaced by the card when it lands.
            out.append(ChatComposerBanner(id: "link-loading", style: .link, title: u.host ?? u.absoluteString,
                                          detail: .text(""), thumb: .loading, footnote: nil))
        }
        return out
    }

    /// What the bar can ask of the chat. Each one is the exact body the SwiftUI button carried.
    private var composerActions: ChatComposerActions {
        var a = ChatComposerActions()
        a.textChanged = { if $0 != input { AttachDraftCaption.text = "" }; setComposerText($0, fromBar: true) }
        a.live = chrome.composer   // perf audit T1/T3/T6: the bar registers itself for live pushes
        a.caretChanged = { composerCaret = $0 }   // 2026-09-24 decision D-composer-5
        // 2026-09-24 decision D-composer-5: a pasted picture opens the same approval the picker
        // does (one → the photo editor, several → the pager), after the keyboard is down, as "+".
        a.pasteImages = { imgs in
            if sendHeldBack(.sendPhotos, .photos) { return }
            let pick = Array(imgs.prefix(Limits.mediaPerMessage))
            AttachDraftCaption.text = ""
            inputFocused = false
            keyboard.onceHidden {
                if pick.count == 1 { editImage = EditImageWrap(image: pick[0]) }
                else { mediaToApprove = MediaWrap(items: pick.map { ApprovalMedia.image(UUID().uuidString, $0) }) }
            }
        }
        a.focusChanged = { inputFocused = $0 }
        a.barTouched = { composerTouch.last = Date() }
        a.attach = {
            // owner 2026-10-18: an admin turned off both photos/videos and files for me (the admin
            // delete sheet's switches). The server refuses both, so say it here, like voice does.
            if isGroup, let conv = conversation {
                let now = Date().timeIntervalSince1970 * 1000
                if conv.isRestricted(me, .sendPhotos, now: now) && conv.isRestricted(me, .sendFiles, now: now) {
                    restrictedNoticeTitle = "You're restricted in this group"; restrictedNoticeText = "An admin has turned off photos, videos and files for you."
                    voiceRestricted = true
                    return
                }
            }
            // ⛔ WHAT I TYPED GOES WITH THE PHOTO (owner 2026-11-02, as the reference app does): the
            // words become the caption of whatever is picked. Not an edit in progress, and not text
            // too long for one bubble: a caption cannot split, so that stays in the field.
            let typed = input.trimmingCharacters(in: .whitespacesAndNewlines)
            AttachDraftCaption.text = editingMessage == nil && typed.count <= 2500 ? typed : ""
            // ⛔ ONE DISMISSAL, THEN WAIT FOR THE SYSTEM TO SAY IT IS DOWN — owner, 2026-08-25:
            // tapping "+" with the keyboard up made the keyboard and the composer "fight", and the
            // sheet arrived over the mess. The focus flag is the one route to the responder now
            // (the field resigns when it goes false), and the sheet waits for the keyboard's own
            // `didHide` instead of a stopwatch. `onceHidden` fires straight away when the keyboard
            // was never up.
            //
            // ⛔ 2026-10-15, owner: "the attach sheet comes late, check the reference app". Waiting for
            // `didHide` played the two motions one after the other: keyboard all the way down, THEN
            // the sheet. The reference app's source (its attachment menu opener) dismisses the input
            // and, only when the keyboard was up, presents the menu a fixed 0.15 s later, so the menu
            // grows out of "+" while the keyboard is still on its way down: one overlapping motion.
            // Same here. That jitter note above was the old system-sheet presentation; this sheet is
            // our own container presented without a UIKit animation, and it reads where "+" is at
            // the moment it opens.
            let keyboardWasUp = keyboard.height > 0
            inputFocused = false
            if keyboardWasUp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { showAttachPanel = true }
            } else {
                showAttachPanel = true
            }
        }
        a.gif = {
            if sendHeldBack(.sendStickers, .gifs) { return }
            // Same as "+", all the way — owner, 2026-08-25, build 681: "the keyboard goes away, but
            // the composer is still visible while the GIF sheet is opening… close the keyboard and
            // composer first, then open the sheet." The picker used to be presented in the same
            // instant the field resigned, so a modal presentation ran over a keyboard dismissal in
            // the same frames. It waits for the keyboard's own `didHide` now (immediate if the
            // keyboard was never up), exactly as the attach sheet does.
            //
            // ⛔ 2026-10-16, owner: "with the keyboard up, the GIF opens late; '+' is fast". Waiting
            // for `didHide` played keyboard-down and sheet-up one after the other. Now the "+" timing
            // (above, the reference app's): when the keyboard was up the sheet starts 0.15 s into its
            // fall, so the two motions overlap; with no keyboard it opens at once.
            let keyboardWasUp = keyboard.height > 0
            inputFocused = false
            if keyboardWasUp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { showGifPicker = true }
            } else {
                showGifPicker = true
            }
        }
        // The sticker panel's GIF Search (owner 2026-10-31): the panel goes down with the field and
        // the same GIF sheet comes up on its search. Closing it leaves the keyboard down.
        a.gifSearch = {
            if sendHeldBack(.sendStickers, .gifs) { return }
            gifPickerSearching = true
            inputFocused = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { showGifPicker = true }
        }
        // 2026-10-17 sticker keyboard: the panel sends in place (it stays up, as in the reference
        // app); the reply being written goes with the sticker and is then done.
        a.sendSticker = { s in
            if sendHeldBack(.sendStickers, .stickers) { return }
            StickerSend.send(s, cid: cid, replyTo: replyingTo?.id)
            if replyingTo != nil { replyingTo = nil }
        }
        a.sendGif = { g in   // the panel's own GIFs tab (2026-10-17)
            if sendHeldBack(.sendStickers, .gifs) { return }
            sendGif(g)
        }
        // ⛔ 2026-10-19, owner: the photo library "jumps" open from the panel's Create tile, not the
        // native slide. It was presented in the SAME instant the field resigned, so the sheet's rise
        // ran over the panel's fall in the same frames (the GIF button's build 681 report). Now the
        // GIF / "+" timing: 0.15 s into the panel's fall when it was up, at once when it was not.
        a.createSticker = {
            let keyboardWasUp = keyboard.height > 0
            inputFocused = false
            if keyboardWasUp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { StickerCreatorDoor.present() }
            } else {
                StickerCreatorDoor.present()
            }
        }
        // The camera button in the field (2026-10-15), the way the GIF opens: keyboard first.
        a.camera = {
            if sendHeldBack(.sendPhotos, .photos) { return }
            // 2026-10-18, owner: "camera opens late" with the keyboard up. It waited for `didHide`, so
            // keyboard-down and camera-up played one after the other. The "+" / GIF timing now: 0.15 s
            // into the keyboard's fall when it was up, at once when it was not.
            let keyboardWasUp = keyboard.height > 0
            inputFocused = false
            if keyboardWasUp {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { showCamera = true }
            } else {
                showCamera = true
            }
        }
        a.send = { if editingMessage != nil { saveEdit() } else { send() } }
        a.dismissBanner = { style in
            switch style {
            case .reply: withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
            case .quote: withAnimation(.easeInOut(duration: 0.2)) { quoting = nil }
            case .forward: withAnimation(.easeInOut(duration: 0.2)) { stagedForward = nil }
            case .edit: cancelEdit()
            case .link:
                withAnimation(.easeInOut(duration: 0.2)) {
                    // 2026-09-24 feature-audit: the X on the loading card suppresses its link too.
                    suppressedLinkUrl = (linkDraft?.url ?? linkLoadingUrl)?.absoluteString
                    linkDraft = nil
                    linkDetectTask?.cancel()
                    linkLoadingUrl = nil
                }
            }
        }
        a.holdBegan = { beginHoldRecording() }
        a.holdChanged = { updateHoldRecording($0) }
        a.holdEnded = { t, cancelled in endHoldRecording(t, cancelled: cancelled) }
        a.cancelRecording = { cancelRecording() }
        a.sendRecording = { sendRecording() }
        a.togglePreview = { togglePreview() }
        a.pauseOrResumeRecording = { if reviewingNote { resumeRecording() } else { beginPreview() } }
        a.schedulePost = { showSchedulePost = true }
        a.toggleChannelSilent = {
            let on = !ChannelPosting.shared.isSilent(cid)
            ChannelPosting.shared.setSilent(cid, on)
            Haptics.impact(.light)
            ToastNotice.show(on ? "Followers will get your posts without sound."
                                : "Followers will get your posts with sound.")
        }
        a.seekPreview = { seekPreview($0) }
        a.toggleVoiceOnce = {
            // ONE-TIME LISTEN — arming it flashes the little confirmation over the bar.
            voiceViewOnce.toggle()
            if voiceViewOnce {
                withAnimation(.easeOut(duration: 0.2)) { voiceOnceToast = true }
                // Cancel any earlier toast's own dismiss (audit): toggling off then on again inside
                // 1.6s used to leave the FIRST timer standing, hiding the RE-shown toast early.
                voiceOnceDismiss?.cancel()
                let work = DispatchWorkItem { withAnimation(.easeIn(duration: 0.25)) { voiceOnceToast = false } }
                voiceOnceDismiss = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
            }
        }
        return a
    }

    // @-mention autocomplete shown above the input while typing "@" in a group.
    private var mentionPicker: some View {
        VStack(spacing: 0) {
            ForEach(mentionCandidates.prefix(5), id: \.uid) { c in
                Button { insertMention(c.uid, c.name) } label: {
                    HStack(spacing: 10) {
                        AvatarView(name: c.name, photoUrl: conversation?.photos[c.uid], size: 30)
                        Text(c.name).foregroundStyle(.primary).lineLimit(1)
                        VerifiedMark(uid: c.uid, size: 12)
                        Spacer()
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// One send for both GIF routes (the composer's panel and the attach sheet's tile).
    ///
    /// OPTIMISTIC, exactly like a text send (user: "make it like how it works when I send a new
    /// message"). The bubble lands locally the moment you pick — and that local insert is what fires
    /// the send glide to the newest message. GIF was the one send type without an optimistic bubble:
    /// it only appeared on the server echo, which never scrolled.
    private func sendGif(_ gif: GiphyService.Gif) {
        // Demo: as sendPhoto — no local representation for media, so no-op (audit).
        if DemoMode.isDemoConversation(cid) { return }
        let clientId = UUID().uuidString
        // A GIF sent while replying carries the reply and clears the bar, like text/photo/voice.
        // It was the only send path that did neither: the quote was silently dropped and then LEFT
        // IN THE COMPOSER, so the next message you typed was quietly a reply to something you
        // thought you had already answered (owner 2026-08-16).
        let reply = replyingTo.map {
            ReplyRef(id: $0.id, authorId: $0.authorId,
                     text: replyQuoteText($0))
        }
        var pending = Message(localGifUrl: gif.url, width: gif.width, height: gif.height,
                              authorId: me, clientId: clientId, sendState: .sending)
        pending.replyTo = reply
        repo.addPending(pending)
        withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
        Task {
            // Surface failures — the old try? made a failed send look like a dead tap.
            do { try await ChatService.sendGif(cid: cid, url: gif.url, width: gif.width, height: gif.height, replyTo: reply, clientId: clientId, group: isGroup ? groupMembers : nil) }
            catch { await MainActor.run { repo.markFailed(clientId: clientId); sendError = "Couldn't send the GIF. Check your connection and try again." } }
        }
    }

    // Hold-to-record (standard hold-to-record, our own code on the AudioRecorder engine):
    //   • press & hold the mic  → recording starts instantly (session is pre-warmed)
    //   • slide LEFT past the threshold, release → cancel (discard)
    //   • slide UP into the lock target → hands-free lock (finger can lift; bar takes over)
    //   • release without cancel/lock → send
    // Rubber-banded drag + haptics at each threshold. A quick tap (too short) flashes the hint.
    private static let cancelThreshold: CGFloat = 80
    private static let lockThreshold: CGFloat = 88
    private func beginHoldRecording() {
        guard !holdStarted, !recordLocked else { return }
        // ⛔ NOT IN THE MOMENT AFTER A SEND. Sending clears the input, so `hasText` goes false and
        // the mic cross-fades up into the slot the send button just vacated, over 0.25s. A second
        // tap of a double-tap on Send lands in that fade, hits the mic's hold recogniser, and a
        // quick release LOCKS the user into a recording bar they never asked for.
        //
        // Theirs has a named constant for exactly this and refuses the voice gesture outright for
        // two seconds after a send. Same rule, same reason: within that window a tap on this spot
        // was aimed at the button that used to be here.
        guard Date().timeIntervalSince(lastSendAt) > 2 else { return }
        // A live call OWNS the microphone. CallKit holds the audio session in manual mode and WebRTC has
        // the mic hot, so starting a recording here would either capture nothing or fight the call for the
        // session - and the user would only find out afterwards, from a silent voice note. Say so instead.
        // 2026-09-24 feature-audit: a live GROUP call too (`VoiceAudio.callActive`'s other half); only
        // the 1:1 call was checked, so a hold during a group call fought it for the microphone.
        if (CallService.shared.state != .idle && CallService.shared.state != .ended)
            || GroupCallService.shared.isActive {
            recordingBlockedByCall = true
            return
        }
        // 2026-09-24 feature-audit: a member an admin restricted from voice messages cannot start one.
        // The server refuses the send (`sendVoice`), so the whole recording was futile, then a red mark.
        if sendHeldBack(.sendVoice, .voice) { return }   // owner 2026-10-18 / 2026-10-19
        // Permission already DENIED: don't flip into the recording UI (nothing would be captured —
        // the bar ran with a frozen 0:00). Point the user at Settings instead. A first-ever hold
        // (undetermined) still falls through to requestAndStart(), which shows the system prompt.
        if AVAudioApplication.shared.recordPermission == .denied {
            micDenied = true
            return
        }
        holdStarted = true
        holdBeganAt = Date()
        holdRevealed = false
        // ⛔ 0.2, THEIRS EXACTLY — his report, 2026-08-27: "when I long press to record, it is late;
        // the reference is fast". Read from their `checkPermissionsAndStartRecordingVoiceMessage`,
        // which does the identical thing for the identical reason:
        //
        //     // Delay showing the voice memo UI for N ms to avoid a jarring transition
        //     // when you just tap and don't hold.
        //     DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { … showVoiceMemoUI() }
        //
        // Ours waited 0.5, two and a half times as long, and that wait IS the lateness he feels: the
        // capture itself already runs from touch-down, so nothing about the audio changes here — only
        // how long the screen says nothing while it does.
        //
        // ⚠️ THIS IS NOT THE TAP-VERSUS-HOLD THRESHOLD, and that one is untouched at 0.5s. They are
        // two different clocks that happened to share a number: this one decides when the UI APPEARS,
        // and the one in `endHoldRecording` decides whether a release SENDS. His 2026-08-23 order
        // ("make the holder bit late so when i tap hands-free the recorder will not think it's hold
        // to record") is about the second, and lowering the first cannot make a quick tap send a
        // note. The reference keeps them apart the same way — their reveal is 0.2 and their minimum
        // voice message is a full second.
        let began = holdBeganAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            guard holdBeganAt == began, holdStarted, !recordLocked else { return }
            withAnimation(.easeOut(duration: 0.15)) { holdRevealed = true }
        }
        // ⚠️ BEFORE `requestAndStart()`, NOT AFTER — and the order is the fix, not a tidy-up.
        //
        // The opt-in that keeps haptics alive during a take is applied as the session is configured,
        // which happens INSIDE the call below. On the very first recording of a launch there is no
        // configured session yet, so a tap fired after that line is racing the mic going live and
        // loses often enough to read as "sometimes". Fired here it is unconditional: the session is
        // not recording yet, so nothing can mute it. Every later tap is covered by the opt-in.
        // See `AudioRecorder.allowHapticsWhileRecording`.
        impact(.medium)
        // The first-ever "Don't Allow" gets the same Settings alert as a later hold.
        recorder.onPermissionRefused = { micDenied = true }
        recorder.requestAndStart()
    }

    private func updateHoldRecording(_ t: CGSize) {
        guard holdStarted, !recordLocked else { return }
        // A finger that SLIDES is holding, whatever the clock says — reveal at once so the
        // cancel/lock affordances exist where the drag is going.
        if !holdRevealed, abs(t.width) > 10 || abs(t.height) > 10 { holdRevealed = true }
        recordDrag = t
        chrome.composer.bar?.liveDrag(t)   // perf audit T3: the bar follows the finger; this view does not redraw
        let armed = clampedDrag.width < -Self.cancelThreshold
        if armed != recordCancelArmed { recordCancelArmed = armed; impact(.soft) }
        if clampedDrag.height < -Self.lockThreshold { lockRecording() }
    }

    private func endHoldRecording(_ t: CGSize, cancelled: Bool) {
        guard holdStarted, !recordLocked else { return }   // locked = keep going, the bar owns it
        if cancelled || recordCancelArmed {
            cancelRecording()
        // ⚠️ 0.5s, NOT 0.30 (owner, 2026-08-23: "make the holder bit late so when i tap hands-free the
        // recorder will not think it's hold to record"). His taps landed a hair over 0.30, so the
        // gesture read as a short hold — and a short hold SENDS, the opposite of what he meant.
        //
        // Nothing is lost by being generous: a hold under 1.0s cannot produce a note at all
        // (AudioRecorder.finish's floor), so every gesture this widens was going to be discarded as
        // too short anyway. It lands hands-free now instead of in the bin. 0.5 is also Apple's own
        // long-press threshold, so it matches what a finger expects a press to mean.
        //
        // The 10pt movement guard stays: a tap that travels is a drag toward lock or cancel.
        } else if Date().timeIntervalSince(holdBeganAt) < 0.5, abs(t.width) < 10, abs(t.height) < 10,
                  AVAudioApplication.shared.recordPermission == .granted {
            // ^ Permission GRANTED, deliberately NOT `recorder.isRecording`: a cold-started
            // recorder assembles itself asynchronously, so `isRecording` can still be false the
            // instant a real tap's finger lifts — that stricter guard read warm-up as "nothing
            // recording" and flashed the hint (his "sometimes forgets, tap again works" report).
            // With permission granted the recording IS coming, a beat behind the finger, and the
            // locked bar picks it up. A first-ever tap that lands on the permission prompt still
            // falls through to the hint: not granted yet, nothing to lock.
            // TAP TO RECORD HANDS-FREE — his order, and deliberately OUR OWN invention: the standard
            // messengers all flash a "hold to record" hint here (checked against their
            // apps 2026-08-11, in the voice research pass). Recording already started at touch-down,
            // so a quick clean tap simply keeps it running and jumps straight to the locked bar —
            // same destination as slide-to-lock, with no finger held. Measured by WALL CLOCK from
            // touch-down, not `recorder.elapsed`: on a cold audio session record() can lag behind
            // the finger, and a real tap would have read as elapsed 0 and fallen into the hint.
            lockRecording()
        } else if recorder.elapsed < 1.0 {
            // Match AudioRecorder.finish()'s 1.0s floor EXACTLY — a hold under 1s can't produce a note
            // (finish returns nil), so treat it as an accidental tap here instead of "sending" nothing.
            cancelRecording(); flashHoldHint()             // too short → discard + "hold to record"
        } else {
            sendRecording()
        }
    }

    /// ⛔ THE REFERENCE APP'S OWN TWO SPRINGS, READ FROM ITS SOURCE — ported on his order 2026-08-24
    /// after asking for their numbers rather than for an eyeball match.
    ///
    /// Their input toolbar states exactly two, and which one is used says what is moving:
    ///
    ///   controls   duration 0.25, springDamping 0.645, springResponse 0.25
    ///   height     duration 0.25, springDamping 0.9,   springResponse 0.3
    ///
    /// UIKit's `springDamping`/`springResponse` are SwiftUI's `dampingFraction`/`response`, so these
    /// are the same curves rather than an approximation of them.
    ///
    /// ⚠️ THE POINT IS THAT THERE IS ONE OF EACH, NOT WHAT THE NUMBERS ARE. Every control they hide
    /// or show in a single moment is added to ONE `UIViewPropertyAnimator` and started once, so the
    /// send button, the mic and the text field cannot arrive at different times. The lock used to run
    /// three curves at once here — a 0.3/0.7 spring at the call site, a 0.34/0.86 spring on the
    /// composer, and two easeOut 0.25s for keyboard and focus on the same subtree. Copying their
    /// damping into that would have changed nothing; having one curve is the fix.
    private static let refControlSpring: Animation = .spring(response: 0.25, dampingFraction: 0.645)
    /// Reserved for anything that changes this bar's HEIGHT. Nothing does today — both composer
    /// states are 40 — but their split is kept so a future height change uses the stiffer one.
    private static let refHeightSpring: Animation = .spring(response: 0.3, dampingFraction: 0.9)

    /// Pause: close the current stretch and show the review. NOT one-way any more — the red mic on
    /// the review bar records the next stretch, and send stitches them into one note.
    private func beginPreview() {
        Task {
            guard let (url, _, wf) = await recorder.pauseForReview() else {
                // Nothing recorded at all (or the stitch failed and the recorder cleaned up):
                // a cancel rather than an empty bar.
                DiagLog.add("VOICEDRAFT# review failed cid=\(cid)")
                cancelRecording()
                return
            }
            reviewingNote = true
            previewURL = url
            previewWaveform = wf
            previewProgress = 0
            impact(.light)
            // ⛔ WARM IT NOW, NOT ON THE TAP — owner, 2026-08-24: "when i click play is not realtime,
            // is playing late". Nothing was slow about playback itself; the FIRST tap was paying for
            // three things before a sample could leave. Building an AVAudioPlayer opens and parses the
            // file, `prepareToPlay` allocates its buffers, and `setCategory` + `setActive` reconfigure
            // the audio route — and that last pair is the expensive one, blocking the main thread for
            // as long as the route takes to change.
            //
            // All of it is known the moment the review appears, so it happens here and the tap is left
            // with `play()`, which starts immediately. `startPreviewPlayback` still does the same work
            // behind a nil check, so a tap that somehow arrives first is correct, only slower.
            warmPreviewPlayback(url)
            // ⚠️ NO autoplay. The reference parks the pill with a play triangle waiting; hearing it
            // is a choice, and with Resume on the bar an unasked-for playback would talk over the
            // person deciding whether to keep going.
        }
    }

    /// The review bar's red mic: carry on recording where the pause left off (a new stretch).
    private func resumeRecording() {
        // 2026-09-24 feature-audit: "keep recording" from the review bar asks the same call question as
        // the hold (a call may have started while the note sat on the review bar).
        if (CallService.shared.state != .idle && CallService.shared.state != .ended)
            || GroupCallService.shared.isActive {
            recordingBlockedByCall = true
            return
        }
        stopPreviewPlayback()   // clears reviewingNote + the preview player; segment files stay with the recorder
        recorder.resume()
    }

    private func togglePreview() {
        if previewPlaying { previewPlayer?.pause(); previewPlaying = false; stopPreviewTicker() }
        else { startPreviewPlayback() }
    }

    /// Drag or tap on the review waveform: move the playhead anywhere, playing or paused. Works
    /// before the first play too — startPreviewPlayback builds the player lazily and AVAudioPlayer
    /// honours a currentTime set while paused.
    private func seekPreview(_ pct: Double) {
        if previewPlayer == nil, let url = previewURL {
            previewPlayer = try? AVAudioPlayer(contentsOf: url)
            previewPlayer?.prepareToPlay()
        }
        guard let p = previewPlayer else { return }
        let clamped = max(0, min(1, pct))
        p.currentTime = clamped * p.duration
        previewProgress = clamped
    }

    /// Drives the review waveform. 20Hz, and only while the preview is actually running — the same rate
    /// the playback engine uses, so the two look identical in motion.
    private func startPreviewTicker() {
        previewTimer?.invalidate()
        // .common mode via the add below — a .default timer starves while a finger tracks the
        // chat's scroll, freezing the review progress mid-listen (same fix as the engine's tick).
        let t = Timer(timeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let p = previewPlayer else { return }
                if p.isPlaying {
                    previewProgress = p.duration > 0 ? p.currentTime / p.duration : 0
                } else {
                    // Ran to the end. Park it back at the start so pressing play hears it again from
                    // the top, which is what a person checking their own note wants.
                    previewPlaying = false
                    previewProgress = 0
                    p.currentTime = 0
                    stopPreviewTicker()
                }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        previewTimer = t
    }

    private func stopPreviewTicker() {
        previewTimer?.invalidate(); previewTimer = nil
    }

    /// Everything the first tap on play used to pay for, done while the review is appearing instead.
    ///
    /// Called from `beginPreview`. Safe to call more than once: the player is built only when there
    /// isn't one, and the session is touched only when it is not already set (see below).
    ///
    /// ⚠️ THE SESSION IS THE SLOW HALF, not the file. Changing the category and activating the session
    /// blocks the caller while the route actually changes, which is why the delay was audible on the
    /// first tap and gone on the second.
    private func warmPreviewPlayback(_ url: URL) {
        if previewPlayer == nil {
            previewPlayer = try? AVAudioPlayer(contentsOf: url)
            previewPlayer?.prepareToPlay()
        }
        // The recorder leaves the session on .playAndRecord, which plays through the EARPIECE on some
        // handsets — a note you cannot hear reads as a note that did not record. Force the speaker
        // for the listen-back, then let the recorder re-warm its own session afterwards.
        //
        // ⛔ ONLY WHEN THE SESSION IS NOT ALREADY SET (owner 2026-10-22: "play takes too long", also
        // after pause). His own VOICE# lines answered it: warm=true, play()=~22ms, but setup=~400ms on
        // EVERY play after a pause. Setting the same category and activating an active session again
        // is not free; it renegotiated the route on each tap. The recorder already leaves exactly this
        // category, so normally nothing runs here. If the session was dropped, `play()` activates it.
        let session = AVAudioSession.sharedInstance()
        if session.category != .playAndRecord || session.mode != .default
            || !session.categoryOptions.contains(.defaultToSpeaker) {
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .duckOthers])
            try? session.setActive(true)
        }
    }

    private func startPreviewPlayback() {
        guard let url = previewURL else { return }
        // ⚠️ MEASURING (owner 2026-10-15: "play on the recorded note takes time"). The player and the
        // session are already warmed when the review appears, the way the reference app does it, so
        // the delay is not the known one. One VOICE# line per tap says which part it is: setup still
        // running on the tap, `play()` itself blocking, the route, or silence at the start of the
        // recording that only sounds like a delay. Remove once the device log has answered.
        let t0 = Date()
        let wasWarm = previewPlayer != nil
        // Normally a no-op by now — `beginPreview` warmed both the player and the session as the
        // review appeared. It stays here so a play that somehow lands first still works.
        warmPreviewPlayback(url)
        let t1 = Date()
        previewPlaying = previewPlayer?.play() ?? false
        let t2 = Date()
        if previewPlaying { startPreviewTicker() }
        let route = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ",")
        let bars = previewWaveform
        let quietBars = bars.firstIndex(where: { $0 > 6 }) ?? bars.count
        let dur = previewPlayer?.duration ?? 0
        let leadSilence = bars.isEmpty ? 0 : dur * Double(quietBars) / Double(bars.count)
        DiagLog.add("VOICE# play warm=\(wasWarm) setup=\(Int(t1.timeIntervalSince(t0) * 1000))ms play()=\(Int(t2.timeIntervalSince(t1) * 1000))ms ok=\(previewPlaying) at=\(String(format: "%.2f", previewPlayer?.currentTime ?? 0))s dur=\(String(format: "%.2f", dur))s route=\(route) leadSilence=\(String(format: "%.2f", leadSilence))s bars=\(bars.prefix(8).map(String.init).joined(separator: "/"))")
        DiagUpload.flag()
    }

    private func stopPreviewPlayback() {
        stopPreviewTicker()
        previewPlayer?.stop()
        previewPlayer = nil
        previewPlaying = false
        previewURL = nil
        previewDecibels = []
        previewWaveform = []
        previewProgress = 0
        reviewingNote = false
    }

    private func lockRecording() {
        holdStarted = false
        recordCancelArmed = false
        impact(.medium)   // lock
        // The same spring the composer uses for `recordLocked`, not a second one. These were 0.3/0.7
        // here and 0.34/0.86 there, so the drag settling and the bar changing over were two curves
        // running on one gesture — close enough to look intentional and far enough apart to read as
        // slack. `recordDrag` needs the call site because it is not keyed to a value modifier.
        withAnimation(Self.refControlSpring) {
            recordLocked = true
            recordDrag = .zero
        }
    }
    private func cancelRecording() {
        stopPreviewPlayback()   // before recorder.cancel(), which deletes the file underneath it
        recorder.cancel()
        AudioRecorder.discardDraft(cid)   // a binned note takes its parked draft with it
        notify(.warning)
        resetRecordingState()
    }

    /// Leaving the chat (or the app) with a locked session: stop, move the note to its per-chat
    /// draft on disk, and clear the bar. The next appearance of this chat adopts it back.
    private func parkRecordingDraft() {
        stopPreviewPlayback()
        recorder.parkDraft(cid: cid)
        resetRecordingState()
    }
    private func sendRecording() {
        // ⛔ THE ONE-SECOND FLOOR APPLIES HERE TOO. `finish()` refuses anything shorter and returns
        // nil, and `stopAndSendAudio` then returns at its own guard — so this path gave a send
        // haptic, closed the bar, and produced NO message, no error and no hint.
        //
        // The hold path has always checked this and shown the "hold to record" hint. The locked path
        // never did, and locking is exactly where it bites: tap the mic to go hands-free and tap
        // Send straight away and the note is gone with the app behaving as though it sent. Same
        // refusal, same hint, so the two ways of recording answer the same way.
        guard recorder.elapsed >= 1.0 else {
            cancelRecording()
            flashHoldHint()
            return
        }
        // Sending from the review bar must not leave the note playing over the send. The bytes are
        // read by `finish()` inside stopAndSendAudio, which knows to use the finalized file.
        // 2026-09-24 feature-audit: the waveform the person REVIEWED (sampled from that same file),
        // captured before stopPreviewPlayback clears it; empty when the note was never reviewed.
        let reviewedBars = reviewingNote ? SampledWaveform.storedBars(for: previewDecibels, count: 40) : []
        stopPreviewPlayback()
        // ⚠️ CAPTURED BEFORE resetRecordingState, which clears the flag — the Task below races the
        // reset, and reading the @State inside it sent every one-time note as ordinary.
        let once = voiceViewOnce
        sendTick &+= 1   // as a text send: the list holds still while the bar shrinks
        Task { await stopAndSendAudio(viewOnce: once, reviewedBars: reviewedBars) }
        impact(.light)
        resetRecordingState()
    }
    private func resetRecordingState() {
        withAnimation { recordLocked = false; recordDrag = .zero; recordCancelArmed = false; holdStarted = false }
        voiceViewOnce = false   // the "1" arms ONE note; the next recording starts ordinary
    }
    private func flashHoldHint() {
        withAnimation(.easeOut(duration: 0.2)) { holdHint = true }
        // Cancel any earlier flash's own dismiss (audit): back-to-back accidental taps used to leave
        // the FIRST timer standing, which could hide the hint from the SECOND flash early.
        holdHintDismiss?.cancel()
        let work = DispatchWorkItem { withAnimation(.easeIn(duration: 0.25)) { holdHint = false } }
        holdHintDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }
    // Through the shared, kept-warm generators. These used to build a generator, fire it and drop
    // it, which is the pattern Apple's documentation warns against: the engine is asleep, waking it
    // costs tens of milliseconds, and on a busy frame the tap is dropped outright. See Haptics.swift
    // for why that matters more than a sound does.
    private func impact(_ s: UIImpactFeedbackGenerator.FeedbackStyle) { Haptics.impact(s) }
    private func notify(_ t: UINotificationFeedbackGenerator.FeedbackType) { Haptics.notify(t) }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t); return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 2026-09-24 feature-audit: `reviewedBars` is the file-sampled waveform the review strip drew;
    /// when present it is what ships, so the reviewed shape and the sent shape are the same.
    private func stopAndSendAudio(viewOnce: Bool = false, reviewedBars: [Int] = []) async {
        // If finish() returns nil at the boundary (elapsed vs live currentTime can differ ~0.05s),
        // still tear down cleanly so the recording UI never gets stuck. Keep replyingTo though:
        // a dropped too-short note must not destroy the reply target — the user just retries.
        // The draft folder goes either way: on success the note leaves as a message; on a nil
        // finish the segment files are already cleaned and stale meta must not resurrect them.
        defer { AudioRecorder.discardDraft(cid) }
        guard let (data, dur, meteredWf) = await recorder.finish() else { return }
        // Demo: as sendPhoto — no local representation for media, so no-op. The recording session
        // has already been torn down cleanly above; there is simply nothing left to send (audit).
        if DemoMode.isDemoConversation(cid) { return }
        let wf = reviewedBars.isEmpty ? meteredWf : reviewedBars
        // Optimistic: show the voice bubble INSTANTLY (springs in, playable from the local
        // recording), then reconcile when the upload echoes back — no dead lag on release.
        let clientId = UUID().uuidString
        // Bug 1: a voice note recorded while replying must carry the reply (works for photo/voice
        // targets too), and the reply bar must clear after sending.
        let reply = replyingTo.map {
            ReplyRef(id: $0.id, authorId: $0.authorId,
                     text: replyQuoteText($0))
        }
        await MainActor.run {
            // The optimistic bubble must carry the quote too — without it the voice reply
            // looked quote-less until the server echo reconciled (read as "reply didn't work").
            var pending = Message(localAudioData: data, duration: dur, waveform: viewOnce ? [] : wf,
                                  authorId: me, clientId: clientId, sendState: .sending)
            // The bytes go to a file as well as into the bubble, so a failure that outlives the app
            // still has something to retry with. See AudioRecorder.parkInFlight.
            pending.localMediaURL = AudioRecorder.parkInFlight(data, clientId: clientId)
            pending.replyTo = reply
            pending.viewOnce = viewOnce   // the optimistic bubble draws the pill, not the player
            repo.addPending(pending)
            withAnimation(.easeInOut(duration: 0.2)) { replyingTo = nil }
        }
        do {
            // ⛔ THE WIRE COPY WITHHOLDS THE SHAPE TOO. The local bubble is built with
            // `waveform: viewOnce ? [] : wf` — so the sender is shown a plain pill and reasonably
            // concludes the envelope was not sent — and this line sent the full forty bars anyway,
            // where they persist in the document after the note has been burned. Either both hold it
            // back or neither does.
            try await ChatService.sendAudio(cid: cid, data: data, duration: dur, waveform: viewOnce ? [] : wf, replyTo: reply, clientId: clientId, group: isGroup ? groupMembers : nil, viewOnce: viewOnce)
            AudioRecorder.dropInFlight(clientId: clientId)   // it landed; the spare copy has no job left
        }
        catch {
            // ⛔ QUEUED, NOT JUST MARKED RED. A text that fails on weak signal resends itself on the
            // next launch; a voice note used to sit there waiting for somebody to notice a red mark
            // and tap it. The one that took effort to record was the one that needed the tap.
            //
            // The bytes are already parked on disk under this clientId, so the queue only records
            // that they are owed a send. The red bubble stays either way — retrying by hand still
            // works, this just means nobody HAS to.
            // 2026-09-24 feature-audit: `viewOnce` rides the queue entry, so a re-drive stays one-time.
            SendQueue.addAudio(clientId: clientId, cid: cid, duration: dur, waveform: viewOnce ? [] : wf,
                               reply: reply, ts: Date().timeIntervalSince1970, viewOnce: viewOnce)
            // 2026-09-24 decision D-composer-2: a rule refusal is not re-driven at every launch.
            if SendQueue.isPermanentRefusal(error) {
                SendQueue.markRefused(clientId: clientId)
                noteRefused(clientId: clientId)   // owner 2026-10-21
            }
            // 2026-09-24 feature-audit: the same alert the other attachments show (the album's
            // wording); a voice note used to fail with only the red mark.
            await MainActor.run {
                repo.markFailed(clientId: clientId)
                sendError = "Couldn't send. \(error.localizedDescription)"
            }
        }
    }

    private func sendCaptured(_ data: Data) async {
        await sendPhoto(data)
    }
}

// Device-local record of consumed view-once photos (enforced on-device too: once opened, the
// bubble flips to "Viewed" and can never be reopened here).
enum ViewedOnce {
    private static let key = "viewedOnceMessageIds"
    /// owner audit 2026-10-06 chat #45: an in-memory mirror of the stored list. `contains` runs per
    /// view-once row on every signature and row-model build, and each call read and bridged the whole
    /// stored array (up to 500 ids). Only `mark` below writes the key, so the mirror cannot go stale.
    /// Locked because the voice view and the row builders may ask from different threads.
    private static let lock = NSLock()
    private static var mirror: Set<String>?
    static func contains(_ id: String) -> Bool {
        lock.withLock {
            if let m = mirror { return m.contains(id) }
            let m = Set(UserDefaults.standard.stringArray(forKey: key) ?? [])
            mirror = m
            return m.contains(id)
        }
    }
    /// The viewer really had the picture. Memory only: it answers for the viewer open right now.
    private static var shown = Set<String>()
    static func noteShown(_ id: String) { _ = lock.withLock { shown.insert(id) } }
    static func wasShown(_ id: String) -> Bool { lock.withLock { shown.contains(id) } }
    static func unmark(_ id: String) {
        lock.withLock {
            var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
            ids.removeAll { $0 == id }
            UserDefaults.standard.set(ids, forKey: key)
            mirror = Set(ids)
        }
    }
    static func mark(_ id: String) {
        lock.withLock {
            var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
            guard !ids.contains(id) else { return }
            ids.append(id)
            if ids.count > 500 { ids.removeFirst(ids.count - 500) }   // bounded
            UserDefaults.standard.set(ids, forKey: key)
            mirror = Set(ids)
        }
    }

    /// The server burn for a view-once photo (`consumeOnceImage`: deletes the file and strips the
    /// message). Called by the viewer the moment the picture is in hand, so the one view is spent
    /// on the server while it is happening rather than when the viewer closes (owner,
    /// 2026-09-30). Safe to call twice; the function refuses the author and groups.
    static func burnImage(cid: String, messageId: String) {
        Functions.functions(region: "me-central1").httpsCallable("consumeOnceImage")
            .call(["cid": cid, "messageId": messageId]) { _, _ in }
    }
}

struct CallBarPerson: Equatable {
    let uid: String
    let name: String
    let photo: String?
    let mic: Bool
}

/// ⛔ THE LIVE CALL BAR, IN THE PIN BAR'S PLACE (owner 2026-10-20, with a screenshot): the faces of
/// the people in the call, the group's name with who is in it under it, and a green Join, in the
/// same glass capsule the pin bar wears. Shown while a call runs and I am not in it, connecting to
/// it, or waiting at its door (audit M-016); otherwise the pins. Its own small view so it can watch
/// the group service (the thread does not).
private struct CallBarOrPin<Pin: View>: View {
    @ObservedObject private var service = GroupCallService.shared
    let showCall: Bool
    let title: String
    let video: Bool
    let people: [CallBarPerson]
    let onJoin: () -> Void
    @ViewBuilder let pin: () -> Pin

    private var callShown: Bool {
        showCall && !service.isActive && !service.connecting && !service.waitingForApproval
    }

    var body: some View {
        if callShown { bar.transition(.move(edge: .top).combined(with: .opacity)) } else { pin() }
    }

    /// "Video Chat" / "Voice Chat" over "4 participants" (owner 2026-10-20, with his picture).
    private var heading: String { video ? "Video Chat" : "Voice Chat" }
    private var subtitle: String {
        switch people.count {
        case 0: return "Live now"
        case 1: return "1 participant"
        default: return "\(people.count) participants"
        }
    }

    private var bar: some View {
        Button(action: onJoin) {
            HStack(spacing: 10) {
                faces
                VStack(alignment: .leading, spacing: 1) {
                    Text(heading).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                // Fariin blue, the one action colour (owner 2026-10-28; was green).
                Text("JOIN")
                    .font(.subheadline.weight(.bold)).foregroundStyle(Color.onFariinAction)
                    .padding(.horizontal, 16).frame(minHeight: 32)
                    .background(Capsule().fill(Color.fariinAction))
            }
            .padding(.leading, 10).padding(.trailing, 8).padding(.vertical, 4)
            .frame(minHeight: 52)
            .liquidGlass(RoundedRectangle(cornerRadius: 26, style: .continuous), interactive: true)
            .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.top, 6).padding(.bottom, 2)
        .accessibilityLabel("\(heading) in \(title), \(subtitle). Join")
    }

    /// Up to three photos, overlapping (no ring, no mic dot, owner 2026-10-28); the call icon while
    /// the list is not in yet.
    @ViewBuilder private var faces: some View {
        if people.isEmpty {
            Image(systemName: video ? "video.fill" : "phone.fill")
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(Circle().fill(Color.green))
        } else {
            HStack(spacing: -10) {
                ForEach(Array(people.prefix(3).enumerated()), id: \.element.uid) { i, p in
                    // Just the photo (owner 2026-10-28): no dark ring round it, no green mic dot.
                    AvatarView(name: p.name, photoUrl: p.photo, size: 34)
                        .zIndex(Double(3 - i))
                }
            }
        }
    }
}

// Selection wrapper: in select mode a circular checkmark slides in on the LEADING edge
// (aligned to the row), the bubble's own gestures are disabled, the whole row toggles on tap, and a
// selected row gets a soft highlight. Off select mode, the row is untouched.
/// THE ONE LOOK FOR EVERY CENTRED IN-CHAT NOTICE — the day separator ("Today"), the "X pinned …"
/// notice and system rows. They had drifted apart: the day pill was primary text on frosted material
/// while the others were secondary grey on a flat received-bubble tint, so two pills a few lines
/// apart read as two different things (user screenshot, "make it the same, no difference"). One
/// modifier now owns the look, which is also what stops it drifting again.
struct ChatNoticePill: ViewModifier {
    /// ⛔ THE SAME SURFACE AN INCOMING BUBBLE WEARS — owner, 2026-08-24: the Today badge, the pin
    /// notice and the disappearing-message badge "must be like bubble color… the bubble now adapts
    /// to the background, make it like how bubble color is used".
    ///
    /// It is also what the reference app does, and by the same mechanism rather than by an eyeball
    /// match: `CVComponentDateHeader` overrides `wallpaperBlurView(componentView:)` and returns a
    /// `CVWallpaperBlurView`, the identical class their message bubbles use. Their date pill is not
    /// styled to resemble a bubble; it IS one, minus the text colour.
    ///
    /// So this goes through `ReceivedBubbleSurface` and `Theme.bubbleRim` like every incoming
    /// bubble: a slice of the blurred wallpaper with the hairline rim on a wallpaper, and the flat
    /// received colour without one. Every badge in the chat routes through this one modifier — the
    /// day separator, the pin notice, the system rows and the composer's toasts — so they cannot
    /// drift apart from the bubbles or from each other.
    ///
    /// ⚠️ NOT `.ultraThinMaterial`, WHICH IS WHAT THIS WAS. A material samples live and comes out a
    /// different colour from the bubble beside it, which is the mismatch in his screenshot: grey
    /// pills on a blue-tinted wall of bubbles. The slice is the same picture the bubbles read from,
    /// so a pill and the bubble above it are cut from one image.
    let dark: Bool
    let onWallpaper: Bool
    let blur: WallpaperBlurState?

    func body(content: Content) -> some View {
        content
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background { ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: blur) }
            .clipShape(Capsule())
            .overlay {
                if onWallpaper {
                    Capsule().strokeBorder(Theme.bubbleRim(dark), lineWidth: Theme.bubbleRimWidth)
                        .allowsHitTesting(false)
                } else {
                    // The old hairline, kept for the no-wallpaper case it was designed against.
                    Capsule().stroke(.white.opacity(0.06), lineWidth: 0.5)
                }
            }
    }
}

// The empty-chat lock notice. Same family as ChatNoticePill — translucent, centred, hairline edge —
// but a rounded rect instead of a capsule: this text wraps to three lines, and a capsule drawn around
// three lines reads as a lozenge rather than a pill.
struct EmptyChatNotice: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.caption)
            .multilineTextAlignment(.center)
            .foregroundStyle(.primary)
            .frame(maxWidth: 280)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(.white.opacity(0.06), lineWidth: 0.5))
            .padding(.horizontal, 24)
    }
}

/// The selection mode's bottom bar: a real `UIToolbar`, which is what theirs is.
///
/// ⛔ NOT GLASS CIRCLES. This was three SwiftUI `liquidGlass` shapes — a red trash circle, an
/// "N Selected" capsule and a forward circle. Their `MessageActionsToolbar` in `.selection` mode is
/// a `UIToolbar` whose items are `[delete, flexibleSpace, label, flexibleSpace, forward]`, and on
/// iOS 26 that means the system's own bar treatment rather than one drawn to look like it.
///
/// The label is a disabled `UIBarButtonItem` with a custom view, exactly as theirs is, so the bar's
/// own layout centres it between the two flexible spaces instead of a hand-tuned padding.
struct SelectionToolbar: UIViewRepresentable {
    var count: Int
    var deleteEnabled: Bool
    var forwardEnabled: Bool
    var showsDelete = true
    var onDelete: () -> Void
    var onForward: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    /// ⚠️ `NSObject`, not a plain class: `#selector` needs an Objective-C-visible target, and `@objc`
    /// members are only allowed on a type that reaches the runtime.
    final class Coordinator: NSObject {
        var parent: SelectionToolbar
        let label = UILabel()
        init(_ parent: SelectionToolbar) { self.parent = parent }
        // Read at tap time, never captured, so a re-render that only produced new closures does not
        // have to rebuild the items.
        @objc func delete() { parent.onDelete() }
        @objc func forward() { parent.onForward() }
    }

    func makeUIView(context: Context) -> UIToolbar {
        let bar = UIToolbar()
        // ⚠️ THE SYSTEM'S OWN BACKGROUND IS THE POINT. Clearing it would leave a UIToolbar drawn to
        // look like the glass shapes this replaced, which is the thing being removed. Theirs only
        // clears the SHADOW, and only below iOS 26 — from 26 the bar draws its own glass edge and an
        // override fights it.
        if #available(iOS 26, *) {} else { bar.setShadowImage(UIImage(), forToolbarPosition: .any) }

        let c = context.coordinator
        c.label.textAlignment = .center
        c.label.textColor = .label
        if #available(iOS 26, *) {
            c.label.font = UIFont.preferredFont(forTextStyle: .headline)
        } else {
            c.label.font = UIFont.preferredFont(forTextStyle: .body)
        }

        let trash = UIBarButtonItem(image: UIImage(systemName: "trash"),
                                    style: .plain, target: c, action: #selector(Coordinator.delete))
        trash.tintColor = .systemRed
        trash.accessibilityLabel = "Delete"   // audit: an icon-only bar button had nothing for VoiceOver
        let fwd = UIBarButtonItem(image: UIImage(systemName: "arrowshape.turn.up.right"),
                                  style: .plain, target: c, action: #selector(Coordinator.forward))
        fwd.accessibilityLabel = "Forward"   // audit: an icon-only bar button had nothing for VoiceOver
        let labelItem = UIBarButtonItem(customView: c.label)
        // Enabled so the text is drawn at full strength (owner 2026-10-21: "looks small", the
        // disabled item was a dim capsule hugging its text). Still not a control: the label takes no
        // touches. Apple's 44 pt height, 16 pt each side (see `updateUIView`).
        c.label.isUserInteractionEnabled = false
        bar.items = [trash, .flexibleSpace(), labelItem, .flexibleSpace(), fwd]
        return bar
    }

    func updateUIView(_ bar: UIToolbar, context: Context) {
        context.coordinator.parent = self
        // Their `MESSAGE_ACTIONS_TOOLBAR_CAPTION_%d`, rebuilt on every selection change the same way
        // `updateContent()` rebuilds theirs.
        context.coordinator.label.text = "\(count) selected"
        context.coordinator.label.sizeToFit()
        let fit = context.coordinator.label.bounds.size
        context.coordinator.label.frame.size = CGSize(width: ceil(fit.width) + 32, height: max(44, ceil(fit.height)))
        bar.items?.first?.isEnabled = deleteEnabled
        bar.items?.first?.isHidden = !showsDelete
        // A forced red kept a disabled trash looking live (2026-09-27); let the bar dim it when off.
        bar.items?.first?.tintColor = deleteEnabled ? .systemRed : nil
        bar.items?.last?.isEnabled = forwardEnabled
    }
}

/// The selection lane for the rows that are still drawn by SwiftUI (media, album, voice, cards).
///
/// ⚠️ IT HAS TO MATCH `SelectionCheckboxView` EXACTLY. There are two renderers in this list until
/// the migration finishes, and a person scrolling past a photo should not be able to tell which one
/// drew the circle beside it. Every number and colour here is the same as the UIKit one's: 28pt, a
/// 2pt ring inset 1pt, the same slide, the chat's own colour when filled, no shadow.
struct SelectableRow: ViewModifier {
    let selecting: Bool
    /// Their `wasShowingSelectionUI`. The lane stays for the pass that slides the circle out, and
    /// the pass after that removes it — the same two-pass exit the UIKit rows use.
    let wasSelecting: Bool
    let selected: Bool
    /// A row on the leading side slides over; a row on the trailing side stays.
    let incoming: Bool
    /// The chat's own colour for the filled state, as theirs tints the indicator with `chatColorValue`.
    let tint: Color
    let onWallpaper: Bool
    let onToggle: () -> Void

    @Environment(\.colorScheme) private var scheme

    /// Theirs is `tertiaryLabel`, dropping to a flat grey at 50% in LIGHT theme over a wallpaper,
    /// where the system tertiary is too faint to find.
    private var ringColor: Color {
        (scheme != .dark && onWallpaper) ? Color(white: 0x80 / 255).opacity(0.5) : Color(.tertiaryLabel)
    }

    /// ⛔ ONE SHAPE IN BOTH MODES (owner 2026-10-31: "when the circle appears the chat pops; on X it
    /// jumps"). This used to be `if selecting { HStack(circle, content) } else { content }`: two
    /// different views, so entering selection rebuilt the row (a photo reloaded) and leaving snapped
    /// it back one pass late. Now the row is always the same HStack: the circle's lane opens and
    /// closes with `selecting`, on the same 0.2 s ease as the UIKit rows, and the content slides with it.
    func body(content: Content) -> some View {
        let open = selecting
        let slide = MessageRowLayout.selectionShift
        // An offset, not a lane: a lane narrows the row and the hosting cell measures it again.
        content
            .allowsHitTesting(!open)
            .offset(x: open && incoming ? slide : 0)
            .overlay(alignment: .leading) {
                ZStack {
                    // Unselected is an EMPTY RING. No disc behind it and no shadow — theirs hides the
                    // ring behind the fill rather than drawing one on top of the other.
                    Circle()
                        .strokeBorder(ringColor, lineWidth: 2)
                        .frame(width: 26, height: 26)
                        .opacity(selected ? 0 : 1)
                    Circle()
                        .fill(tint)
                        .frame(width: 26, height: 26)
                        .overlay(
                            // ⚠️ The tick does NOT scale in. Theirs sets the state with
                            // `animated: false`, so the fill and the glyph arrive together on the
                            // frame the finger lands.
                            Image(systemName: "checkmark")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                        )
                        .opacity(selected ? 1 : 0)
                }
                .frame(width: MessageRowLayout.checkboxSize, height: MessageRowLayout.checkboxSize)
                .offset(x: MessageRowLayout.checkboxLeading - (open ? 0 : slide))
                .opacity(open ? 1 : 0)
            }
            .animation(.easeOut(duration: MessageRowLayout.selectionAnimationDuration), value: open)
            .contentShape(Rectangle())
            .onTapGesture { if open { onToggle() } }
            // `wasSelecting` no longer changes the shape; it stays in the API for the UIKit twin's two passes.
            .id(0)
    }
}

// Upload indicator: a thin white arc spinning on a subtle dark disc (replaces the heavy
// frosted-material pinwheel) — one consistent look for photo / album / video uploads.
/// The upload spinner, rebuilt on the reference app's, read from their CircularProgressView and
/// CVAttachmentProgressView rather than eyeballed.
///
/// The difference is that theirs is in TWO phases, and ours was one. A constant arc spinning at a
/// constant speed reads as a generic "busy" marker. Theirs begins as nothing and OPENS into a half
/// circle while it turns, so the first second says "this has just started" before it settles into
/// waiting. That opening is the part that makes it feel like the upload rather than like a spinner.
///
///   • Phase one, 1s, ease in: the stroke grows from 0 to half the circle while rotating 270°.
///   • Phase two, 1s per turn, linear, forever: that half circle spins.
///
/// Their numbers, not approximations of them.
///
/// It stays INDETERMINATE on purpose. Firebase's `putFileAsync` reports no byte progress, so a
/// filling ring would be a lie about something we cannot measure. the reference app shows exactly this
/// spinner in their own `unknownProgress` state, which is the honest one here.
struct UploadingRing: View {
    /// The optimistic bubble's clientId. Given one, the ring reports real bytes.
    var clientId: String? = nil

    @ObservedObject private var uploads = UploadProgress.shared
    @State private var trimEnd: CGFloat = 0
    @State private var rotation: Double = 0
    /// When phase two began; the timeline turns the arc from here.
    @State private var spinFrom: Date?

    private static let phaseOne: Double = 1     // stroke grows and does its initial turn
    private static let phaseTwo: Double = 1     // one full revolution, repeated
    private static let determinate: Double = 0.2   // the reference app's Animation.Determinate.duration

    /// nil until the first byte is reported — which is NOT the same as zero, and is why the ring
    /// spins at the start instead of sitting empty looking broken.
    private var fraction: Double? { uploads.fraction(clientId) }

    var body: some View {
        ZStack {
            // Their background is a blurred circle with a hairline border and a soft shadow, not a
            // flat black disc — so it sits ON the photo instead of punching a hole in it.
            Circle().fill(.ultraThinMaterial)
                .overlay(Circle().stroke(.white.opacity(0.1), lineWidth: 1))
                .shadow(color: .black.opacity(0.32), radius: 24)
                .frame(width: 46, height: 46)

            Group {
                if let fraction {
                    // DETERMINATE: the arc is the upload. Starts at the top and fills clockwise,
                    // each step eased over the reference app's 0.2s so a burst of progress events reads as one
                    // continuous movement rather than a series of jumps.
                    Circle().trim(from: 0, to: max(0.02, CGFloat(fraction)))
                        .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: Self.determinate), value: fraction)
                } else {
                    // INDETERMINATE, the reference app's two phases: the stroke grows from nothing to half the
                    // circle while turning 270°, then that half circle spins for as long as it takes.
                    // Phase two is a timeline from `spinFrom`, never repeatForever (iOS 26
                    // deadlock in a chat with the keyboard up; audit H3).
                    TimelineView(.animation(paused: spinFrom == nil)) { ctx in
                        let turn = spinFrom.map {
                            ctx.date.timeIntervalSince($0).truncatingRemainder(dividingBy: Self.phaseTwo) / Self.phaseTwo * 360
                        } ?? 0
                        Circle().trim(from: 0, to: trimEnd)
                            .stroke(.white, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                            .rotationEffect(.degrees(rotation + turn - 90))
                    }
                }
            }
            .frame(width: 26, height: 26)
        }
        .onAppear { startIndeterminate() }
    }

    private func startIndeterminate() {
        withAnimation(.easeIn(duration: Self.phaseOne)) {
            trimEnd = 0.5
            rotation = 270
        }
        // Phase two takes over exactly where phase one ended, so the turn never stutters: it
        // continues from 270 rather than restarting.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.phaseOne) {
            if spinFrom == nil { spinFrom = Date() }
        }
    }
}

struct MessageBubble: View, Equatable {
    // Equatable so SwiftUI skips re-rendering a bubble whose VALUE inputs are unchanged, even when
    // the parent re-evaluates and passes fresh closures (the re-render storm from typing / read
    // receipts / chat-list churn). Closures + @State are intentionally NOT compared.
    static func == (l: MessageBubble, r: MessageBubble) -> Bool {
        l.message == r.message && l.isMe == r.isMe && l.dark == r.dark && l.cid == r.cid
            && l.isGroup == r.isGroup && l.canPin == r.canPin && l.isPinned == r.isPinned
            && l.isHighlighted == r.isHighlighted && l.searchTerm == r.searchTerm
            && l.isFirstInCluster == r.isFirstInCluster && l.isLastInCluster == r.isLastInCluster
            && l.otherLastRead == r.otherLastRead && l.otherDelivered == r.otherDelivered && l.chatColor == r.chatColor
            && l.isViewedOnce == r.isViewedOnce && l.restricted == r.restricted
            && l.onWallpaper == r.onWallpaper && l.wallpaperBlur == r.wallpaperBlur
            && l.editPending == r.editPending   // 2026-09-24 feature-audit
            && l.replyOriginalGone == r.replyOriginalGone   // audit H5
    }

    let message: Message
    let isMe: Bool
    let dark: Bool
    let cid: String
    /// Is this bubble sitting on a wallpaper, and if so the blurred picture of it that an incoming
    /// bubble shows a slice of (see `WallpaperBlur`). Both default off so a bubble drawn somewhere
    /// with no wallpaper behind it (the pinned-messages sheet) keeps the flat surface, which is the
    /// correct answer there. A wallpaper with no picture — the chat peek platter, which is not the
    /// size of the window — falls to the material approximation in `Theme.receivedSurface`.
    var onWallpaper: Bool = false
    var wallpaperBlur: WallpaperBlurState? = nil
    var nameFor: (String) -> String = { _ in "" }
    var avatarFor: (String) -> String? = { _ in nil }
    var onReply: (Message) -> Void = { _ in }
    var onDelete: (Message) -> Void = { _ in }
    var onCancelSending: (Message) -> Void = { _ in }   // media still uploading → discard the pending send
    var onTapContact: (_ uid: String, _ name: String, _ photo: String?) -> Void = { _, _, _ in }   // card "message" → open chat
    var onTapImage: (Message) -> Void = { _ in }
    var onTapAlbum: (_ gallery: [Message], _ startId: String) -> Void = { _, _ in }
    /// Tapping a group of photos opens the ALBUM SCREEN (a scrollable list of the group) rather than
    /// jumping straight into one full-screen photo. See AlbumScreenView.
    var onOpenAlbum: (Message) -> Void = { _ in }
    var onTapVideo: (Message) -> Void = { _ in }
    var onReact: (String?) -> Void = { _ in }
    var onPin: (Message) -> Void = { _ in }
    var onForward: (Message) -> Void = { _ in }
    var onSelect: (Message) -> Void = { _ in }
    var onInfo: (Message) -> Void = { _ in }
    var onEdit: (Message) -> Void = { _ in }
    var onReactMore: (Message) -> Void = { _ in }
    // Link/username taps route UP to the screen (ONE dialog at ThreadView level) instead of every
    // bubble carrying its own confirmationDialog + alert: ~40 live cells each configured presentation
    // machinery, and a dialog anchored inside a recycled cell could be torn down under the user.
    var onConfirmLink: (URL) -> Void = { _ in }
    var onUserNotFound: () -> Void = {}
    var isGroup: Bool = false   // drives per-sender name labels above others' bubbles in groups

    /// Watched so an album tile dims the instant its X is tapped. An ObservedObject invalidates
    /// regardless of the Equatable gate above, which is wanted here — cancelling is rare and the
    /// bubble must react to it.
    @ObservedObject private var mediaSend = MediaSend.shared

    /// This album item's upload key ("clientId#index") while the message is still sending.
    private func albumItemKey(_ i: Int) -> String? {
        guard let clientId = message.clientId else { return nil }
        return MediaSend.itemKey(clientId, i)
    }
    var onTapReactions: () -> Void = {}
    var onTapSender: (String) -> Void = { _ in }
    var onOpenFile: (Message) -> Void = { _ in }
    var onSaveImage: (Message) -> Void = { _ in }
    var canPin: Bool = true
    var isPinned: Bool = false
    var restricted: Bool = false   // I'm muted in this group → can't react / edit (parity with the composer)

    private var fileSizeLabel: String {
        guard let b = message.fileSize else { return "Document" }
        if b >= 1_048_576 { return String(format: "%.1f MB", Double(b) / 1_048_576) }
        if b >= 1024 { return String(format: "%.0f KB", Double(b) / 1024) }
        return "\(b) B"
    }
    private var videoDurationLabel: String {
        let d = MediaDuration.whole(message.duration)
        return String(format: "%d:%02d", d / 60, d % 60)
    }
    var onResend: (Message) -> Void = { _ in }
    var onJumpTo: (String) -> Void = { _ in }
    // Resolve the ORIGINAL message a reply points at (from the loaded list), so a photo/video/GIF
    // reply can show a real thumbnail in the quote (reference-style) instead of "📷 Photo" text.
    // Returns nil if the original isn't loaded → the quote falls back to the text snippet.
    var resolveReplyOriginal: (String) -> Message? = { _ in nil }
    /// The quoted original is known to be deleted for everyone, even when it is not loaded (audit H5).
    /// A value, not a closure, so it is part of `==` and the quote redraws when it turns true.
    var replyOriginalGone: Bool = false
    var onTapStory: (_ storyId: String, _ authorId: String, _ anchorId: String) -> Void = { _, _, _ in }
    /// This bubble's story-quote thumbnail is a door: register it as the flight's source. False for
    /// the bubble kinds that draw a quote but never open one, which must not file a rectangle the
    /// close could then fly home to.
    var storyQuoteOpens: Bool = false
    var isHighlighted: Bool = false
    var searchTerm: String = ""           // in-chat search: highlight this term inside the text
    var isFirstInCluster: Bool = true
    var isLastInCluster: Bool = true
    var otherLastRead: Double = 0
    var otherDelivered: Double = 0   // 2026-09-25, two faded ticks
    var chatColor: ChatColorSpec? = nil   // per-chat custom bubble colour for MY messages (local)
    var isViewedOnce: Bool = false        // view-once photo already consumed on this device
    var editPending: Bool = false         // 2026-09-24 feature-audit: my edit not yet on the server

    // Fill behind MY bubbles: the custom chat colour if set, else the default systemBlue (adaptive
    // light/dark — see Theme.defaultBubble).
    private var myFill: AnyShapeStyle { chatColor?.fill ?? AnyShapeStyle(Theme.defaultBubble(dark)) }

    // Surface behind a bubble. MINE is the fill above, untouched. THEIRS is flat grey on the plain
    // background and a slice of the blurred wallpaper on a wallpaper — see `Theme.receivedSurface`
    // and `WallpaperBlur` for why it stops being a colour at all. Every bubble kind in this file
    // goes through this one property so a chat can never draw a text bubble and a voice bubble on
    // two different surfaces. A `.background { }` rather than a `.background(style)` because a slice
    // is a view, not a style; for MY bubbles a rectangle filled with the same style, under the same
    // clip, is the same pixels.
    //
    // ⚠️ `onWallpaper` AND `wallpaperBlur` ARE PASSED IN AND COMPARED IN `==`, NOT READ FROM THE
    // ENVIRONMENT, and that is deliberate. This view is wrapped in `.equatable()`, so a bubble that
    // compares equal never re-evaluates its body; an environment read is the kind of dependency that
    // could be skipped there and leave the new wallpaper drawn under bubbles still painting
    // themselves flat until something else invalidated them. `dark` is passed for the same reason
    // and these ride beside it.
    /// The map on a shared-location bubble. Stated rather than measured, like every other size in a
    /// bubble here: the row is pre-measured before the snapshot exists, and a height that arrives
    /// with the picture is the bloom this file's notes keep warning about.
    ///
    /// ⚠️ ON `MessageBubble`, NOT ON `ThreadView`. It is read from inside this view, where `Self` is
    /// this struct — declaring it next door compiled as a member of the wrong type and did not
    /// resolve. Sizes a bubble uses live with the bubble.
    private static let locationMapHeight: CGFloat = 140

    @ViewBuilder private var bubbleSurface: some View {
        if isMe {
            Rectangle().fill(myFill)
        } else {
            ReceivedBubbleSurface(dark: dark, onWallpaper: onWallpaper, blur: wallpaperBlur)
        }
    }

    /// The reference's hairline rim, drawn just inside whatever shape clipped this bubble — see
    /// `Theme.bubbleRim` for the numbers and their construction. Incoming on a wallpaper only:
    /// theirs guards it `hasWallpaper, isIncoming`, and an outgoing bubble never wears one.
    /// An overlay per site rather than part of `bubbleSurface`, because only the site knows the
    /// shape the bubble was clipped with, and a rim on the wrong shape is worse than none.
    @ViewBuilder private func bubbleRim<S: InsettableShape>(_ shape: S) -> some View {
        if !isMe, onWallpaper {
            shape.strokeBorder(Theme.bubbleRim(dark), lineWidth: Theme.bubbleRimWidth)
                .allowsHitTesting(false)
        }
    }

    // Text/meta on MY bubbles: both the custom colours AND the default systemBlue are vivid in BOTH
    // modes, so the text/glyphs are always WHITE.
    private var onMyBubble: Color { .white }

    @AppStorage("readReceipts") private var readReceiptsPref = true
    @State private var dragX: CGFloat = 0   // swipe-to-reply offset (SwiftUI bubbles move INSIDE the cell)
    @State private var swipeArmed = false   // past the commit point → the threshold haptic already fired
    @State private var swipeFollowing = false   // axis decided for THIS touch → follow every frame

    private var myUid: String { AuthService.shared.uid ?? "" }
    private var myReaction: String? { message.reactions[myUid] }

    // Stable per-sender color for group name labels (deterministic across launches).
    private var senderColor: Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .green, .teal, .indigo, .red]
        let sum = message.authorId.unicodeScalars.reduce(0) { $0 + Int($1.value) }
        return palette[sum % palette.count]
    }

    // Message body: tappable URLs + @usernames + highlighted group @mentions.
    // Built ONCE — NSDataDetector / NSRegularExpression construction is expensive; doing it per
    // render per bubble was the main scroll-jank source.
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let mentionRegex = try? NSRegularExpression(pattern: "@([A-Za-z0-9_]{3,24})")

    // First https link in the text (for the Open-Graph preview card). Only web links, not kulan:// ones.
    private var firstLinkURL: URL? {
        // A bare "fariin.com" too, read as https (owner 2026-11-06, LinkPreviewService.mayHoldLink).
        guard LinkPreviewService.mayHoldLink(message.text), let d = Self.linkDetector else { return nil }
        let r = NSRange(message.text.startIndex..., in: message.text)
        return d.matches(in: message.text, range: r).compactMap { LinkPreviewService.linkURL($0, in: message.text) }.first { $0.scheme == "https" }
    }

    private var bodyText: Text {
        let full = message.text
        var str = AttributedString(full)
        str.font = .system(size: 17)
        // In-chat search: highlight the matched TERM inside the text — never the whole
        // bubble. Applied before the plain-text fast path so text-only messages highlight too.
        // Gated at 2+ chars (the search floor) and matched case/diacritic/width-insensitively, so the
        // highlight finds exactly what the search matched (café highlights for "cafe").
        // 2026-09-24 decision D2: each query term, not the whole query as one string (see ChatSearch).
        if searchTerm.count >= 2 {
            for r in ChatSearch.highlightRanges(in: full, query: searchTerm) {
                let startOff = full.distance(from: full.startIndex, to: r.lowerBound)
                let len = full.distance(from: r.lowerBound, to: r.upperBound)
                let lo = str.index(str.startIndex, offsetByCharacters: startOff)
                let hi = str.index(lo, offsetByCharacters: len)
                str[lo..<hi].backgroundColor = Color.yellow
                str[lo..<hi].foregroundColor = Color.black
            }
        }
        // Fast path: plain text with no links/@/mentions skips ALL regex work (the common case).
        guard LinkPreviewService.mayHoldLink(full) || full.contains("@") || !message.mentions.isEmpty else { return Text(str) }
        let ns = full as NSString
        let whole = NSRange(location: 0, length: ns.length)

        // Map a UTF-16 NSRange to AttributedString indices (emoji-safe) and apply attributes.
        func style(_ nsRange: NSRange, link: URL?, underline: Bool = false) {
            guard let sr = Range(nsRange, in: full) else { return }
            let startOff = full.distance(from: full.startIndex, to: sr.lowerBound)
            let len = full.distance(from: sr.lowerBound, to: sr.upperBound)
            let lo = str.index(str.startIndex, offsetByCharacters: startOff)
            let hi = str.index(lo, offsetByCharacters: len)
            // WHITE on my bubble: the fill is systemBlue (or a vivid custom chat colour), so a blue
            // link was blue-on-blue and effectively invisible (owner's screenshot). The underline
            // still marks it as tappable. Received bubbles keep the standard blue.
            str[lo..<hi].foregroundColor = isMe ? onMyBubble : .blue
            if let link { str[lo..<hi].link = link }
            if underline { str[lo..<hi].underlineStyle = .single }
        }

        // Web links → tappable (blue, underlined).
        if let detector = Self.linkDetector {
            for m in detector.matches(in: full, range: whole) where m.url != nil {
                style(m.range, link: LinkPreviewService.linkURL(m, in: full), underline: true)
            }
        }
        // @usernames → kulan://u/<handle> (resolved on tap).
        if let re = Self.mentionRegex {
            for m in re.matches(in: full, range: whole) {
                let handle = ns.substring(with: m.range(at: 1))
                style(m.range, link: URL(string: "kulan://u/\(handle)"))
            }
        }
        // Group @mentions by display name → bold + accent (overrides the generic style).
        for uid in message.mentions {
            let token = "@\(nameFor(uid))"
            var idx = str.startIndex
            while idx < str.endIndex, let r = str[idx...].range(of: token) {
                str[r].font = .system(size: 17, weight: .semibold)
                if !isMe { str[r].foregroundColor = .accentColor }
                idx = r.upperBound
            }
        }
        return Text(str)
    }

    // How many emoji this message qualifies as "jumbomoji" with — 0 when it is an ordinary message.
    private var jumbomojiCount: Int { message.text.jumbomojiCount }

    /// the reference app's `CVComponentBodyText.textMessageFont`, verbatim: multipliers on the body point size.
    /// Their base is `UIFont.dynamicTypeBodyClamped.pointSize`; ours is the fixed 17pt every other bubble
    /// uses, which is the same number at the default Dynamic Type setting.
    static func jumbomojiPointSize(_ count: Int) -> CGFloat {
        let base: CGFloat = 17
        switch count {
        case 1: return base * 3.5
        case 2: return base * 3.0
        case 3: return base * 2.75
        case 4: return base * 2.5
        default: return base * 2.25   // 5, the maximum that still counts as jumbomoji
        }
    }

    // The message text + trailing time as one line (short) or wrapped (long) — shared by the plain and
    // the reply-quote layouts so the two stay identical.
    @ViewBuilder private var bodyLine: some View {
        if metaNeedsOwnLine {
            // LONG MESSAGE: the timestamp gets a REAL line of its own and the text is left completely
            // unreserved, so every line runs the full bubble width.
            //
            // Why this branch exists (user report + screenshot: a long paste wrapped ~55pt short on
            // EVERY line, with a tall empty column above the timestamp): the inline invisible
            // reservation is the right trick only when the time can actually share the last line. Once
            // `metaNeedsOwnLine` is true — a word too long to leave room, or a hard-wrapped paste —
            // the reservation begins with a newline, and a trailing run that starts a new line still
            // participates in the concatenated Text's width, so the wrap column shrank by the meta's
            // width for the whole paragraph. Reserving nothing, and giving the meta its own row, is
            // both simpler and exactly what the reference app does when the footer cannot share the last line.
            VStack(alignment: .trailing, spacing: 2) {
                bodyText
                    .foregroundColor(isMe ? onMyBubble : (dark ? .white : .black))
                    // SwiftUI paints link runs with the TINT, which would put blue links back on a
                    // blue bubble whatever the attributed colour says.
                    .tint(isMe ? onMyBubble : Color.accentColor)
                    .fixedSize(horizontal: false, vertical: true)   // wrap, never ellipsis
                    .frame(maxWidth: .infinity, alignment: .leading)
                metaRow
            }
        } else {
            // SHORT MESSAGE: the text flows FULL WIDTH and only the LAST line reserves room for the
            // timestamp. An HStack { text; time } instead reserved a full-height column beside the
            // text, so EVERY line wrapped early. Here we append an INVISIBLE inline run that mirrors
            // the metaRow (same font/glyphs → exact same width) to the end of the text, so only the
            // last line leaves a gap, then overlay the REAL time bottom-trailing on top of that gap.
            (bodyText + metaPlaceholder.foregroundColor(.clear))
                .foregroundColor(isMe ? onMyBubble : (dark ? .white : .black))
                .tint(isMe ? onMyBubble : Color.accentColor)   // links follow the bubble, see above
                // NEVER truncate: take the height the wrap actually needs. Inside a self-sizing cell
                // a Text offered slightly less width than it was measured at will drop the overflow
                // and paint an ellipsis rather than grow, which is the "…" on a message with plenty
                // of room below it (owner report). fixedSize makes growing the only option.
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .bottomTrailing) { metaRow.padding(.bottom, 1) }
        }
    }

    // Same as bodyLine but the TEXT fills the hugged column FIRST, so the overlaid time anchors to the
    // bubble's right edge — not the text's natural right edge. Used only in the reply-quote layout, where
    // the QUOTE can drive the bubble wider than the body: with plain bodyLine the time landed mid-bubble
    // (user report: reply timestamp not right-aligned). The frame's .infinity is clamped by the overlay's
    // offered width (= the template's hugged bubble width), so long text still wraps at the bubble cap.
    @ViewBuilder private var bodyLineFilled: some View {
        if metaNeedsOwnLine {
            // Same own-line treatment as bodyLine — the two MUST branch identically or the template
            // and the visible copy would measure to different heights.
            VStack(alignment: .trailing, spacing: 2) {
                bodyText
                    .foregroundColor(isMe ? onMyBubble : (dark ? .white : .black))
                    // SwiftUI paints link runs with the TINT, which would put blue links back on a
                    // blue bubble whatever the attributed colour says.
                    .tint(isMe ? onMyBubble : Color.accentColor)
                    .fixedSize(horizontal: false, vertical: true)   // wrap, never ellipsis
                    .frame(maxWidth: .infinity, alignment: .leading)
                metaRow
            }
        } else {
            (bodyText + metaPlaceholder.foregroundColor(.clear))
                .foregroundColor(isMe ? onMyBubble : (dark ? .white : .black))
                .tint(isMe ? onMyBubble : Color.accentColor)   // links follow the bubble, see above
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottomTrailing) { metaRow.padding(.bottom, 1) }
        }
    }

    // the reference app's footer rule: the timestamp shares the message's LAST line when it fits, else drops to
    // its OWN line. The inline invisible spacer below reserves the trailing room for the fit case; when
    // the widest unbreakable word leaves no room for the time (a long word / gibberish token that fills
    // the bubble width), the reservation can't push it — the time then painted OVER the text (user
    // report). This detects that case deterministically (UIKit text measurement, no SwiftUI feedback)
    // and forces the time onto its own line.
    /// True when the timestamp cannot share the message's last line — a word too long to leave room
    /// beside it. When true, `bodyLine` gives the meta a real row of its own and reserves NOTHING
    /// inline, so the text keeps the full bubble width on every line.
    private var metaNeedsOwnLine: Bool { metaNeedsOwnLine(inWidth: maxBubbleWidth - 30) }

    /// The same test against an ARBITRARY content width, so a media caption can ask it about the media
    /// box it actually wraps in rather than about the text bubble's width.
    private func metaNeedsOwnLine(inWidth textAvail: CGFloat) -> Bool {
        let bodyFont = UIFont.systemFont(ofSize: 17)
        let metaFont = UIFont.systemFont(ofSize: 10)
        var metaStr = message.edited ? "edited " : ""
        metaStr += timeString
        var metaW = (metaStr as NSString).size(withAttributes: [.font: metaFont]).width
        // The read pair, ALWAYS — same constant reservation metaPlaceholder makes, so this test and the
        // reservation can never disagree about how wide the footer is (they must agree, or the
        // invisible template and the visible copy measure to different heights).
        if isMe { metaW += 25 }
        metaW += 8                // gap between the last word and the time
        let longestWord = message.text.split(whereSeparator: { $0.isWhitespace })
            .map { (String($0) as NSString).size(withAttributes: [.font: bodyFont]).width }.max() ?? 0
        return longestWord + metaW > textAvail
    }

    /// A media caption + its timestamp, in a bubble `width` points wide.
    ///
    /// THE CAPTION GETS THE WHOLE BUBBLE. Every media caption used to be
    /// `HStack { Text; Spacer; metaRow }`, and an HStack reserves its siblings' width for the FULL
    /// HEIGHT of the row — so the timestamp cut ~70pt off EVERY line of the caption, not just the last
    /// one. On a long caption that reads as a bubble with a tall empty column down the right-hand side,
    /// which is exactly what the user photographed, and he named the cause himself: "the problem is
    /// right side timestamp line".
    ///
    /// Text bubbles never had this because they use the reservation trick instead: an invisible inline
    /// run at the end of the text, so only the LAST line leaves a gap, with the real timestamp overlaid
    /// on it. Captions now use the same two branches for the same reasons — including the long-message
    /// branch, where a reservation that begins on a new line would shrink the wrap column for the whole
    /// paragraph, so the meta takes a real row and the text reserves nothing.
    @ViewBuilder private func captionBody(width: CGFloat) -> some View {
        let fg = isMe ? onMyBubble : (dark ? Color.white : .black)
        Group {
            if metaNeedsOwnLine(inWidth: width - 24) {   // 2 × 12pt caption insets
                VStack(alignment: .trailing, spacing: 2) {
                    Text(message.text).font(.system(size: 17))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    metaRow
                }
            } else {
                (Text(message.text).font(.system(size: 17))
                    + metaPlaceholder(ownLine: false).foregroundColor(.clear))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .bottomTrailing) { metaRow.padding(.bottom, 1) }
            }
        }
        .foregroundStyle(fg)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .frame(width: width, alignment: .leading)
        // The double-tap react that the media bubble denies itself (tap counting would sit between
        // a single tap and the viewer opening) lives HERE instead, per the user's split: the caption
        // opens nothing on tap, so the wait costs it nothing. Photo area = instant open, caption
        // area = quick react — two zones, one bubble. Same body as the text bubble's double-tap.
        .contentShape(Rectangle())
        .highPriorityGesture(
            TapGesture(count: 2).onEnded {
                guard message.sendState == nil, !restricted, !message.deleted else { return }
                Haptics.impact(.light)
                let quick = QuickReaction.current
                onReact(myReaction == quick ? nil : quick)
            }
        )
    }

    // A Text that renders IDENTICALLY to metaRow (edited? · time · tick?) but is drawn clear — used only
    // to reserve the trailing space on the message's last line. Same fonts/symbols → widths match exactly.
    // A leading newline drops the reservation (and thus the overlaid time) to its own line when the text
    // leaves no room for it on the last line.
    private var metaPlaceholder: Text { metaPlaceholder(ownLine: metaNeedsOwnLine) }

    /// `ownLine` is passed in rather than re-derived, because the caller already knows the answer FOR
    /// ITS OWN WIDTH. A caption asked about the media box; re-deriving here would answer about the text
    /// bubble instead, and the two can disagree — which would prepend a newline to a reservation the
    /// caller had just decided could sit on the last line.
    private func metaPlaceholder(ownLine: Bool) -> Text {
        var t = Text(ownLine ? "\n  " : "  ")   // own line for long text; else a small gap
        if message.edited { t = t + Text("edited ").italic() }
        t = t + Text(timeString)
        // ONE CONSTANT WIDTH FOR EVERY SEND STATE, which is the point (user report + photo: "pending
        // message and sended message is using different bubble size, the problem is the timestamp").
        //
        // This used to mirror whatever metaRow was drawing at that instant — nothing while sending
        // (metaRow shows a clock there, which this never reserved), one checkmark delivered, two once
        // read. Since the reservation is what the last line wraps against, and the bubble hugs that
        // width, the bubble RESIZED as the message progressed: it grew the moment the send landed and
        // grew again when the other side read it. Reserving the widest state always — the read pair —
        // makes the bubble the same size the whole way through. The real metaRow is overlaid at the
        // trailing edge, so a narrower state just leaves invisible slack behind the timestamp.
        if isMe {
            t = t + Text(" ") + Text(Image(systemName: "checkmark")) + Text(Image(systemName: "checkmark"))
        }
        return t.font(.system(size: 10))
    }

    // Route a tapped link: web URL -> "Open link?" confirm; kulan://u/<handle> -> open the
    // person (or show "doesn't exist"). Returns .handled so iOS never opens it directly.
    private func routeTappedURL(_ url: URL) -> OpenURLAction.Result {
        // Our own call link: the lobby, never the "Open link?" confirm (owner, 2026-10-07). Same
        // door as `routeThreadURL` on the UIKit rows.
        if case .call(let key)? = KulanApp.route(from: url) {
            CallLinkDoor.open(key: key)
            return .handled
        }
        // A story link: the story, same as `routeThreadURL`. Not found falls back to the confirm.
        if let link = LinkPreviewService.storyLink(in: url) {
            Task { @MainActor in
                if !(await StoryDoor.openLink(storyId: link.id, handle: link.handle)) { onConfirmLink(url) }
            }
            return .handled
        }
        if url.scheme == "kulan", url.host == "u" {
            let handle = url.lastPathComponent
            Task { @MainActor in
                if let u = await ChatService.findByHandle(handle) {
                    AppRouter.shared.pendingChatName = u.name
                    AppRouter.shared.pendingChatPhoto = u.photoUrl
                    AppRouter.shared.pendingChatId = ChatService.convId(myUid, u.id)
                } else {
                    onUserNotFound()
                }
            }
            return .handled
        }
        onConfirmLink(url)
        return .handled
    }

    // Aggregate uid->emoji into (emoji, count, mine), most-popular first (standard logic,
    // our own pill design). Ties broken by emoji for a stable order.
    private var reactionCounts: [(emoji: String, count: Int, mine: Bool)] {
        // A tombstone is a placeholder, never a reactable message — and this empty return is
        // STRUCTURAL, not cosmetic: reactions on a tombstone can still exist in flight (a reaction
        // landing in the same instant as the delete, an old build writing onto the stripped doc),
        // and every badge, overhang and tap surface derives from this one value. Empty here means
        // a deleted row cannot render or respond to reactions no matter what the data says.
        guard !message.deleted else { return [] }
        return Dictionary(grouping: message.reactions.values, by: { $0 })
            .map { (emoji: $0.key, count: $0.value.count, mine: message.reactions[myUid] == $0.key) }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.emoji > $1.emoji }
    }

    private var isRead: Bool {
        message.createdAt.timeIntervalSince1970 * 1000 <= otherLastRead
    }
    private var isDelivered: Bool {
        message.createdAt.timeIntervalSince1970 * 1000 <= otherDelivered
    }

    private var timeString: String {
        message.createdAt.formatted(date: .omitted, time: .shortened)
    }

    // Time + status, shown INSIDE the bubble bottom-right. Status = clock while sending,
    // red "!" if it failed, ONE check when delivered, TWO checks once the other person has read it.
    //
    // The read state used to be `checkmark.circle.fill` — still a SINGLE glyph, just inside a circle,
    // in the same colour at 9pt. That is why read receipts looked broken: the data was arriving and
    // the tick was upgrading, but the upgrade was invisible. The chat list already drew real double
    // ticks (MainShell `ticksView`); the thread now matches it.
    @ViewBuilder private var metaRow: some View {
        HStack(spacing: 3) {
            if message.edited { Text("edited").font(.system(size: 10)).italic() }
            Text(timeString).font(.system(size: 10))
            if isMe {
                switch message.sendState {
                case .sending:
                    // THE CLOCK EARNS ITS PLACE (owner's fast-screenshot test, 2026-08-12): the
                    // reference app never shows a clock on a healthy send — the tick lands before
                    // the eye can catch a pending state. So the slot stays EMPTY for the first
                    // 0.8s; a normal send flips to ✓ inside that window and the clock is never
                    // seen. Only a send still pending after the window shows it — the honest
                    // slow-network indicator, which is all the clock was ever for.
                    // .id keyed by the message's stable client id (audit): @State inside a struct
                    // View is otherwise kept by SwiftUI's identity matching, which is positional in
                    // this switch — a reused row slot could keep the PREVIOUS message's `showClock`
                    // and skip the grace window for a send that had only just started.
                    PendingClockGlyph(bornAt: message.createdAt).id(message.clientId ?? message.id)
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill").font(.system(size: 10)).foregroundStyle(.red)
                case nil where editPending:
                    PendingClockGlyph(bornAt: .distantPast).id(message.clientId ?? message.id)   // 2026-09-24 feature-audit: edit in flight
                case nil:
                    // Overlapping pair, same spacing as the chat list's ticks.
                    HStack(spacing: -2.5) {
                        Image(systemName: "checkmark")
                        // NOT gated on our own readReceipts pref. The chat list's ticks never were
                        // (MainShell ticksView), so with the pref off the list showed 2 ticks while the
                        // bubbles showed 1 for the very same message - the asymmetry the user reported.
                        // Privacy lives on the WRITE (ChatService.markRead returns early when the pref is
                        // off, so we don't broadcast our own reads); hiding information the other side
                        // already sent us was just an inconsistency.
                        // 2026-09-25: two ticks once it reached their phone, too (faded until read).
                        if isRead || isDelivered { Image(systemName: "checkmark") }
                    }
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(onMyBubble.opacity(isRead ? 1 : 0.55))
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: isRead)
        .foregroundStyle(isMe ? onMyBubble.opacity(0.7) : Color.secondary)
    }

    /// The width the list is laying this row out at. Zero only outside the list (previews), where the
    /// screen is the right fallback.
    @Environment(\.rowWidth) private var rowWidth

    // Bubbles cap at 72% of the LIST's width and wrap; the right (sent) / left (received) edge stays
    // a clean, uniform line regardless of length. The list's width, not the screen's: on a phone they
    // are the same number, on an iPad in Stage Manager they are not, and the sizer and the cell are
    // both handed the same value so measurement still equals render. See `RowWidthKey`.
    private var maxBubbleWidth: CGFloat { (rowWidth > 0 ? rowWidth : UIScreen.main.bounds.width) * 0.72 }

    /// The sending clock with its 0.8s grace window — see the `.sending` case above. The glyph is
    /// drawn at opacity 0 during the grace so the slot's size never shifts; `bornAt` anchors the
    /// window to the message (a recycled cell for an already-slow send shows the clock at once).
    private struct PendingClockGlyph: View {
        let bornAt: Date
        @State private var showClock: Bool
        init(bornAt: Date) {
            self.bornAt = bornAt
            _showClock = State(initialValue: Date().timeIntervalSince(bornAt) > 0.8)
        }
        var body: some View {
            Image(systemName: "clock")
                .font(.system(size: 9, weight: .semibold))
                .opacity(showClock ? 1 : 0)
                .task {
                    guard !showClock else { return }
                    let remaining = 0.8 - Date().timeIntervalSince(bornAt)
                    if remaining > 0 {
                        try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                    }
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeIn(duration: 0.15)) { showClock = true }
                }
        }
    }

    // Photo bubble sized to the image's natural aspect (capped), not a forced square.
    private var imageDisplaySize: CGSize {
        let maxW: CGFloat = 240, maxH: CGFloat = 340
        guard let w = message.width, let h = message.height, w > 0, h > 0 else {
            return CGSize(width: 220, height: 220)
        }
        let aspect = CGFloat(w / h)
        var dw = maxW, dh = dw / aspect
        if dh > maxH { dh = maxH; dw = dh * aspect }
        return CGSize(width: dw, height: dh)
    }

    /// The delivered photo bubble's box: screen-relative width, the 2026-08-20 portrait boost, the
    /// caption min-width floor, and the anti-upscale clamp. Factored out of the delivered-image
    /// branch (audit) so the RECEIVING SIDE'S pending placeholder can use the exact same math —
    /// before this it drew at the fixed `imageDisplaySize` cap instead, and the bubble visibly
    /// changed size the instant the upload finished (a 191x340 placeholder becoming a 197x351 photo).
    private func deliveredImageBox(hasCaption: Bool) -> CGSize {
        let boxMax = min(maxBubbleWidth, 350)   // max media message width cap
        let aspect: CGFloat = {
            guard let w = message.width, let h = message.height, w > 0, h > 0 else { return 1 }
            return min(max(CGFloat(w / h), 0.35), 2.857)
        }()
        // Caption min-width floor: single-line caption width + 2×12pt text insets, capped at the box.
        let minW: CGFloat = hasCaption
            ? min(boxMax, (message.text as NSString).size(withAttributes: [.font: UIFont.systemFont(ofSize: 17)]).width + 24)
            : 0
        // Portrait boost: see the delivered-image branch for the full reasoning (owner, 2026-08-20).
        let maxH = boxMax * 1.3
        let comfortW = maxH * (9.0 / 16.0)
        var h = boxMax
        var w = h * aspect
        if w < comfortW {
            h = min(maxH, comfortW / aspect)
            w = h * aspect
        }
        w = max(w, minW)
        if w > boxMax { w = boxMax; h = w / aspect }
        // Anti-upscale: never enlarge a tiny original (but never drop below 150pt either).
        if let sw = message.width, let sh = message.height {
            let srcShort = CGFloat(min(sw, sh)), dispShort = min(w, h)
            if dispShort > srcShort, dispShort > 150 {
                let f = max(150, srcShort) / dispShort
                w *= f; h *= f
            }
        }
        return CGSize(width: w.rounded(), height: h.rounded())
    }

    /// Video bubble box. Same as `imageDisplaySize`, plus the PHOTO path's caption min-width floor.
    /// Without it a portrait video (aspect ~0.46 → ~157pt wide) forced the caption to 157pt, so a long
    /// caption wrapped at roughly one word per line and the bubble became absurdly tall. The photo path
    /// has always applied this floor; video never did.
    private var videoBox: CGSize {
        var s = imageDisplaySize
        guard !message.text.isEmpty else { return s }
        let boxMax = min(maxBubbleWidth, 350)
        let textW = (message.text as NSString)
            .size(withAttributes: [.font: UIFont.systemFont(ofSize: 17)]).width + 24   // 2 × 12pt insets
        s.width = min(boxMax, max(s.width, textW))
        return s
    }

    // Fused-cluster corners (our look): full 18pt outer corners; the interior corners
    // on the sending side shrink to 6pt so a same-sender run reads as one block.
    private var bubbleCorners: RectangleCornerRadii {
        let big: CGFloat = 18, small: CGFloat = 6
        if isMe {
            return RectangleCornerRadii(
                topLeading: big, bottomLeading: big,
                bottomTrailing: isLastInCluster ? big : small,
                topTrailing: isFirstInCluster ? big : small)
        } else {
            return RectangleCornerRadii(
                topLeading: isFirstInCluster ? big : small,
                bottomLeading: isLastInCluster ? big : small,
                bottomTrailing: big, topTrailing: big)
        }
    }

    // Reaction pills (our own design): up to 3 emoji+count capsules, my reaction tinted
    // with the brand accent, the rest neutral, and a "+N" capsule when there are more.
    /// Does a single tap on this bubble OPEN something? Media does: the viewer, the player, the album
    /// pager. Those bubbles must not carry a double-tap recogniser, because tap counting forces every
    /// single tap to wait and see whether a second one follows.
    private var opensOnTap: Bool {
        // NOT gifs. A gif bubble has no tap action at all — it plays where it sits and opens
        // nothing — so there is no single tap for the double-tap recogniser to hold up, and the one
        // reason to give up the shortcut does not apply to it. Listing it here cost the gesture and
        // bought nothing, which is why double-tap to react did nothing on a gif (owner's report).
        //
        // FILES belong here too (owner order): tapping a file opens its preview, and the
        // double-tap recogniser made that tap wait for the maybe-second tap — a visible pause
        // before the document appeared. Reacting on a file is the long-press bar, like any other
        // bubble that opens on tap.
        message.isImage || message.isVideo || message.isAlbum || message.isFile
    }

    @ViewBuilder private var reactionBadges: some View {
        let all = reactionCounts
        if !all.isEmpty {
            let shown = Array(all.prefix(3))
            let extra = all.count - shown.count
            // A LITTLE BIGGER than it originally was (user 2026-07-29: "add small size not big" — a
            // small increase, not a large one). The growth is in the GLYPH, 12→14, with the capsule's
            // padding left where it was: the emoji is what you actually read at this size, and adding
            // padding instead would have inflated the capsule without making the reaction any easier
            // to see. The count follows at 11→12 so it stays subordinate to the emoji beside it.
            HStack(spacing: 4) {
                ForEach(shown, id: \.emoji) { r in
                    HStack(spacing: 3) {
                        Text(r.emoji).font(.system(size: 14))
                        if r.count > 1 {
                            Text("\(r.count)").font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(r.mine ? Color.fariinAction : .secondary)
                        }
                    }
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(r.mine ? Color.fariinAction.opacity(0.18) : Theme.received(dark), in: Capsule())
                    .overlay(Capsule().stroke(Color.fariinAction.opacity(r.mine ? 0.9 : 0), lineWidth: 1))
                }
                if extra > 0 {
                    Text("+\(extra)").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Theme.received(dark), in: Capsule())
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { onTapReactions() }
        }
    }

    var body: some View {
        HStack(alignment: .bottom, spacing: 6) {
            if isMe { Spacer(minLength: 0) }
            // Group: sender avatar on the LEFT of others' messages (shown once, on the last
            // bubble of the cluster; space reserved above so the cluster stays aligned).
            if isGroup && !isMe {
                if isLastInCluster {
                    AvatarView(name: nameFor(message.authorId), photoUrl: avatarFor(message.authorId), size: 28)
                        .onTapGesture { onTapSender(message.authorId) }
                } else {
                    Color.clear.frame(width: 28, height: 1)
                }
            }
            VStack(alignment: isMe ? .trailing : .leading, spacing: 3) {
                // Sender name above others' messages in a group (colored, once per cluster).
                if isGroup && !isMe && isFirstInCluster {
                    HStack(spacing: 4) {
                        Text(nameFor(message.authorId))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(senderColor)
                        VerifiedMark(uid: message.authorId, size: 11)
                    }
                    .padding(.leading, 12)
                    .onTapGesture { onTapSender(message.authorId) }
                }
                // "Forwarded" tag — the owner's pick (the big messengers behavior, our drawing):
                // above the bubble like the group sender name, ONE insertion point for every
                // bubble type instead of patching each content branch.
                if message.forwarded {
                    HStack(spacing: 3) {
                        Image(systemName: "arrowshape.turn.up.right.fill").font(.system(size: 9))
                        Text("Forwarded").font(.system(size: 11)).italic()
                    }
                    .foregroundStyle(.secondary)
                    .padding(isMe ? .trailing : .leading, 12)
                }
                // Status reply: caption + BIG story card floating on the wallpaper ABOVE the bubble
                // (reference look, our own take) — replaces the small in-bubble quote for status replies.
                if let reply = message.replyTo, reply.isStatus {
                    // The card is part of the message: it rides the reply-swipe with the bubble
                    // and swiping the card itself also starts the reply (user report: only the
                    // bubble responded, the photo was deaf).
                    storyReplyHeader(reply)
                        .offset(x: dragX)
                        .simultaneousGesture(replySwipeGesture)
                }
                content
                    // Jump-to flash: a brief dim pulse using the bubble's OWN shape + cluster corners, so
                    // it covers exactly the bubble with no generic-rounded-rect over/under-hang (user
                    // report). On content (not the outer row) so it hugs the bubble and rides the swipe
                    // offset; reactions/sender-name stay un-dimmed like the reference app.
                    .overlay(
                        UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)
                            .fill(Color.primary.opacity(isHighlighted ? 0.18 : 0))
                            .allowsHitTesting(false)
                    )
                    // Tappable links/usernames inside the bubble route through here. The "Open link?"
                    // confirm + user-not-found alert are presented ONCE at the ThreadView level (via
                    // onConfirmLink/onUserNotFound) — not per bubble.
                    .environment(\.openURL, OpenURLAction { url in routeTappedURL(url) })
                    // DELETED HERE (experiment): the SwiftUI .contextMenu. Long press for EVERY row is
                    // presented by the custom system (CMContextMenu.swift) — the list snapshots this
                    // bubble and lays out bar · message · menu itself. The items moved verbatim into
                    // ThreadView.customMenuActions(for:). This modifier is what tells the list where
                    // the bubble actually is, so the press lifts the BUBBLE, not the whole row.
                    .modifier(CMBubbleRectReporter(id: message.rowId, radius: 18,
                                                   // reaction badge hangs 13pt below the bubble — the
                                                   // lift must crop that deep or it slices the badge
                                                   bottomOverhang: reactionCounts.isEmpty ? 0 : 13))
                    // Double-tap to quick-react. The emoji is the user's choice (Settings > Appearance >
                    // Quick Reaction), read here AND in uikitQuickReact so both row paths agree.
                    //
                    // NOT ON MEDIA (user 2026-07-29: "video and images please remove double tap react,
                    // I need to open fast"). A double-tap recogniser makes every SINGLE tap wait to find
                    // out whether a second one is coming — that wait is unavoidable, it is how tap
                    // counting works — so on a photo or a video it sat between the tap and the viewer
                    // opening. Text has nothing to open, so the wait costs it nothing and it keeps the
                    // shortcut; media pays for it on every single tap, which is the common action.
                    // Reacting to media is still there through long press, where the bar now lives.
                    .highPriorityGesture(
                        TapGesture(count: 2).onEnded {
                            guard message.sendState == nil, !restricted, !message.deleted else { return }   // not until on server; muted can't react
                            // Play, Pause, the scrubber and the speed pill are controls, not the
                            // message. Same guard the UIKit row uses, kept on both paths so the
                            // answer cannot depend on which renderer drew the bubble.
                            guard !VoiceBubbleView.controlTookTouchRecently() else { return }
                            Haptics.impact(.light)
                            let quick = QuickReaction.current
                            onReact(myReaction == quick ? nil : quick)
                        },
                        // `.subviews` = this gesture is off, the media's own tap still fires.
                        including: opensOnTap ? .subviews : .all
                    )
                    // REACTIONS HANG OFF THE BUBBLE'S EDGE, not in the gap below it (user: a badge
                    // floating between two bubbles belongs to neither, so you cannot tell WHICH
                    // message was reacted to — his circled screenshots). The standard messengers both
                    // attach it to the bubble, overlapping the corner it belongs to: trailing for my
                    // messages, leading for theirs. The overlay MUST come BEFORE .offset(dragX) or it
                    // is aligned to the un-moved layout frame and the swipe leaves it parked (the
                    // owner's question caught exactly that: it was ordered after, so it never rode).
                    .overlay(alignment: isMe ? .bottomTrailing : .bottomLeading) {
                        reactionBadges
                            // Follows the badge's height: a taller badge hangs a little further, or it
                            // would ride up over the bubble's corner instead of off it.
                            .offset(x: isMe ? -10 : 10, y: 13)
                            .animation(.spring(response: 0.35, dampingFraction: 0.6), value: message.reactions)
                    }
                    // SWIPE-TO-REPLY (build-285 model, restored): move the bubble via SwiftUI .offset
                    // INSIDE the cell — the cell frame never changes, so neighbors can't drift and
                    // nothing duplicates. Only SwiftUI-hosted bubbles (reply/image/video/etc.) render
                    // MessageBubble; native text cells keep the UIKit pan. The reply arrow sits in the
                    // vacated space (added after the offset so it stays put). Applied AFTER the badge
                    // overlay, so bubble and badge slide as one.
                    .offset(x: dragX)
                    .simultaneousGesture(replySwipeGesture)
                    // Reserve the overhang so the badge cannot collide with the next bubble. Measured
                    // by the sizer like any other row content, so heights stay honest.
                    // Matches the overhang above — reserve less than the badge hangs and it collides
                    // with the next bubble, reserve more and there is a gap nothing draws into.
                    .padding(.bottom, reactionCounts.isEmpty ? 0 : 13)   // pop in/out
                if isMe && message.sendState == .failed {
                    // No text — his instruction, 2026-08-26. The same red (!) the list draws
                    // outside the bubble; this copy only ever appears in the chat peek and the
                    // pinned sheet, which build a `MessageBubble` of their own.
                    Button { onResend(message) } label: {
                        Image(systemName: "exclamationmark.circle")
                            .font(.system(size: 21, weight: .regular))
                            .foregroundStyle(Color(BubblePalette.failRed))
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 1)
                }
            }
            // (Jump-to flash moved onto `content` above so it uses the bubble's exact shape + cluster
            // corners — this row-level generic rounded rect over/under-hung the actual bubble.)
            .frame(maxWidth: maxBubbleWidth, alignment: isMe ? .trailing : .leading)
            if !isMe { Spacer(minLength: 0) }
        }
        .animation(.easeInOut(duration: 0.4), value: isHighlighted)   // smooth found-result fade (reference-like)
        // Reply arrow at a FIXED spot inside the right edge (not riding the bubble → never off-screen).
        // It fades/scales in with the swipe distance and is revealed in the gap the bubble vacates.
        .overlay(alignment: .trailing) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .font(.system(size: 16)).foregroundStyle(.secondary)
                .opacity(Double(min(abs(min(dragX, 0)) / 50, 1)))
                .scaleEffect(0.7 + 0.3 * min(abs(min(dragX, 0)) / 50, 1))
                .padding(.trailing, 14)   // consistent inset from the screen's right edge, always visible
                .allowsHitTesting(false)
        }
    }

    // The build-285 reply-swipe, shared by the bubble AND the story-reply card so the whole
    // message answers the gesture as one piece.
    private var replySwipeGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { v in
                // No reply-swipe on a tombstone: there is nothing to quote, and the composer would
                // open a reply box pointing at "You deleted this message" (owner report). Gated here
                // at the movement source — dragX never moves, so onEnded can never fire a reply.
                guard message.sendState == nil, !message.deleted, !message.isStoryReaction,
                      !VoiceScrubState.active else { return }   // no reply-swipe on a story reaction either
                // THE WAVEFORM IS A NO-REPLY ZONE (user's "red area"). Refused for the whole touch,
                // whichever way it goes, because the flag is raised on the waveform's first movement -
                // earlier than this gesture's own 18pt threshold. Ownership, not arbitration: the two
                // gestures are both simultaneous, so racing them is what kept failing. The rest of the
                // voice card still swipes to reply normally.
                guard !VoiceScrubState.touchOnWaveform else { return }
                // AXIS DECIDED ONCE PER TOUCH, THEN FOLLOW EVERY FRAME. The old per-frame
                // `abs(w) > abs(h)` guard froze the bubble on any frame where the finger drifted more
                // vertically than horizontally mid-swipe — stale offset for a frame, then a catch-up
                // jump, which is the "not smooth, not following my finger" report. A UIKit pan decides
                // its axis at recognition and then never re-litigates it; this now does the same.
                if !swipeFollowing {
                    guard abs(v.translation.width) > abs(v.translation.height) else { return }
                    swipeFollowing = true
                }
                // CLAMP THE VALUE, DO NOT GATE THE ASSIGNMENT (the swipe-back fix, kept).
                //
                // REBASE BY THE ACTIVATION DISTANCE: `translation` counts from TOUCH-DOWN, but this
                // gesture only begins after 18pt of travel — so the bubble's first rendered frame
                // teleported 18pt to catch up with the finger. The UIKit pan's translation starts at
                // zero at recognition, which is why plain text felt right and media bubbles did not.
                // Same gesture, same app, one coordinate base apart.
                let t = min(0, v.translation.width + 18)
                dragX = t > -70 ? t : -70 + max(-30, (t + 70) * 0.25)   // rubber-band past -70
                // Buzz the INSTANT the swipe crosses the commit point, so the finger feels that a
                // reply is armed — and again (once) if you pull back under it. This is what the plain
                // text cells (the UIKit swipe path) already did; media/voice/reply bubbles only
                // buzzed after release, so on those you couldn't feel the threshold at all.
                if dragX <= -50, !swipeArmed {
                    swipeArmed = true
                    Haptics.impact(.light)
                } else if dragX > -50, swipeArmed {
                    swipeArmed = false
                }
            }
            .onEnded { _ in
                // If the waveform took over mid-drag, put the bubble back. The UIKit path calls
                // resetSwipe for exactly this case; the SwiftUI path just returned and left it offset.
                if VoiceScrubState.active, dragX != 0 {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) { dragX = 0 }
                    swipeArmed = false
                }
                // ⚠️ THE BELT THAT USED TO CLEAR `touchOnWaveform` HERE IS GONE, AND IT HAD TO GO.
                //
                // It was written when the flag was raised by the waveform's `.began`, as insurance
                // against it sticking. The flag is now claimed at TOUCH-DOWN and released in the
                // recogniser's own `reset()`, which UIKit runs at the end of every gesture however
                // it finishes — so nothing can stick, and there is nothing left to insure.
                //
                // Worse, it is now a bug: this gesture ends at ITS threshold, which can be while the
                // finger is still down and still scrubbing. Clearing another live gesture's
                // ownership flag mid-gesture is the exact class of cross-ownership that produced the
                // report this fix is for. One owner, one lifetime.
                let fire = !VoiceScrubState.active && dragX <= -50
                swipeArmed = false
                swipeFollowing = false
                if fire { onReply(message) }   // haptic already fired at the threshold, don't double-buzz
                // Snappier, more physical return than the old 0.4/0.8 spring: it leaves the finger
                // quickly and settles without a floaty tail.
                withAnimation(.spring(response: 0.28, dampingFraction: 0.72)) { dragX = 0 }
            }
    }

    @ViewBuilder private var content: some View {
        // TOMBSTONE FIRST, ahead of every type test. The content fields are stripped server-side, so
        // a deleted photo would otherwise fall into the image branch with no url and draw an empty
        // grey box. The slashed circle and the italic are what make it read as "removed" rather than
        // as a message that failed to load.
        if message.deleted {
            // A deleted message is a NOTICE, not a message — so it must not wear the bubble. The
            // first version reused the bubble fill, which meant the sender's side took the chat
            // colour and the placeholder screamed in purple (owner screenshot, with the reference app's
            // quiet "You unsent a message" capsule as the reference). This is our own take on that
            // register: a fixed neutral capsule on BOTH sides — hairline ring, near-transparent
            // fill, secondary text — identical in every chat colour, still sitting on the sender's
            // side so the conversation flow keeps who-did-what. No time or tick: a notice has no
            // delivery state to report.
            // FADED, AND ITALIC, AND THE SLASHED CIRCLE (owner 2026-08-13, ours beside theirs: "why
            // is our deleted placeholder white, [not] dead grey"). The paragraph above already said
            // "the slashed circle and the italic are what make it read as removed" — the code had
            // drifted to a trash can in full-strength white, so a notice about nothing was drawn
            // louder than the messages around it. A tombstone is the one thing in a chat that should
            // recede.
            HStack(spacing: 6) {
                Image(systemName: "nosign")
                    .font(.system(size: 12))
                    .foregroundStyle(isMe ? onMyBubble.opacity(0.65) : .secondary.opacity(0.65))
                // 2026-09-24 feature-audit: an admin's delete of my message is not "You deleted".
                Text(isMe && message.deletedBy == nil ? "You deleted this message" : "This message was deleted")
                    .font(.system(size: 15).italic())
                    .foregroundStyle(isMe ? onMyBubble.opacity(0.72) : .secondary.opacity(0.85))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            // THE BUBBLE'S OWN FILL, no tint and no material (owner 2026-08-03, correcting the soft
            // tint he had just picked: "always use same color like other bubble, no different
            // colour, if i change color change it"). So: my side takes the chat colour exactly as a
            // message does, their side takes the received grey, and both follow a colour change the
            // moment it is made because they read the same `myFill` every other bubble reads.
            //
            // This deliberately reverses the neutral placeholder from 447 on his word. The reason it
            // went neutral then still stands and is worth knowing if it is ever reported again: a
            // placeholder in a vivid bubble is louder than the message it replaced. Two things keep
            // it quieter than the original version he rejected — it is still a CAPSULE rather than a
            // bubble, and it still carries no time and no tick.
            .background { bubbleSurface.clipShape(Capsule()) }
            .overlay { bubbleRim(Capsule()) }
        } else if message.isAudio, message.viewOnce {
            // ONE-TIME VOICE: a pill, exactly the view-once photo's idiom further down this chain —
            // never the waveform player. The pill itself is live (it watches the engine for its one
            // listen); the bubble chrome here matches the photo pill's.
            OneTimeVoicePill(message: message, cid: cid, isMe: isMe, dark: dark,
                             consumed: isViewedOnce,
                             tint: isMe ? onMyBubble : (dark ? Color.white : .black),
                             meta: AnyView(metaRow),
                             // The photo pill's route: through onTapImage into the view-once
                             // cover, whose audio branch is the voice page and whose dismissal
                             // is the consumption mark.
                             onOpen: { onTapImage(message) })
                .padding(.horizontal, 15).padding(.vertical, 11)
                .background { bubbleSurface }
                .clipShape(Capsule())
                .overlay { bubbleRim(Capsule()) }
        } else if message.isAudio {
            // WIDTH-ON-PLAY ROOT CAUSE (deep dive): VoiceMessageView is a DETERMINISTIC 212pt wide (play
            // button 42 + HStack spacing 12 + waveform 158) in every playback state — the speed toggle sits
            // inside a 158-wide frame narrower than the waveform, so it can NEVER widen the bubble. The real
            // culprit was the `HStack { Spacer(minLength:0); metaRow }` I added for the timestamp: a greedy
            // Spacer inside the bubble. Its ideal width is 0 (first layout hugs 212), but on the cell
            // RECONFIGURE that fires when `player != nil` flips true on the first play, SwiftUI re-resolved
            // the Spacer toward the proposed maxBubbleWidth → that one bubble bloomed and ate the gap to its
            // neighbors. (Media bubbles never bloom because their metaRow is an .overlay, which doesn't
            // affect size.) Fix = pin the column to the known 212 and drop the Spacer: no flexible child
            // left to re-resolve, so the bubble is provably 212 before/during/after playback. metaRow
            // right-aligns via the VStack's .trailing alignment; the fixed frame also clamps replyQuote's
            // fill so nothing can bloom.
            // THE WIDTH IS STILL A CONSTANT, IT IS JUST NO LONGER THE SAME CONSTANT FOR EVERY NOTE.
            // `contentWidth` is worked out from the message's own `duration` and nothing else, so it is
            // identical at pre-measure and at render and in every playback state — which is the property
            // the bloom fix actually needed. (History: 212 fixed → grow-with-duration 154…202 →
            // back to FIXED at 238 on 2026-08-11 night, "people are adopted to the reference app's size" —
            // a constant satisfies the determinism rule trivially.)
            //
            // metaRow is no longer a row of its own here. It is handed INTO the voice view and laid over
            // the trailing edge of the duration line, so the clock and the duration share one line the
            // way both reference apps do. An overlay adds no size, which is the shape this very comment
            // says is safe.
            VStack(alignment: .leading, spacing: 4) {
                replyQuoteBox(fillWidth: true)
                VoiceMessageView(message: message, cid: cid, isMe: isMe, dark: dark,   // waveform scrub sets VoiceScrubState → the reply pan yields
                                 trailingMeta: { AnyView(metaRow) })
            }
            .frame(width: VoiceMessageView.contentWidth(for: message), alignment: .leading)
            .padding(.horizontal, 13)
            // 8: the middle of tonight's two orders — first "slim like the reference app" (7), then, after
            // living with it, "people are adopted to the reference app's size" (the fixed-wide, slightly
            // taller shape in VoiceMessageView).
            .padding(.vertical, 8)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
        } else if message.isFile {
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                // NOT a Button: inside the hosted cell a Button's press gesture claimed the touch, so
                // long-press (context menu) and swipe-to-reply never fired on file bubbles. A tap
                // gesture opens the file; everything else bubbles up normally.
                HStack(spacing: 10) {
                    // Spinner while the optimistic file is still uploading; then the reference-style
                    // page preview when the sender attached one (PDF first page / image file), and
                    // the plain document icon for every other type and for old messages.
                    // ONE tile size per file, before and after the send lands. The local preview is
                    // checked FIRST so an uploading PDF already shows its page at the same 44x58 the
                    // echo will use; a file with no preview keeps the 26pt slot in both states. Only
                    // the spinner moves between them, so the bubble never resizes mid-send.
                    if let d = message.localImageData, let ui = UIImage(data: d) {
                        Image(uiImage: ui).resizable().scaledToFill()
                            .frame(width: 44, height: 58)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                            .overlay {
                                if message.sendState == .sending {
                                    ZStack {
                                        Color.black.opacity(0.25)
                                        ProgressView().progressViewStyle(.circular).tint(.white)
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                            }
                    } else if let t = message.thumbUrl, !t.isEmpty {
                        SecureImageView(imageUrl: t, enc: message.thumbEnc, cid: cid)
                            .frame(width: 44, height: 58)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .stroke(Color.black.opacity(0.12), lineWidth: 0.5))
                    } else if message.sendState == .sending {
                        ProgressView().progressViewStyle(.circular)
                            .tint(isMe ? onMyBubble : Color.accentColor)
                            .frame(width: 26, height: 26)
                    } else {
                        Image(systemName: "doc.fill").font(.system(size: 26))
                            .foregroundStyle(isMe ? onMyBubble : Color.accentColor)
                            .frame(width: 26, height: 26)   // same slot the spinner used
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.fileName ?? "Document")
                            .font(.system(size: 15, weight: .medium)).lineLimit(1)
                        Text(fileSizeLabel).font(.caption)
                            .foregroundStyle(isMe ? onMyBubble.opacity(0.8) : .secondary)
                    }
                }
                .foregroundStyle(isMe ? onMyBubble : (dark ? .white : .black))
                .contentShape(Rectangle())
                .onTapGesture { if message.sendState == nil { onOpenFile(message) } }   // only opened files
                HStack(spacing: 0) { Spacer(minLength: 0); metaRow }   // time+tick on files (was missing)
            }
            .padding(.horizontal, 13).padding(.vertical, 10)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
        } else if let pendingKind = message.pendingMediaKind, pendingKind != "image" {
            // THE MESSAGE IS HERE, THE BYTES ARE STILL COMING. Only the recipient reaches this; the
            // sender keeps their own local copy (ThreadRepository.refreshItems).
            //
            // Each shape is built from what the sender knew BEFORE uploading, which is why the first
            // write carries it: a video's real poster frame and duration, a voice note's real
            // waveform and length, a document's real name and size. So this is not a spinner
            // standing in for a message — it is the message, waiting for its payload.
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                switch pendingKind {
                case "video":
                    // The poster is already uploaded and sealed — only the clip is outstanding — so
                    // this is the finished bubble with a spinner where the play button goes.
                    ZStack {
                        if let t = message.thumbUrl, !t.isEmpty {
                            SecureImageView(imageUrl: t, enc: message.thumbEnc, cid: cid,
                                            placeholderHash: message.blurhash,
                                            placeholderImage: message.previewImage)
                        } else {
                            Theme.received(dark)
                        }
                        ProgressView().tint(.white)
                            .padding(10).background(.black.opacity(0.35), in: Circle())
                    }
                    .frame(width: imageDisplaySize.width, height: imageDisplaySize.height)
                    .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        metaRow.padding(.horizontal, 7).padding(.vertical, 3)
                            .background(.black.opacity(0.35), in: Capsule())
                            .foregroundStyle(.white).padding(7)
                    }
                case "audio":
                    // The true waveform and length, drawn at the real bubble width so nothing
                    // resizes when the audio lands.
                    HStack(spacing: VoiceMessageView.discGap) {
                        ProgressView()
                            .frame(width: VoiceMessageView.discSize, height: VoiceMessageView.discSize)
                        WaveformBars(bars: message.waveform.isEmpty
                                        ? Array(repeating: 12, count: 28) : message.waveform,
                                     progress: 0,
                                     played: Theme.accent(dark).opacity(0.35),
                                     unplayed: Theme.accent(dark).opacity(0.35),
                                     onSeek: { _ in })
                            .frame(width: VoiceMessageView.waveWidth(for: message),
                                   height: VoiceMessageView.waveHeight)
                    }
                    .padding(.horizontal, 13).padding(.vertical, 10)
                    .background { bubbleSurface }
                    .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                    .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
                case "album":
                    // The SAME solver, the SAME aspects, the SAME width as the finished grid — see
                    // `albumAspect`, which now reads `albumSizes` for exactly this. So the mosaic is
                    // already in its final arrangement and the tiles simply fill in.
                    let sizes = (0 ..< min(max(message.albumSizes.count, 2), 10))
                        .map { CGSize(width: albumAspect($0), height: 1) }
                    let solved = MediaGroupLayout.solve(itemSizes: sizes,
                                                        maxSize: CGSize(width: albumWidth, height: albumWidth))
                    ZStack(alignment: .topLeading) {
                        ForEach(solved.tiles, id: \.index) { tile in
                            Theme.received(dark)
                                .frame(width: tile.rect.width, height: tile.rect.height)
                                .offset(x: tile.rect.minX, y: tile.rect.minY)
                        }
                        ProgressView().tint(.white)
                            .padding(10).background(.black.opacity(0.35), in: Circle())
                            .offset(x: solved.size.width / 2 - 22, y: solved.size.height / 2 - 22)
                    }
                    .frame(width: solved.size.width, height: solved.size.height, alignment: .topLeading)
                    .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                default:
                    // A document: name and size are known from the first write, so only opening it
                    // has to wait.
                    HStack(spacing: 10) {
                        ProgressView().frame(width: 26, height: 26)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(message.fileName ?? "Document")
                                .font(.system(size: 15, weight: .medium)).lineLimit(1)
                            Text(fileSizeLabel).font(.caption)
                                .foregroundStyle(isMe ? onMyBubble.opacity(0.8) : .secondary)
                        }
                    }
                    .foregroundStyle(isMe ? onMyBubble : (dark ? .white : .black))
                    .padding(.horizontal, 13).padding(.vertical, 10)
                    .background { bubbleSurface }
                    .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                    .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
                }
            }
        } else if message.isPendingImage {
            // THE PHOTO IS ON ITS WAY. Only the recipient ever reaches this: the sender keeps their
            // own local copy until the upload lands (ThreadRepository.refreshItems).
            //
            // ⚠️ It uses `deliveredImageBox`, exactly like the finished bubble (audit: this used to
            // call the fixed-cap `imageDisplaySize` instead, which is NOT the same box, and the
            // bubble visibly resized the instant the upload finished), and the sender writes the
            // real pixel width and height in the FIRST write for that reason. The placeholder is
            // therefore the same size and shape as the photo that replaces it, so nothing in the
            // list moves or re-measures when the media arrives — which is the whole reason this is a
            // sibling branch of the image bubble rather than a smaller stand-in.
            let box = deliveredImageBox(hasCaption: !message.text.isEmpty)
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                ZStack {
                    // ⛔ `previewImage`, NOT the blurhash directly — owner, 2026-08-25: "I see nothing
                    // until it downloads, only loading". This branch always meant to draw something
                    // and was falling through to the fill whenever the hash was missing or would not
                    // unseal. The inline thumbnail it prefers is a real picture and travels inside
                    // the message, so there is no longer a fetch that can be too slow to help.
                    if let preview = message.previewImage {
                        Image(uiImage: preview).resizable().scaledToFill()
                    } else {
                        // A view-once photo publishes no preview at all, on purpose, so there is
                        // nothing to draw — a plain fill is the honest placeholder.
                        Theme.received(dark)
                    }
                    ProgressView().tint(.white)
                        .padding(8)
                        .background(.black.opacity(0.28), in: Circle())
                }
                .frame(width: box.width, height: box.height)
                .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    metaRow.padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white).padding(7)
                }
            }
        } else if message.isGif {
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                if let url = message.imageUrl {
                    AnimatedGifView(url: url)
                        .frame(width: imageDisplaySize.width, height: imageDisplaySize.height)
                        .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                        // The UIKit-backed gif region isn't an interactive SwiftUI area, so long-press
                        // (context menu) and swipe-to-reply never engaged over it. A clear, hit-testable
                        // overlay makes SwiftUI own the region; touches then reach the ancestor gestures.
                        .overlay(Color.clear.contentShape(Rectangle()))
                        .overlay(alignment: .bottomTrailing) {
                            metaRow.padding(.horizontal, 7).padding(.vertical, 3)   // time+tick over the gif (was missing)
                                .background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white).padding(7)
                        }
                }
            }
        } else if message.isVideo {
            // ONE bubble: video on top, caption flush below sharing a single background + outline
            // as one unit — the caption was previously not rendered at all ("video + caption not
            // working"). With a caption the meta lives in the caption row; a bare video floats it.
            let hasCaption = !message.text.isEmpty
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                VStack(alignment: .leading, spacing: 0) {
                    Group {
                        if let data = message.localImageData, let ui = UIImage(data: data) {
                            Image(uiImage: ui).resizable().scaledToFill()          // optimistic local thumbnail
                        } else if let url = message.thumbUrl {
                            // The blurred poster while the thumbnail downloads, exactly as a photo
                            // bubble has done since BlurHash was added. It was never passed here, so
                            // a received video showed the grey shimmer even though the hash now
                            // travels with the message — see `sendVideo`.
                            SecureImageView(imageUrl: url, enc: message.thumbEnc, cid: cid,
                                            placeholderHash: message.blurhash,
                                            placeholderImage: message.previewImage)
                        } else {
                            Rectangle().fill(Color.gray.opacity(0.18))
                        }
                    }
                    .frame(width: videoBox.width, height: videoBox.height)
                    .clipped()
                    // Native zoom hero: the player grows out of this thumbnail and the drag-down close
                    // shrinks back into it (same as photos).
                    .modifier(MediaRectReporter(id: message.id, scope: .chat))   // live bubble rect
                    .overlay {   // upload ring while sending, play disc once delivered
                        // ⚠️ NOT ONCE THE CLIP ITSELF HAS LANDED. `sendState` is per-MESSAGE and stays
                        // `.sending` until the attach write comes back, while UploadProgress drops
                        // this id the moment the bytes finish — so the ring spent that gap as an
                        // indeterminate half circle on a finished upload. Same rule the album tiles
                        // have carried since 08-05; see `markItemDone`.
                        if message.sendState == .sending, !mediaSend.isItemDone(message.rowId) {
                            ZStack { Color.black.opacity(0.18); UploadingRing(clientId: message.rowId) }
                        } else {
                            Image(systemName: "play.fill")
                                .font(.system(size: 22)).foregroundStyle(.white)
                                .padding(16)
                                .background(.black.opacity(0.45), in: Circle())
                        }
                    }
                    .overlay(alignment: .topLeading) {   // length chip, top corner
                        HStack(spacing: 4) {
                            Image(systemName: "video.fill").font(.system(size: 10))
                            Text(videoDurationLabel).font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.35), in: Capsule())
                        .padding(7)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !hasCaption {
                            metaRow
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.black.opacity(0.35), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(7)
                        }
                    }
                    // The whole video rect must be the tap target, for the same reason the photo
                    // bubble says so twenty lines up: its thumbnail is a SecureImageView, which goes
                    // tap-transparent once loaded so its gated-download tap cannot block the viewer.
                    // Without this the parent had no hit area left and the only thing still taking
                    // touches was the play disc overlay — so the video opened when you hit the little
                    // circle and did nothing anywhere else (owner's report). The photo bubble was
                    // fixed for this once; the video bubble never was.
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if message.sendState == .failed { onResend(message) }
                        else if message.sendState == nil { onTapVideo(message) }   // only delivered videos play
                    }
                    // Caption INSIDE the same bubble (the caption is the message body).
                    if hasCaption { captionBody(width: videoBox.width) }
                }
                .frame(width: videoBox.width)
                .background { bubbleSurface }
                .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
            }
        } else if message.isAlbum {
            // Album (2+ photos as ONE message): a MOSAIC GRID inside the bubble + one caption.
            // Restored from `abde537^` at the user's request — that commit had replaced this with
            // fanned/tilted floating cards, which read as a messy scattered pile rather than the
            // clean grid every messenger uses.
            VStack(alignment: .leading, spacing: 0) {
                // HUG THE MOSAIC, don't force the full album width. The solver returns the exact block the
                // photos make, and for shapes that do not fill the width that block is narrower — pinning
                // the bubble to `albumWidth` left bare bubble down one side (user: "left and right empty
                // bubbles").
                //
                // The hug is on the GRID ALONE, and that is the fix for the overflowing caption
                // (2026-07-29). It used to sit on the whole VStack, which meant the caption `Text` was
                // asked for its IDEAL width too — and a Text's ideal width is the whole string on ONE
                // line. So a long caption made the stack's ideal width hundreds of points wider than the
                // screen; the outer `.frame(maxWidth: maxBubbleWidth)` could clamp the frame but not
                // re-wrap content that had already refused the proposal, so the bubble ran off the right
                // edge with its text cut (user: "if i add that caption image is using different width").
                albumGrid
                    .fixedSize(horizontal: true, vertical: false)
                // The caption wraps at the album's own width — never wider, so the bubble keeps a
                // definite size, and never narrower, so the timestamp stays on the trailing edge.
                if !message.text.isEmpty { captionBody(width: albumWidth) }
            }
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
            // THE WHOLE-BUBBLE UPLOAD RING IS GONE (the agreed per-item spec): every sending tile
            // now carries its own ring, its own bytes and its own X — see `albumTile`. One ring
            // centred on the bubble could not say which image was slow, could not cancel one of
            // them, and its centre fought the play badge's (the build-458 smear).
            .overlay(alignment: .bottomTrailing) {
                // No caption → the time floats on the grid, like a bare photo bubble.
                if message.text.isEmpty {
                    metaRow.padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.35), in: Capsule()).foregroundStyle(.white).padding(7)
                }
            }
        } else if message.viewOnce,
                  message.isImage || (message.type == "image" && message.pendingMediaKind == nil && !message.deleted) {
            // View-once photo: never rendered inline — a "① Photo" pill. The recipient taps it
            // to open the full-screen viewer EXACTLY once; after that it reads "Viewed" and is inert.
            // The sender's own pill is always inert (senders can't reopen).
            // 2026-09-24 decision D12: once consumeOnceImage has burned it, the message has no
            // imageUrl (so isImage is false); it still draws this pill, as "Viewed", on every device.
            let viewed = isViewedOnce || !message.isImage
            HStack(spacing: 8) {
                Image(systemName: viewed ? "circle.slash" : "1.circle")
                    .font(.system(size: 18, weight: .semibold))
                Text(viewed ? "Viewed" : "Photo")
                    .font(.system(size: 15, weight: .medium)).italic(viewed)
                metaRow   // time on EVERY bubble — the received pill was the one exception (audit)
            }
            .foregroundStyle((isMe ? onMyBubble : (dark ? Color.white : .black)).opacity(viewed ? 0.6 : 1))
            .padding(.horizontal, 15).padding(.vertical, 11)
            .background { bubbleSurface }
            .clipShape(Capsule())
            .overlay { bubbleRim(Capsule()) }
            .contentShape(Capsule())
            .onTapGesture {
                guard !isMe, !viewed, message.sendState == nil else { return }
                onTapImage(message)   // ThreadView marks it viewed when the viewer closes
            }
            // DOUBLE-TAP REACT, but ONLY where the single tap above is inert: your own view-once
            // photo, or one already viewed. Both are cases where a tap does nothing today, so there
            // is nothing to delay and nothing to mis-fire.
            //
            // Deliberately NOT offered on a received, unviewed one. A single tap there OPENS AND
            // CONSUMES the photo, and adding tap-counting would make every open wait to see whether
            // a second tap is coming — the same reason the ordinary photo bubble denies itself this
            // and hands it to the caption instead. A view-once pill has no caption, so the choice is
            // react or instant open, and instant open wins on the one that can be burned.
            // Long-press still reaches the reaction bar in every case.
            .highPriorityGesture(
                TapGesture(count: 2).onEnded {
                    guard isMe || viewed, message.sendState == nil, !restricted, !message.deleted else { return }
                    Haptics.impact(.light)
                    let quick = QuickReaction.current
                    onReact(myReaction == quick ? nil : quick)
                },
                including: (isMe || viewed) ? .all : .subviews
            )
        } else if message.isImage {
            // ONE bubble: the photo on top, the caption flush below, sharing a
            // single background + a single rounded outline — never two separate bubbles.
            // Media sizing algorithm (our own measure rules):
            // aspect clamped to [0.35, 2.857] (very tall/wide images clamp, squares fill
            // the box), the box height caps at the max media width, the CAPTION reserves only a MIN-width
            // floor (it never stretches or distorts the media beyond that), tiny originals never upscale,
            // and the caption wraps at the bubble width with 12pt insets.
            let hasCaption = !message.text.isEmpty
            // ⛔ A PORTRAIT PHOTO MAY RUN TALLER THAN THE BOX IS WIDE (owner, 2026-08-20, with
            // the two side-by-side shots), and the caption reserves only a min-width floor — see
            // `deliveredImageBox` for the full reasoning. Factored out (audit) so the pending
            // placeholder on the receiving side sizes identically and the bubble does not visibly
            // change size the instant the upload finishes.
            let box: CGSize = deliveredImageBox(hasCaption: hasCaption)
            VStack(alignment: .leading, spacing: 4) {
                replyQuote
                VStack(alignment: .leading, spacing: 0) {
                    Group {
                        if let data = message.localImageData, let ui = UIImage(data: data) {
                            Image(uiImage: ui).resizable().scaledToFill()          // optimistic local photo
                        } else if let url = message.imageUrl {
                            SecureImageView(imageUrl: url, enc: message.enc, cid: cid,
                                            placeholderHash: message.blurhash,
                                            // The inline thumbnail first, the blur behind it.
                                            placeholderImage: message.previewImage,
                                            gated: true)   // photos auto-download policy can hold this until tapped
                        } else {
                            Rectangle().fill(Color.gray.opacity(0.18))
                        }
                    }
                    .frame(width: box.width, height: box.height)
                    .clipped()   // a tall captioned photo fills+crops — never bleeds over the caption below
                    // Native zoom hero (same mechanism as the story close): the viewer grows out of this
                    // bubble and the drag-down dismiss shrinks back into it, following the finger.
                    .modifier(MediaRectReporter(id: message.id, scope: .chat))   // live bubble rect
                    .overlay {   // clean upload indicator (ring in a frosted disc)
                        // ⚠️ NOT ONCE THIS PHOTO'S OWN BYTES HAVE LANDED — see the video bubble above
                        // and `markItemDone`. This is the half ring the owner photographed.
                        if message.sendState == .sending, !mediaSend.isItemDone(message.rowId) {
                            ZStack {
                                Color.black.opacity(0.18)
                                UploadingRing(clientId: message.rowId)
                            }
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        // With a caption the time lives in the caption row; on a bare photo it floats on the image.
                        if !hasCaption {
                            metaRow
                                .padding(.horizontal, 7).padding(.vertical, 3)
                                .background(.black.opacity(0.35), in: Capsule())
                                .foregroundStyle(.white)
                                .padding(7)
                        }
                    }
                    // The whole photo rect must be the tap target. SecureImageView goes
                    // tap-transparent once loaded (allowsHitTesting(waitingTap)) so its gated-download
                    // tap doesn't block the viewer — but without this contentShape the parent had no
                    // hit area left, so tapping a loaded photo did nothing (couldn't open the viewer).
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if message.sendState == .failed { onResend(message) }
                        else { onTapImage(message) }   // uploading photos open too — the viewer shows the local copy
                    }
                    // Caption INSIDE the same bubble (the caption is the message body).
                    if hasCaption { captionBody(width: box.width) }
                }
                .frame(width: box.width)
                .background { bubbleSurface }
                .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
                .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
            }
        } else if let poll = message.poll {
            // POLL: question + options with live vote bars. Content is E2EE (rides the encrypted text
            // marker); votes live in a per-voter subcollection. Renders in a normal bubble.
            VStack(alignment: .leading, spacing: 8) {
                PollBubbleContent(poll: poll, cid: cid, messageId: message.id, isMe: isMe, dark: dark,
                                  canVote: message.sendState == nil)   // 2026-09-24 decision D-composer-1
                HStack { Spacer(); metaRow }
            }
            .foregroundStyle(isMe ? onMyBubble : (dark ? .white : .black))
            .padding(12)
            .frame(width: maxBubbleWidth * 0.9)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
        } else if let loc = message.locationCard {
            // ⛔ THE MAP IS THE CARD NOW — owner, 2026-08-24: "when I send a location, add a location
            // preview". It used to be a pin glyph over the raw coordinates, and a coordinate is the
            // one thing about a place that tells you nothing.
            //
            // The picture sits where a photo bubble's picture sits: flush to the top and the sides,
            // with the words below it under the same background and the same clip — one bubble, not
            // a card inside a card. See `LocationMapPreview` for why it is a rendered still rather
            // than a live map, and why its height is stated.
            //
            // ⚠️ THE COORDINATES ARE GONE FROM THE FACE OF IT, DELIBERATELY. What replaces them is
            // the map itself; the numbers were only ever standing in for it. The label keeps its
            // line, and a share with no label says "Location" as before.
            VStack(alignment: .leading, spacing: 0) {
                LocationMapPreview(lat: loc.lat, lon: loc.lon,
                                   width: maxBubbleWidth * 0.85,
                                   height: Self.locationMapHeight,
                                   dark: dark)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Image(systemName: "mappin.circle.fill")
                            .font(.system(size: 22))
                            .foregroundStyle(.red, isMe ? Color.white : Color.primary.opacity(0.9))
                        Text(loc.label ?? "Location").font(.system(size: 16, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 6)
                        Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).opacity(0.7)
                    }
                    HStack { Spacer(); metaRow }
                }
                .padding(12)
            }
            .foregroundStyle(isMe ? onMyBubble : (dark ? .white : .black))
            .frame(width: maxBubbleWidth * 0.85)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
            .contentShape(Rectangle())
            .onTapGesture {
                let q = (loc.label ?? "Shared Location").addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "Location"
                if let u = URL(string: "http://maps.apple.com/?ll=\(loc.lat),\(loc.lon)&q=\(q)") {
                    // WebLink deliberately does NOT sheet maps.apple.com: a shared location has to
                    // land in the Maps app with the pin on it, not on a web page.
                    WebLink.open(u)
                }
            }
        } else if let card = message.contactCard {
            // SHARED CONTACT card (user design): avatar + name + chevron, time+ticks, and a full-width
            // "message" pill that opens a chat with that contact. Rides the normal encrypted text
            // pipeline (a "fariin-contact:" marker), so no new message fields / rules changes.
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    AvatarView(name: card.name, photoUrl: card.photo, size: 44)
                    Text(card.name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                    // A shared contact is a recommendation from somebody you trust, which is exactly
                    // the shape a con takes. The mark belongs on the card, not only on the profile
                    // it opens.
                    VerifiedMark(uid: card.uid, size: 14)
                    Spacer(minLength: 6)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold)).opacity(0.7)
                }
                HStack { Spacer(); metaRow }
                Text("message")
                    .font(.system(size: 16, weight: .medium))
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .background((isMe ? Color.white.opacity(0.22) : Color.primary.opacity(0.08)), in: Capsule())
                    .contentShape(Capsule())
                    .onTapGesture { onTapContact(card.uid, card.name, card.photo) }
            }
            .foregroundStyle(isMe ? onMyBubble : (dark ? .white : .black))
            .padding(12)
            .frame(width: maxBubbleWidth)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
        } else if jumbomojiCount > 0, message.replyTo == nil || message.replyTo?.isStatus == true,
                  firstLinkURL == nil {
            // JUMBOMOJI — the reference app's behaviour, read from their source (2026-07-28) rather than eyeballed.
            //
            //   From the reference implementation (display-text sizing):
            //     public static let kMaxJumbomojiCount: Int = 5
            //     guard string.containsOnlyEmojiIgnoringWhitespace else { return 0 }
            //     let emojiCount = string.removeCharacters(characterSet: .whitespacesAndNewlines).count
            //     if emojiCount > kMaxJumbomojiCount { return 0 }
            //
            //   From the reference implementation (body-text font sizing) — multipliers on the body point size:
            //     1 → 3.5   2 → 3.0   3 → 2.75   4 → 2.5   5 → 2.25
            //
            //   From the reference implementation (message state):
            //     var isBorderlessJumbomojiMessage: Bool {
            //         isTextOnlyMessage && (bodyText?.isJumbomojiMessage == true)
            //     }
            //
            // Three things that fall out of those and are easy to get wrong: SIX or more emoji is a
            // completely ordinary message with a bubble (not "capped at 5"); whitespace is ignored for
            // the emoji-only test AND stripped before counting, so "🙂 🙂" is two; and borderless applies
            // only to a TEXT-ONLY message, so an emoji-only REPLY keeps its bubble — which is why the
            // quote and link-preview cases are excluded here rather than inside the count.
            //
            // EXCEPT a STORY reply (owner order): its quote is the card drawn ABOVE the bubble by
            // storyReplyHeader, never inside content — so nothing shares the bubble with the emoji
            // and there is no reason to box it. An emoji story reply renders exactly like an emoji
            // message, card on top.
            //
            // the reference app's borderless message keeps the bubble VIEW and makes it transparent
            // (isBubbleTransparent), so the text insets and the footer position are unchanged. Same here:
            // only the fill is dropped, so spacing and alignment match an ordinary bubble exactly.
            VStack(alignment: .trailing, spacing: 2) {
                Text(message.text)
                    .font(.system(size: Self.jumbomojiPointSize(jumbomojiCount)))
                    .foregroundColor(isMe ? onMyBubble : (dark ? .white : .black))
                metaRow
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
        } else {
            // Single-column Grid (the reference structure, ONE layout pass): the column hugs the WIDEST
            // row (usually the body text), and the reply quote's maxWidth:.infinity fills that column —
            // so a one-character reply never collapses into a tiny box above a wide message, and a long
            // quote still widens the bubble. This replaces the measured quoteFillWidth preference, which
            // broke inside the hosted cells (state reset on reconfigure + the pre-measured first pass
            // rendered before the measurement existed → the tiny box came back).
            // THE REFERENCE APP'S QUOTE/BUBBLE SIZING MODEL (verified from the reference implementation
            // source): MEASURE every part at its NATURAL width (quote truncates when long), the bubble
            // hugs the WIDEST part; RENDER with fill — the quote stretches to that hugged width.
            // In SwiftUI: an invisible natural-width TEMPLATE defines the hug (it wraps normally at the
            // proposed 72% cap, so long text + the timestamp reservation behave exactly like a plain
            // bubble — the fixedSize attempt fed the text its UNWRAPPED ideal, which clipped it and
            // painted the time over the words); the VISIBLE copy overlays it and fills. The overlay
            // cannot influence the host's size, so nothing is greedy. Quote internals untouched; its
            // one-line snippet keeps template and visible heights identical.
            VStack(alignment: .leading, spacing: 4) {
                replyQuote   // NATURAL width — measurement only (its 150pt floor applies)
                if let lp = message.linkPreview {
                    // Only what TRAVELLED with the message renders (the reference app's model) — no viewer-side
                    // fetch, so old messages without an embedded preview stay plain links.
                    LinkPreviewCard(preview: lp, cid: cid, isMe: isMe, dark: dark)
                }
                bodyLine     // natural width, wraps at the proposed bubble cap
            }
            .opacity(0)                       // template: measured, never seen
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .overlay(alignment: .topLeading) {
                VStack(alignment: .leading, spacing: 4) {
                    // FILL the hugged width — and it has to be the quote's OWN fillWidth knob, not a
                    // .frame() from out here. replyQuoteBox applies its tint with .background() at the end
                    // of its own chain, so a frame added by the caller lands AFTER the background is
                    // already sized: the box stayed content-sized and merely sat leading-aligned in a wider
                    // slot, leaving bare bubble to its right whenever the BODY was the wider part (user
                    // report: "when I reply short text the reply quote looks half, right side"). Same trap
                    // the voice bubble hit, which is why fillWidth exists.
                    replyQuoteBox(fillWidth: true)
                    // The embedded link-preview card (sender-fetched, travelled with the message).
                    if let lp = message.linkPreview {
                        LinkPreviewCard(preview: lp, cid: cid, isMe: isMe, dark: dark)
                    }
                    // Text + time: the invisible trailing reservation + overlaid time (the reference app does the
                    // same body/footer overlap). FILLED like the quote (user report): when the QUOTE
                    // drives the bubble width, an unstretched body line kept its trailing edge — and the
                    // time — mid-bubble; filling anchors the time to the bubble's right edge, always.
                    bodyLineFilled
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 10)
            .background { bubbleSurface }
            .clipShape(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous))
            .overlay { bubbleRim(UnevenRoundedRectangle(cornerRadii: bubbleCorners, style: .continuous)) }
        }
    }

    private var albumWidth: CGFloat { min(maxBubbleWidth, 300) }

    // Aspect (w/h) of album item i, for choosing the mosaic arrangement. 1 (square) when unknown.
    private func albumAspect(_ i: Int) -> CGFloat {
        if message.album.indices.contains(i), message.album[i].height > 0 {
            return CGFloat(message.album[i].width / message.album[i].height)
        }
        // AND THE RECEIVER'S ALBUM HAS NO `album` YET EITHER, while the tiles upload. It carries
        // `albumSizes` instead — the same proportions, written before anything was uploaded, for
        // exactly the reason described below: so the mosaic solves ONE arrangement and keeps it when
        // the real tiles land.
        if message.albumSizes.indices.contains(i),
           message.albumSizes[i].count == 2, message.albumSizes[i][1] > 0 {
            return CGFloat(message.albumSizes[i][0] / message.albumSizes[i][1])
        }
        // THE OPTIMISTIC ALBUM HAS NO `album` YET — it only has `localAlbum`, the preview JPEGs. Falling
        // through to 1 here meant every pending photo measured as a SQUARE, so the mosaic solved one
        // arrangement while sending and a completely different one the moment the server echo arrived
        // with real dimensions. That is the user's "pending uses one design, after sending uses another".
        //
        // The previews are the same pictures, so their proportions are already correct — read them
        // instead of guessing. Decoding just the header is enough for a size, and the result is cached by
        // the row's measured height, so this does not run per frame.
        if message.localAlbum.indices.contains(i),
           let ui = UIImage(data: message.localAlbum[i]), ui.size.height > 0 {
            return ui.size.width / ui.size.height
        }
        return 1
    }

    // Album MOSAIC (not a uniform grid): 2 = side-by-side (or stacked when the shots are
    // wide), 3 = one large + two stacked, 4 = 2×2, 5+ = 2×2 with a "+N" on the last. Photos crop-to-fill
    // their cells; the caption rides below in the SAME bubble (handled by the album branch).
    // THE MOSAIC, driven by the photos' real shapes (MediaGroupLayout, which is the reference app's algorithm
    // written as our own code — see that file's header).
    //
    // What this replaces: a switch on the COUNT with hardcoded fractions (W * 0.56, c * 1.2, 2x2 squares)
    // and a single `wide = albumAspect(0) > 1.15` test on the FIRST photo only. Every album therefore came
    // out roughly square whatever was in it, and nine tall photos and nine wide photos produced the same
    // grid (user: "Dont use always square, it must use the size of the picture").
    //
    // Now every item's aspect goes in, the solver returns exact frames, and they are placed absolutely.
    // Stacks cannot express this: a row's height depends on the ratios of the items IN it, so the
    // arrangement is solved first and laid out second.
    /// REAL album indices still visible to me. "Delete for Me" on one photo hides the synthetic
    /// "<messageId>-<index>" id, and every gallery honors that (expandedGalleryItems) — the chat's
    /// own grid was the last place the deleted photo still showed (audit). The solver keeps working
    /// on a plain 0..<count list; only the mapping back to the real item changes.
    private var visibleAlbumIndices: [Int] {
        let count = message.localAlbum.isEmpty ? message.album.count : message.localAlbum.count
        guard message.localAlbum.isEmpty else { return Array(0..<count) }   // optimistic: nothing hidden yet
        return (0..<count).filter { !HiddenMessages.isHidden("\(message.id)-\($0)") }
    }

    @ViewBuilder private var albumGrid: some View {
        let visible = visibleAlbumIndices
        let n = max(visible.count, 2)
        let shown = min(n, 10)   // the reference app's album ceiling; anything beyond rides a "+N" on the last tile
        let sizes = (0 ..< shown).map { CGSize(width: albumAspect(visible[safe: $0] ?? $0), height: 1) }
        // A square box: the width is the bubble's, and the height only bounds the hand-tuned 2/3/4
        // arrangements, exactly as the reference app bounds them.
        let solved = MediaGroupLayout.solve(itemSizes: sizes,
                                            maxSize: CGSize(width: albumWidth, height: albumWidth))
        ZStack(alignment: .topLeading) {
            ForEach(solved.tiles, id: \.index) { tile in
                // tile.index is a DISPLAY slot; everything below wants the real album index.
                albumTile(visible[safe: tile.index] ?? tile.index, tile.rect.width, tile.rect.height,
                          extra: tile.index == shown - 1 ? n - shown : 0)
                    .offset(x: tile.rect.minX, y: tile.rect.minY)
            }
        }
        .frame(width: solved.size.width, height: solved.size.height, alignment: .topLeading)
    }

    // Is album item `i` a video? (works for both the optimistic bubble and the delivered message)
    private func albumItemIsVideo(_ i: Int) -> Bool {
        if message.localAlbumIsVideo.indices.contains(i) { return message.localAlbumIsVideo[i] }
        if message.album.indices.contains(i) { return message.album[i].isVideo }
        return false
    }

    private func albumTile(_ i: Int, _ w: CGFloat, _ h: CGFloat, extra: Int = 0) -> some View {
        Group {
            if !message.localAlbum.isEmpty, message.localAlbum.indices.contains(i), let ui = UIImage(data: message.localAlbum[i]) {
                Image(uiImage: ui).resizable().scaledToFill()
            } else if message.album.indices.contains(i) {
                let it = message.album[i]
                // First tile only — see the note in `albumImage`.
                SecureImageView(imageUrl: it.imageUrl, enc: it.enc, cid: cid,
                                placeholderHash: i == 0 ? message.blurhash : nil,
                                placeholderImage: i == 0 ? message.previewImage : nil)   // photo, or video poster
            } else {
                Rectangle().fill(Color.gray.opacity(0.18))
            }
        }
        .frame(width: w, height: h).clipped()
        .overlay {
            // Video item → a play glyph + duration badge over its poster.
            //
            // NOT WHILE THE ALBUM IS STILL UPLOADING — the tile shows ITS OWN upload ring then (the
            // agreed per-item spec; the whole-bubble ring whose centre fought this badge's is gone).
            // A play badge means "this is ready, tap it", which is not true mid-upload anyway.
            if albumItemIsVideo(i), extra == 0, message.sendState != .sending {
                ZStack {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: min(w, h) * 0.28))
                        .foregroundStyle(.white.opacity(0.95))
                        .shadow(color: .black.opacity(0.4), radius: 3)
                    if message.album.indices.contains(i), message.album[i].duration > 0 {
                        VStack { Spacer(); HStack {
                            Text(albumVideoDuration(message.album[i].duration))
                                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.black.opacity(0.5), in: Capsule())
                            Spacer()
                        } }.padding(5)
                    }
                }
            }
            // WHILE SENDING: this tile's own ring, filling with this tile's own bytes (keys are
            // "clientId#index", written by sendAlbum/sendMixedAlbum), an X to cancel exactly this
            // item, and a dim once it is cancelled. One indicator per image was the owner's spec.
            //
            // NOT ONCE THIS ITEM IS DONE. `sendState` is per-MESSAGE — it stays `.sending` until
            // the whole batch commits — so a finished tile kept its overlay while siblings
            // uploaded, and with its bytes gone from UploadProgress the ring degraded to a
            // forever-spinner (his screenshot). `doneItems` is per-item truth: the overlay drops
            // the instant THIS transfer lands and the tile shows its plain preview.
            if message.sendState == .sending, extra == 0, let key = albumItemKey(i),
               !mediaSend.isItemDone(key) {
                if mediaSend.isItemCancelled(key) {
                    ZStack {
                        Color.black.opacity(0.55)
                        Image(systemName: "xmark")
                            .font(.system(size: min(w, h) * 0.2, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                } else {
                    ZStack {
                        Color.black.opacity(0.18)
                        // The X lives INSIDE the ring now (owner 2026-08-05: "the X should be
                        // placed inside the upload loading indicator"), the reference app's arrangement:
                        // one centred control that is both the progress and the cancel. The disc
                        // is the tap target. NOT a Button — a Button's press gesture claims
                        // touches inside a hosted cell and has locked chat scrolling before.
                        ZStack {
                            UploadingRing(clientId: key)
                            Image(systemName: "xmark")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 46, height: 46)
                        .contentShape(Circle())
                        .onTapGesture { mediaSend.cancelItem(key) }
                    }
                }
            }
            if extra > 0 {
                ZStack { Color.black.opacity(0.5); Text("+\(extra)").font(.title.weight(.bold)).foregroundStyle(.white) }
            }
        }
        .contentShape(Rectangle())
        // Each album CELL is its own zoom-hero source (same native transition as single photos/videos —
        // user spec). The synthetic per-item ids ("<msgId>-<i>") match the viewer covers' sourceIDs; the
        // +N cell taps through its own visible cell, so every open has a real source.
        // Album tiles reported a hero anchor but never a LIVE RECT, so drag-closing an album
        // photo had no destination: the copy drifted off into nothing instead of flying back
        // to its tile, which is what single photos have done all along.
        .modifier(MediaRectReporter(id: "\(message.id)-\(i)", scope: .chat))
        // Tapping a tile opens THAT item straight in the viewer (user rule, 2026-07-28): with 10 or
        // fewer items every photo is already visible in the mosaic, so a list screen in between is a
        // second tap for nothing. The album list sheet earns its place only when there is more than
        // the mosaic shows — an album of 11+ (old messages; new sends cap at 10) — or via a "+N"
        // overflow tile, whose whole meaning is "there is more to see than this grid".
        .onTapGesture {
            guard message.sendState == nil else { return }
            // The VISIBLE count (audit): `message.album.count` ignores items hidden by "Delete for
            // Me", so an 11-photo album with one hidden down to 10 visible still forced the list
            // sheet even though the mosaic shows every remaining tile with no "+N" overflow.
            if visibleAlbumIndices.count > 10 || extra > 0 { onOpenAlbum(message) }
            else { openAlbumItem(i) }
        }
    }

    private func albumVideoDuration(_ s: Double) -> String {
        // Clamped (audit C2 check): a chat cached by an older build can hold 1e300 here, and a bare
        // `Int(...)` of that traps.
        let t = MediaDuration.whole(s, rounded: true); return String(format: "%d:%02d", t / 60, t % 60)
    }

    // Tap an album photo → open the full-screen viewer paged over EVERY photo in the album (an
    // album opens as a swipeable gallery, starting on the tapped photo). Each album item becomes a
    // synthetic image Message so ImageViewerView can page through them.
    private func openAlbumItem(_ i: Int) {
        guard message.album.indices.contains(i) else { return }
        let it = message.album[i]
        // Video item → play it full-screen (synthetic video Message from its videoUrl/videoEnc, keyed by
        // a per-item id so VideoCache stores each album video separately).
        if it.isVideo, let vurl = it.videoUrl, let venc = it.videoEnc {
            let d: [String: Any] = ["type": "video", "videoUrl": vurl, "enc": venc.asDict,
                                    "thumbUrl": it.imageUrl, "thumbEnc": it.enc.asDict,
                                    "authorId": message.authorId, "width": it.width, "height": it.height,
                                    "duration": it.duration]
            // Mailman is already album-safe: groups never delete; in 1:1 the author (sender) never
            // deletes (guarded), so viewing your own album video keeps the server copy for the recipient.
            let vmsg = Message(id: "\(message.id)-\(i)", data: d, cid: cid, crypto: Crypto.shared)
            onTapVideo(vmsg)
            return
        }
        // Image items → page through ONLY the album's images (skip videos) in the full-screen gallery.
        let imageItems = message.album.enumerated().filter { !$0.element.isVideo }
        let gallery: [Message] = imageItems.map { idx, im in
            let data: [String: Any] = ["type": "image", "imageUrl": im.imageUrl, "enc": im.enc.asDict,
                                       "authorId": message.authorId, "width": im.width, "height": im.height]
            return Message(id: "\(message.id)-\(idx)", data: data, cid: cid, crypto: Crypto.shared)
        }
        onTapAlbum(gallery, "\(message.id)-\(i)")
    }

    /// Is the story this reply points at certainly gone?
    ///
    /// Decided LOCALLY, with no lookup: a story lives 24 hours (StoriesService posts every one with
    /// `expiresAt = now + 24h`), so a reply older than that cannot still have a story behind it. That
    /// makes the test free, correct without a network round trip, and right even offline. A reply that
    /// never captured a thumbnail is treated the same way, because there is nothing to show either.
    private func storyReplyExpired(_ reply: ReplyRef) -> Bool {
        if reply.storyThumbUrl?.isEmpty ?? true { return true }
        // DELETED counts as gone, not just the 24-hour clock (owner order): the author pulling
        // their story down should flip this card to "Story unavailable" the same as expiry —
        // before this, the card kept rendering a thumbnail whose story no longer existed (grey
        // box once the file was gone). The stories repository hears deletions AND expiries live,
        // and it is the exact resolution the card's TAP uses, so show and tap now agree. Absence
        // only counts once the repository has actually loaded — an empty unloaded repo would
        // otherwise read as "everything deleted" for the first beat of a cold start.
        let stories = StoriesRepository.shared
        if stories.didLoad, !stories.hasLive(storyId: reply.id, author: reply.authorId) { return true }
        return Date().timeIntervalSince(message.createdAt) > 24 * 3600
    }

    // The BIG floating story card above the bubble (status replies render here, not in the quote box):
    // secondary caption line, then a tall rounded story thumbnail that opens the status on tap.
    @ViewBuilder private func storyReplyHeader(_ reply: ReplyRef) -> some View {
        let me = AuthService.shared.uid
        VStack(alignment: isMe ? .trailing : .leading, spacing: 5) {
            Text(isMe ? (reply.authorId == me ? "You replied to your story" : "You replied to their story")
                      : (reply.authorId == me ? "Replied to your story" : "Replied to their story"))
                .font(.system(size: 12)).foregroundStyle(.secondary)
            if storyReplyExpired(reply) {
                // EXPIRED, AND IT SAYS SO. Before, an expired story left this header as a bare "You
                // replied to their story" line with nothing under it — the card simply vanished and the
                // reply read as though something had failed to load. A story is a 24-hour object, so
                // the honest thing is to state that it is gone rather than leave a hole where it was.
                Text("Story unavailable")
                    .font(.system(size: 12)).foregroundStyle(.tertiary)
            } else if let thumb = reply.storyThumbUrl, !thumb.isEmpty {
                // ACCENT BAR + CARD, the way a reply quote is built everywhere else in the app: a
                // rounded rule on the leading edge, then the quoted thing. The story card was the one
                // quote in the conversation that floated with no rule beside it (user's reference
                // screenshot has one), so it did not read as a quotation at all.
                HStack(alignment: .center, spacing: 9) {
                    Capsule()
                        .fill(Color.primary.opacity(0.35))
                        .frame(width: 5, height: 140)
                    // ~92x160 (measured from the reference): small enough to read as a story CARD,
                    // not a sent photo. Hairline stroke separates light stories from the wallpaper.
                    // fitCanvas: the WHOLE photo shows (aspect-fit over its own canvas), never a
                    // crop — the preview must show exactly what opening the story shows (6 people
                    // in the story = 6 people in the card, user rule). Threshold = the card's own
                    // aspect so a card-tall photo still fills edge-to-edge with no bars.
                    StoryImage(url: thumb, fitCanvas: true, cardFillThreshold: 140.0 / 80.0)
                        .frame(width: 80, height: 140)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                        // Unique per MESSAGE (two replies can quote the same story — two rectangles
                        // under one key would let the story fly home to the wrong bubble).
                        .modifier(ReplyStoryAnchor(active: storyQuoteOpens, id: "reply-\(message.id)",
                                                   cornerRadius: 14))
                        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .onTapGesture { onTapStory(reply.id, reply.authorId, "reply-\(message.id)") }
                }
            }
        }
        .padding(.bottom, 2)
    }

    /// The quote as used by most bubbles: its tinted box HUGS its content.
    @ViewBuilder private var replyQuote: some View { replyQuoteBox(fillWidth: false) }

    /// `fillWidth: true` stretches the tinted box to the full available width BEFORE the background is
    /// applied. The voice bubble is a fixed 212pt column, and the caller's `.frame(maxWidth: .infinity)`
    /// lands AFTER `.background()` inside the quote — so the tint stayed content-sized and the rest of
    /// the row was empty space to its right. Only the voice path opts in; every other bubble keeps the
    /// hugging behaviour untouched.
    @ViewBuilder private func replyQuoteBox(fillWidth: Bool) -> some View {
        if let reply = message.replyTo, !reply.isStatus {
            let fg = isMe ? onMyBubble : (dark ? Color.white : .black)
            // The original message (if still loaded) so a media reply shows its real thumbnail.
            let original = resolveReplyOriginal(reply.id)
            HStack(spacing: 7) {
                // Left accent line signalling a quoted reply.
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(fg.opacity(0.7))
                    .frame(width: 3)
                // Status reply → show the status thumbnail.
                if reply.isStatus, let thumb = reply.storyThumbUrl, !thumb.isEmpty {
                    StoryImage(url: thumb)
                        .frame(width: 30, height: 38)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                        // ⛔ ITS OWN KEY, NOT THE HEADER CARD'S. Unique per MESSAGE was right and not
                        // enough: ONE message can carry BOTH anchors — the big "replied to their
                        // story" card above the bubble and this small thumbnail inside the quote —
                        // and `MediaOpenRects` holds one view per key. They were both `reply-<id>`,
                        // so whichever mounted last owned the key and the story flew out of the
                        // wrong one of the two. That is the owner's "sometimes it opens from the
                        // top". Two views, two keys, and each tap names the one it is on.
                        .modifier(ReplyStoryAnchor(active: storyQuoteOpens, id: "replyquote-\(message.id)",
                                                   cornerRadius: 5))
                } else if !replyOriginalGone, let o = original, !o.deleted {
                    // Photo / GIF / video / album reply → real thumbnail (reference-style preview).
                    // Never for a deleted original: its thumbnail is gone from Storage, so this would
                    // draw an empty box next to the words saying it was deleted.
                    replyMediaThumb(o)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(reply.authorId == AuthService.shared.uid ? "You" : nameFor(reply.authorId))
                        .font(.caption.weight(.semibold)).foregroundStyle(fg.opacity(0.9))
                    Text(replyOriginalGone ? "This message was deleted" : replyLabel(reply: reply, original: original))
                        .font(.caption).lineLimit(1).foregroundStyle(fg.opacity(0.75))
                }
                // MINIMUM quote width (reference behavior): a one-character quote never renders as a tiny
                // box, even in media/voice bubbles where there's no wide body to stretch to. Leading-aligned
                // so the accent line, name, and snippet stay put regardless of content length.
                .frame(minWidth: 150, alignment: .leading)
            }
            .frame(maxWidth: fillWidth ? .infinity : nil, alignment: .leading)
            // ONE HEIGHT, ALWAYS — only the width varies (explicit user request 2026-07-28, with a
            // screenshot of one quote rendering three times taller than its neighbour).
            //
            // The cause was that this box could be STRETCHED by its parent. The accent line is a
            // RoundedRectangle with only a width, and a Shape accepts any height it is offered, so the
            // whole HStack was vertically flexible. In the text bubble the quote sits in a VStack that is
            // laid out inside the bubble's measured template height, and a VStack hands leftover height to
            // whichever child will take it — this one. So the quote silently grew to absorb whatever slack
            // the body text left behind, which is why the tall example was the bubble with the long body.
            //
            // A definite height ends that: a fixed frame cannot be stretched, no matter what proposes to
            // it, and it also guarantees the invisible measurement template and the visible copy are the
            // same height by construction. 38 is the tallest thing the box ever holds (the status
            // thumbnail), so nothing clips.
            .frame(height: 38)
            .padding(.horizontal, 8).padding(.vertical, 5)
            // In the text bubble the Grid stretches this to the bubble's content width (fill); elsewhere it
            // hugs content with the minWidth floor above. Long snippets truncate at the bubble width.
            // Tint the quote box with the (contrasting) text color so it's always visible —
            // the old white tint vanished on the white "mine" bubble in dark mode.
            .background(fg.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(Rectangle())
            .onTapGesture {
                // The quote's OWN anchor, so the flight leaves from this thumbnail and lands back
                // on it — see the note on its `ReplyStoryAnchor`.
                if reply.isStatus { onTapStory(reply.id, reply.authorId, "replyquote-\(message.id)") }
                else { onJumpTo(reply.id) }                                  // jump to the original message
            }
            // Publishes this box's window rect so the list's tap-to-dismiss refuses to begin here: the
            // (Step-6 removal: the KeyboardSafeTapArea rect-publishing is gone with the UIKit tap
            // system; the quote keeps the keyboard via the deferred-dismiss cancel in jumpTo instead.)
        }
    }

    // A small thumbnail of the replied-to media (photo / GIF / video / album), 34pt like the reference app.
    @ViewBuilder private func replyMediaThumb(_ o: Message) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        Group {
            if o.isImage, let url = o.imageUrl {
                SecureImageView(imageUrl: url, enc: o.enc, cid: cid)
            } else if o.isAlbum, let first = o.album.first {
                SecureImageView(imageUrl: first.imageUrl, enc: first.enc, cid: cid)
            } else if o.isGif, let url = o.imageUrl {
                AnimatedGifView(url: url)
            } else if o.isVideo, let url = o.thumbUrl {
                SecureImageView(imageUrl: url, enc: o.thumbEnc, cid: cid)
                    .overlay { Image(systemName: "play.circle.fill").font(.system(size: 14)).foregroundStyle(.white).shadow(radius: 2) }
            } else {
                EmptyView()
            }
        }
        .frame(width: 34, height: 34)
        .clipShape(shape)
    }

    // The one-line label under the author: the original's caption if it has one, else a clean type
    // word ("Photo"/"GIF"/"Video"/"Photos") when we have the original, else the stored text snippet.
    private func replyLabel(reply: ReplyRef, original o: Message?) -> String {
        if reply.isStatus { return "Status" }
        // The quote is a SNAPSHOT baked into the replying message, so deleting the original left its
        // words still readable inside every reply to it. That defeats the delete. We cannot rewrite
        // someone else's message to fix it, but we can refuse to render the stale copy once we can
        // see the original is gone.
        if o?.deleted == true { return "This message was deleted" }
        if let o, o.isImage || o.isGif || o.isVideo || o.isAlbum {
            if !o.text.isEmpty { return quoteSafeLabel(o.text) }   // caption wins
            if o.isAlbum { return "Photos" }
            if o.isGif { return "GIF" }
            if o.isVideo { return "Video" }
            return "Photo"
        }
        return reply.text.isEmpty ? "Message" : quoteSafeLabel(reply.text)
    }
}

/// Marks a reply-quote thumbnail as the story flight's source.
///
/// It used to declare a `matchedTransitionSource` for Apple's zoom. The quote opens through
/// `StoryDoor` now, so what it has to publish is a rectangle and a corner radius — `cornerRadius` is
/// the one the caller actually draws the thumbnail with (14 on the big quote, 5 on the small one), so
/// the story lands on the shape that is there rather than on a number this modifier guessed.
///
/// `active` is what the optional namespace used to be: a bubble that was not given one is a bubble
/// whose thumbnail is not a door, and it must not register a rect any more than it should have
/// claimed a hero id. It is constant for the view's lifetime, so the branch never changes identity.
private struct ReplyStoryAnchor: ViewModifier {
    let active: Bool
    let id: String
    var cornerRadius: CGFloat = 14
    func body(content: Content) -> some View {
        if active {
            content.modifier(MediaRectReporter(id: id, scope: .storyRow, cornerRadius: cornerRadius))
        } else {
            content
        }
    }
}

// In-list typing indicator: a received-style bubble with three waving dots.
// "Recording a voice note" indicator: received-style bubble, accent mic + three sound bars rising
// and falling in turn. Our own design (owner's rule: study the references, then draw our own) —
// the bars say "sound", where the dots would have said "typing".
/// ⛔ THE RETRY WIRING LIVES OUT HERE BECAUSE `body` HAS NO ROOM LEFT.
///
/// Two plain modifiers — an `onReceive` and an `onChange` — appended to ThreadView's body chain were
/// enough to tip it over: "the compiler is unable to type-check this expression in reasonable time"
/// (build 32919542500). That chain is already at the budget, which is why the file resets complexity
/// with `AnyView` boundaries elsewhere and why `chatListRow` was extracted from its own call site.
///
/// One modifier taking two METHOD REFERENCES costs the type-checker almost nothing: the closures are
/// not inline expressions any more, they are named functions on the view.
private struct RetrySweep: ViewModifier {
    let itemCount: Int
    let onNetworkBack: () -> Void
    let onFirstLoad: () -> Void
    /// 2026-10-20 (owner): the Firestore client was swapped (`FirestoreHub.swapped`).
    let onClientSwap: () -> Void

    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .networkCameBack)) { _ in onNetworkBack() }
            .onReceive(NotificationCenter.default.publisher(for: FirestoreHub.swapped)) { _ in onClientSwap() }
            .onChange(of: itemCount) { _, _ in onFirstLoad() }
    }
}

/// 0 -> 1 -> 0 eased, one cycle per `period` seconds, starting `delay` late. The bouncing bars
/// below run on this through a timeline, never repeatForever (iOS 26 deadlock; audit H3).
private func pulse(_ date: Date, period: Double, delay: Double) -> CGFloat {
    let t = (date.timeIntervalSinceReferenceDate - delay).truncatingRemainder(dividingBy: period * 2)
    let x = (t < 0 ? t + period * 2 : t) / period
    let up = x < 1 ? x : 2 - x
    return CGFloat(up * up * (3 - 2 * up))
}

struct RecordingBubble: View {
    let dark: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "mic.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.fariinAction)
            TimelineView(.animation) { ctx in
                HStack(spacing: 3) {
                    ForEach(0..<3, id: \.self) { i in
                        Capsule().fill(Color.fariinAction)
                            .frame(width: 3, height: 14)
                            .scaleEffect(y: 0.35 + 0.65 * pulse(ctx.date, period: 0.5, delay: Double(i) * 0.15))
                    }
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(Theme.received(dark))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

struct TypingBubble: View {
    let dark: Bool

    var body: some View {
        HStack {
            TimelineView(.animation) { ctx in
                HStack(spacing: 4) {
                    ForEach(0..<3, id: \.self) { i in
                        let p = pulse(ctx.date, period: 0.6, delay: Double(i) * 0.2)
                        Circle().fill(Color.secondary)
                            .frame(width: 7, height: 7)
                            .scaleEffect(0.5 + 0.5 * p)
                            .opacity(0.4 + 0.6 * p)
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(Theme.received(dark))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            Spacer(minLength: 0)
        }
    }
}


// Message long-press confirmations (Delete + Report) extracted into their own modifier
// so ThreadView's already-large body stays under the SwiftUI type-checker's limit.
private struct MessageActionDialogs: ViewModifier {
    let cid: String
    let title: String
    let me: String
    @Binding var pendingDelete: Message?
    var onDeleteForMe: (Message) -> Void = { _ in }
    /// Show the bubble as deleted immediately. False = nothing to undo if the server then refuses.
    var onMarkDeleted: (Message) -> Bool = { _ in false }
    /// The server refused: take that back.
    var onRestoreDeleted: (Message) -> Void = { _ in }
    /// 2026-09-24 feature-audit (delete-message): ThreadView's `canDeleteForEveryone`, so a group
    /// admin holding "Delete messages" is offered it on other members' messages too.
    var canDeleteForEveryone: (Message) -> Bool = { _ in false }
    /// owner 2026-10-18: an admin deleting someone else's message in a group gets AdminDeleteSheet,
    /// not the alert below. `adminRequestFor` is ThreadView's test (nil = the alert as before).
    @Binding var adminDeleteRequest: AdminDeleteRequest?
    var adminRequestFor: ([Message]) -> AdminDeleteRequest? = { _ in nil }
    var conversation: Conversation?
    var loadedByAuthor: ([Message]) -> [String: [String]] = { _ in [:] }
    var onAdminProceed: (AdminDeleteOutcome) -> Void = { _ in }
    @State private var deleteFailed = false

    /// A channel post I may delete for everyone: the glass confirm, not the alert below.
    private func channelConfirm(_ m: Message) -> Bool {
        conversation?.isChannel == true && canDeleteForEveryone(m)
    }

    private func deleteForEveryone(_ m: Message) {
        // The bubble becomes a tombstone NOW, and the server work runs behind it.
        // deleteMessage reads the doc before writing (it needs the Storage urls),
        // so waiting for it meant a whole network round trip with nothing moving
        // on screen — the owner read that as the delete not working at all.
        let undoable = onMarkDeleted(m)
        Task {
            // Say so when the server refuses, and put the message back. An
            // optimistic tombstone left standing over a message that still exists
            // for the other person is a worse lie than the old dead button.
            if await !ChatService.deleteMessage(cid: cid, messageId: m.id) {
                if undoable { onRestoreDeleted(m) }
                deleteFailed = true
            }
        }
    }

    func body(content: Content) -> some View {
        content
            // owner 2026-10-18: the long-press Delete on another member's message, as a group admin.
            // The alert's binding below never goes up for these, so it cannot flash first.
            .onChange(of: pendingDelete?.id) { _, id in
                guard id != nil, let m = pendingDelete else { return }
                // owner 2026-11-11: a channel post I may delete gets the centred glass confirm.
                if channelConfirm(m) {
                    pendingDelete = nil
                    GlassConfirmDoor.show(title: "Delete this post?",
                                          message: "It will be removed for all followers.",
                                          confirm: "Delete") { deleteForEveryone(m) }
                    return
                }
                guard let r = adminRequestFor([m]) else { return }
                pendingDelete = nil
                adminDeleteRequest = r
            }
            .sheet(item: $adminDeleteRequest) { r in
                if let c = conversation {
                    AdminDeleteSheet(conv: c, me: me, selected: r.messages,
                                     loadedByAuthor: loadedByAuthor(r.messages),
                                     onProceed: onAdminProceed)
                }
            }
            .alert("Couldn't delete for everyone", isPresented: $deleteFailed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The server refused the delete. The message is still there for both of you.")
            }
            // Native alert (the confirmationDialog rendered as an anchored popover on iOS 26). My own
            // message → "Delete for Everyone" (removes the doc) + "Delete for Me" (local hide);
            // someone else's → "Delete for Me" only.
            .alert(conversation?.isChannel == true ? "Delete this post?" : "Delete this message?",
                   isPresented: Binding(get: { pendingDelete.map { adminRequestFor([$0]) == nil && !channelConfirm($0) } ?? false },
                                        set: { if !$0 { pendingDelete = nil } })) {
                if let m = pendingDelete {
                    // NOT for an unsent message (audit): its id is a local clientId, so the server
                    // call hits a doc that does not exist, is refused, and the failure alert then
                    // claims "still there for both of you" about a message that was never delivered.
                    // Delete for Me cancels it properly (see ThreadView.deleteForMe).
                    // NOT for a tombstone either (owner order): it was already deleted for everyone;
                    // the only thing left to do is clear the marker from your own side.
                    // NOT for a call record either: `callRow` draws the bubble from the call fields
                    // and never looks at `deleted`, so a tombstone there would remove the row for
                    // the other person and leave mine looking untouched. A call goes from my own
                    // side only, which is what the phone's own call log does.
                    // 2026-09-24 feature-audit: the same four refusals, plus the admin right, now
                    // live in ThreadView.canDeleteForEveryone (shared with the selection bar).
                    // ⛔ A GROUP OFFERS ONLY "for Everyone" (owner 2026-10-26): a group is not two
                    // people, so a delete there removes it for all. An unsent one is only mine.
                    let inGroup = conversation?.isGroup ?? !cid.contains("_")
                    if canDeleteForEveryone(m) {
                        Button("Delete for Everyone", role: .destructive) {
                            deleteForEveryone(m)
                            pendingDelete = nil
                        }
                    }
                    if !inGroup {
                        Button("Delete for Me", role: .destructive) {
                            onDeleteForMe(m); pendingDelete = nil
                        }
                    } else if m.sendState != nil {
                        Button("Delete", role: .destructive) {
                            onDeleteForMe(m); pendingDelete = nil
                        }
                    }
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            }
    }
}

// Recording timer + waveform isolated into their OWN views, so the AudioRecorder's 20Hz
// updates re-render only these tiny views — never ThreadView's body (which would re-render
// the whole message list on every tick: the cause of voice-recording stutter/frame drops).
// Audio-reactive recording halo, isolated so its 30 Hz metering re-render never touches the mic
// button (which owns the drag-to-lock offset). Breathes continuously and swells with the live level.
// Identifiable wrapper so a decrypted file can drive a .sheet(item:).
struct PreviewFile: Identifiable { let id = UUID(); let url: URL }
struct PDFDocWrap: Identifiable { let id = UUID(); let url: URL; let title: String }

// Native document preview (QuickLook) for a received file.
// The document preview as a proper SHEET page: rounded top, visible grabber, and a glass close
// button (QuickLook's own Done bar doesn't render inside a plain sheet, and the scrolling content
// eats the swipe-down — the bare preview was unclosable).
struct FilePreviewSheet: View {
    let url: URL
    /// Off in a Restricted chat (No Saving).
    var canShare: Bool = true
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        FilePreview(url: url)
            // ⛔ SHARE THE FILE — owner, 2026-10-03, a zip open with only the ✕: "no option to share
            // the file". QuickLook's own share button lives in the bar that does not render inside
            // this sheet, so the system share sheet is offered here, with the real file: Save to
            // Files, AirDrop, other apps. Same glass circle as the ✕, on the other side.
            .overlay(alignment: .topLeading) {
                if canShare {
                    ShareLink(item: url) {
                        Image("ic_link_share").renderingMode(.template).resizable().scaledToFit().frame(width: 22, height: 22)
                            .foregroundStyle(.primary)
                            .frame(width: 40, height: 40)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 10).padding(.leading, 12)
                    .accessibilityLabel("Share")
                }
            }
            .overlay(alignment: .topTrailing) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary)
                        .frame(width: 40, height: 40)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .padding(.top, 10).padding(.trailing, 12)
            }
            .presentationDragIndicator(.visible)
    }
}

/// ⛔ APPLE'S OWN FILE PAGE — owner, 2026-10-04, a screenshot of the system QuickLook page (title
/// with its ⌄ menu, ✕, share at the bottom): "use the Apple page, now you use a custom page, make it
/// like the reference". QuickLook presented by itself, full screen, not wrapped in a sheet, so its
/// own bar and buttons render. Holds its one file as its own data source (QuickLook keeps it weak).
final class SingleFilePreviewController: QLPreviewController, QLPreviewControllerDataSource {
    private let fileURL: URL
    init(url: URL) {
        fileURL = url
        super.init(nibName: nil, bundle: nil)
        dataSource = self
        // OVER the chat, not instead of it — owner, 2026-10-04 on 825: closing a file sometimes
        // landed on the chat list. `.fullScreen` takes the presenting screens out of the window, the
        // chat page reads that as being left, and the navigation went back with it. With
        // `.overFullScreen` the chat stays exactly where it was underneath.
        modalPresentationStyle = .overFullScreen
    }
    required init?(coder: NSCoder) { fatalError() }
    func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
    func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
        fileURL as NSURL
    }

    @MainActor static func present(_ url: URL) {
        guard let top = WebLink.topViewController() else { return }
        // A file page already up (or on its way) is never covered by a second one.
        if top is SingleFilePreviewController { return }
        // ⛔ A .md OR .txt FILE OPENS AS A READ PAGE in our browser sheet (owner 2026-11-10: the
        // system preview showed the raw "# | **" characters). Too big or unreadable: the preview.
        if MarkdownHTML.isMarkdown(url) || MarkdownHTML.isPlainText(url) {
            if top is InAppBrowserViewController { return }
            if let page = MarkdownHTML.page(for: url) {
                top.present(InAppBrowserViewController(document: url, html: page.html, title: page.title), animated: true)
                return
            }
        }
        top.present(SingleFilePreviewController(url: url), animated: true)
    }
}

/// Which files are being fetched for opening right now (see `openFile`).
@MainActor enum FileOpenGate {
    private static var busy = Set<String>()
    static func begin(_ id: String) -> Bool { busy.insert(id).inserted }
    static func end(_ id: String) { busy.remove(id) }
}

struct FilePreview: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController(); c.dataSource = context.coordinator; return c
    }
    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// DISPLAY-TIME guard for reply-quote snippets (file scope — used by MessageBubble AND ThreadView):
// quotes persisted BEFORE the safeText fix carry the raw "fariin-…:" marker forever (encrypted
// snapshots) — map them to friendly labels when rendering, so old quotes clean up too.
/// The line a reply SEALS about the message it is quoting.
///
/// This was written out as the same nested ternary in three send paths (text, photo, voice), and
/// that is exactly how a call came to be quoted as the bare word "Message": the chain fell through
/// to `safeText`, and a call record's text field is empty by construction. One copy now, so the next
/// message type is described once instead of three times, or twice and forgotten.
func replyQuoteText(_ m: Message) -> String {
    if m.isCall { return m.callVideo ? "📹 Video call" : "📞 Voice call" }
    if m.isAlbum { return "📷 Photos" }
    if m.isImage { return m.viewOnce ? "View-once photo" : "📷 Photo" }
    if m.isVideo { return "🎥 Video" }
    if m.isAudio { return "🎤 Voice message" }
    if m.isFile { return "📄 \(m.fileName ?? "Document")" }
    if m.isGif { return "GIF" }
    if m.isSticker { return StickerSend.label(emoji: m.stickerEmoji) }   // 2026-10-17 chat stickers
    return m.safeText
}

func quoteSafeLabel(_ t: String) -> String {
    if t.hasPrefix(Message.contactMarker) { return "Contact" }
    if t.hasPrefix(Message.locationMarker) { return "Location" }
    if t.hasPrefix(Message.pinMarker) { return "📌 Pinned a message" }
    if t.range(of: Message.featureMarkerPattern, options: .regularExpression) != nil { return "Message" }
    return t
}

// MARK: - Jumbomoji detection (the reference app's rules, read from the reference app-iOS source 2026-07-28)

// the reference app keeps a hand-maintained table of emoji scalar ranges and binary-searches it
// (`UnicodeScalar.isEmoji` in String+SSK.swift). Swift exposes the same information through Unicode
// properties, so this asks the Unicode tables directly instead of shipping a table that goes stale every
// time Unicode adds emoji. The one correction their table also makes: ASCII digits, '#' and '*' report
// `isEmoji == true` but are not emoji on their own — they only become one inside a keycap sequence.
private extension Unicode.Scalar {
    var isEmojiScalar: Bool {
        if properties.isEmojiPresentation { return true }
        if value == 0xFE0F { return true }                        // variation selector-16 (emoji presentation)
        if value == 0x20E3 { return true }                        // combining enclosing keycap
        if (0x1F3FB...0x1F3FF).contains(value) { return true }     // skin-tone modifiers
        if (0x1F1E6...0x1F1FF).contains(value) { return true }     // regional indicators (flags)
        if (0xE0020...0xE007F).contains(value) { return true }     // tag characters (subdivision flags)
        return properties.isEmoji && value > 0x238C
    }
    var isZeroWidthJoiner: Bool { value == 0x200D }
}

extension String {
    /// the reference app's `containsOnlyEmojiIgnoringWhitespace`:
    ///     return self.allSatisfy { $0.isEmoji || $0.isZeroWidthJoiner || $0.properties.isWhitespace }
    var containsOnlyEmojiIgnoringWhitespace: Bool {
        guard !unicodeScalars.isEmpty else { return false }
        return unicodeScalars.allSatisfy { $0.isEmojiScalar || $0.isZeroWidthJoiner || $0.properties.isWhitespace }
    }

    /// the reference app's `DisplayableText.jumbomojiCount(in:)`, including its two easily-missed details: whitespace
    /// is ignored for the emoji-only test AND stripped before counting (so "X Y" is two, not three), and
    /// SIX or more returns 0 — an ordinary message with a bubble, not a count capped at five.
    var jumbomojiCount: Int {
        guard containsOnlyEmojiIgnoringWhitespace else { return 0 }
        let count = filter { !$0.isWhitespace }.count   // grapheme clusters, so a ZWJ family is one
        guard count > 0, count <= 5 else { return 0 }   // the reference app: kMaxJumbomojiCount = 5
        return count
    }
}

/// Bumps the day tick on midnight / time zone / locale changes (owner audit 2026-10-06 chat #73).
/// A modifier of its own so ThreadView's `body` stays inside the type-checker's budget.
private struct DayTickWatcher: ViewModifier {
    @Binding var tick: Int
    func body(content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                tick &+= 1
            }
            // These two are not promised on the main thread, so they are hopped there first.
            .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
                DispatchQueue.main.async { tick &+= 1 }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in
                DispatchQueue.main.async { tick &+= 1 }
            }
    }
}

/// The pinned bar's pin button menu, in UIKit (see the note at its call site in `pinnedBar`). A clear
/// button laid over the drawn glass circle; the menu opens on a tap, as the SwiftUI one did.
private struct PinBarMenuButton: UIViewRepresentable {
    var canUnpin: Bool
    var onUnpin: () -> Void
    var onSeeAll: () -> Void

    final class Coordinator {
        var onUnpin: () -> Void = {}
        var onSeeAll: () -> Void = {}
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIButton {
        let b = UIButton(type: .custom)
        b.backgroundColor = .clear
        b.showsMenuAsPrimaryAction = true
        b.accessibilityLabel = "Pinned message options"
        return b
    }

    func updateUIView(_ b: UIButton, context: Context) {
        // The coordinator holds the latest closures, so the menu always acts on the pin on screen now.
        context.coordinator.onUnpin = onUnpin
        context.coordinator.onSeeAll = onSeeAll
        let c = context.coordinator
        var items: [UIMenuElement] = []
        if canUnpin {
            items.append(UIAction(title: "Unpin", image: UIImage(systemName: "pin.slash")) { _ in c.onUnpin() })
        }
        items.append(UIAction(title: "See All", image: UIImage(systemName: "list.bullet")) { _ in c.onSeeAll() })
        b.menu = UIMenu(children: items)
    }
}

/// ⛔ OPENING A CHAT CRASHED ON iOS 27 — owner 2026-10-14, builds 919 and 920, two crash reports,
/// both EXC_BAD_ACCESS "stack guard region" on the main thread while a chat was being pushed. Read
/// from the build's dSYM: `body → threadContent → threadPickers → D → C → B → A → threadCovers →
/// navigationBar`, nine computed views called one inside another, each frame holding copies of this
/// very large view, and the main thread's stack (about 1 MB) ran out right there.
///
/// A computed property is called INLINE, inside its caller's frame. A `View` struct's body is not:
/// SwiftUI evaluates it in its own update. Wrapping a link of the chain in `SplitBody` turns one
/// nine-deep call into three short ones without changing what is drawn: the closure reads the same
/// `self` the computed property did, and @State still lives in ThreadView.
private struct SplitBody<Content: View>: View {
    let content: () -> Content
    var body: some View { content() }
}

/// The attach sheet's grid when photos and videos are off for me: an icon and one line, on the
/// sheet's own background, centred above the source bar.
private struct AttachMediaOffNotice: View {
    let text: String
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.badge.exclamationmark")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
        .background(Color(uiColor: .systemGroupedBackground))
        .accessibilityElement(children: .combine)
    }
}


/// ⛔ STATE THAT LIVES ON THE HEAP (crash reports builds 1073 and 1074, "Thread stack size exceeded"
/// while a chat was pushed). SwiftUI copies the whole chat view, every @State inline, at each of the
/// ~20 graph levels it walks when a chat opens; ThreadView was 20 KB, most of it a dozen optional
/// whole messages (1.1 KB each), and the 1 MB main-thread stack ran out. This keeps the value in a
/// small observable box, so the view carries a reference instead. Reads and writes behave like
/// @State: a write redraws whatever read it.
@propertyWrapper
struct HeapState<Value>: DynamicProperty {
    @State private var box: HeapStateBox<Value>
    init(wrappedValue: Value) { _box = State(initialValue: HeapStateBox(wrappedValue)) }
    var wrappedValue: Value {
        get { box.value }
        nonmutating set { box.value = newValue }
    }
    var projectedValue: Binding<Value> {
        let b = box
        return Binding(get: { b.value }, set: { b.value = $0 })
    }
}

/// The in-chat search field with its own text (perf audit T4). Every key used to be a write to the
/// chat's own state and so a pass over the whole chat screen; now a key redraws this field, and the
/// chat is told the trimmed term once typing has paused for 250 ms. A term too short to search (and
/// the empty field after Clear) goes at once, so the results clear without the wait. Submit sends
/// the term at once too, so the Search key acts on what is in the field.
struct InChatSearchField: View {
    var focus: FocusState<Bool>.Binding
    let onTerm: (String) -> Void
    let onSubmit: () -> Void
    @State private var text = ""
    @State private var pending: Task<Void, Never>?

    var body: some View {
        TextField("Search", text: $text)
            .font(.system(size: 17))   // native search-field text
            .focused(focus)
            .submitLabel(.search)
            .onSubmit {
                pending?.cancel(); pending = nil
                onTerm(text.trimmingCharacters(in: .whitespaces))
                onSubmit()
            }
            .autocorrectionDisabled()
            .onChange(of: text) { _, v in
                pending?.cancel(); pending = nil
                let t = v.trimmingCharacters(in: .whitespaces)
                guard t.count >= 2 else { onTerm(t); return }
                pending = Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled else { return }
                    onTerm(t)
                }
            }
            .onDisappear { pending?.cancel(); pending = nil }
        if !text.isEmpty {
            Button { text = "" } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
                    // 32pt real target + contentShape: the bare 16pt glyph was nearly impossible
                    // to hit (only opaque pixels hit-test without a contentShape).
                    .frame(width: 32, height: 32).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear")   // audit: an icon-only button had nothing for VoiceOver
        }
    }
}

/// What the chat screen keeps for the life of the screen without observing it (perf audit T2/T8).
/// It publishes nothing itself, so holding it as a `@StateObject` never redraws the screen; the
/// views that need one of its parts live observe that part.
final class ThreadChrome: ObservableObject {
    let keyboard = KeyboardWatcher()
    let lift = ComposerLiftBox()
    let composer = ComposerLive()
}

/// How far the composer stands above the keyboard or the safe-area line, from the list controller
/// that places it (perf audit T2). Observed only by `LiftReader`s.
final class ComposerLiftBox: ObservableObject {
    @Published private(set) var lift: CGFloat = 48
    /// False while the value arrives as a stream (a finger dragging the keyboard, one report a frame):
    /// those moves are followed 1:1 instead of each starting the keyboard's curve again.
    private(set) var animated = true
    private var lastAt: CFTimeInterval = 0
    func set(_ v: CGFloat) {
        guard abs(v - lift) > 0.01 else { return }
        let now = CACurrentMediaTime()
        animated = now - lastAt > 0.1
        lastAt = now
        lift = v
    }
}

/// Reads the composer lift for one overlay, so a lift change redraws that overlay only.
struct LiftReader<Content: View>: View {
    @ObservedObject var box: ComposerLiftBox
    @ViewBuilder let content: (_ lift: CGFloat, _ animated: Bool) -> Content
    var body: some View { content(box.lift, box.animated) }
}

/// The search bar's system chrome, following the keyboard live (perf audit T8).
struct KeyboardUpChrome: ViewModifier {
    @ObservedObject var keyboard: KeyboardWatcher
    func body(content: Content) -> some View { content.systemBarChrome(keyboardUp: keyboard.height > 0) }
}

/// One chat's row of the chat list, as the open chat needs it (perf audit T5).
struct ListedConversation: Equatable {
    var conv: Conversation?
    var title: String?
    var photo: String?
    init(_ c: Conversation?) {
        let me = AuthService.shared.uid ?? ""
        conv = c
        title = c?.displayName(me)
        photo = c?.displayPhoto(me)
    }
}

/// Reads the whole chat list so the open chat does not have to (perf audit T5). Its body is the only
/// thing that re-runs when any chat changes; the chat hears about it only when its own row, title
/// or photo (names are read live from the contacts here, as the header did) is different.
struct OneConversationWatch: View {
    let cid: String
    let onChange: (ListedConversation) -> Void
    var body: some View {
        let v = ListedConversation(ConversationsRepository.shared.conversations.first { $0.id == cid })
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .onChange(of: v, initial: true) { _, nv in onChange(nv) }   // initial: a change between init and appear
    }
}

@Observable
final class HeapStateBox<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}
