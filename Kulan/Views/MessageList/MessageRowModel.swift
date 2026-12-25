import UIKit

// ===== The resolved, SwiftUI-free description of one row in the message list =====
//
// ThreadView owns the context — who I am, the wallpaper, the chat colour, the group roster, the
// cluster arithmetic — and resolves all of it into one of these. A cell never reaches back into app
// state to decide how it looks, which is what lets the same value be MEASURED off-screen and
// RENDERED on-screen with no possibility of the two disagreeing.
//
// Everything here is Equatable so an identical reconfigure is free and a changed row is detected
// without asking the renderer.

/// One reaction capsule under a bubble.
/// One reactor's face, resolved when the row is built. `ctx.nameFor` / `ctx.avatarFor` are
/// synchronous, so this costs nothing and the chip never has to load anything itself.
struct ReactionFace: Equatable {
    var uid: String
    var name: String
    var photoUrl: String?
}

/// ⛔ A CHIP CARRIES WHO REACTED, NOT ONLY HOW MANY — owner, 2026-09-16, with the reference app's
/// bubble: each reaction is a pill holding the emoji and the reactor's avatar, inside the bubble.
///
/// ⛔ UP TO THREE FACES, OVERLAPPED — owner, 2026-10-03, with the reference app's pill: both people
/// reacted with the same emoji and ours hid the faces behind a "2". Theirs shows every reactor's face
/// while there are at most three, and only past that a count. `faces` is empty exactly when the count
/// is shown. (Replaces the single `face`, which was nil from two reactors up.)
struct ReactionChip: Equatable {
    static let maxFaces = 3
    var emoji: String
    var count: Int
    var mine: Bool
    var faces: [ReactionFace]
    /// A channel post shows its count from 1 up: there are never faces there (2026-10-29).
    var showCount = false
    /// The chip that stands for "add the first reaction" on a channel post nobody has reacted to.
    static let addToken = "__add__"
    var isAdd: Bool { emoji == Self.addToken }
}

/// The sender's name and avatar above/beside a bubble in a group.
struct SenderChrome: Equatable {
    var uid: String
    var name: String
    var colorSeed: String        // the uid the palette hashes; kept separate so a rename never moves the colour
    var showsName: Bool          // first bubble of the cluster
    var showsAvatar: Bool        // last bubble of the cluster — the avatar sits on the baseline
    var startsRun: Bool = false  // first bubble of the cluster (showsName is off on bare media)
    var avatarUrl: String?
    var verified: Bool
    /// owner 2026-10-18: their Role in this group ("🎨 Designer", `GroupRole.display`), drawn as a
    /// small chip after the name and tick inside the first bubble. nil = none.
    var role: String? = nil
    /// The tag's colour name (`GroupRole.colors`, owner 2026-10-28: the chip in chat ignored it and
    /// drew the sender's name colour). nil = the name colour, as before.
    var roleColor: String? = nil
    /// The name inside the bubble and nothing else: no photo, no photo lane (a channel's quote post,
    /// owner 2026-11-07).
    var nameOnly: Bool = false
    /// Last bubble of the cluster. Only read in a plain chat, where the photo is on the first one and
    /// `showsAvatar` cannot say it (2026-12-25).
    var endsRun: Bool = false
}

/// The tinted quote box inside a bubble that is a reply.
struct QuoteChrome: Equatable {
    enum Thumb: Equatable {
        case none
        case story(url: String)                    // 30×38, its own anchor key
        case media(url: String, enc: EncMeta?, play: Bool)   // 34×34
        case gif(url: String)
    }
    var targetId: String
    var authorLine: String       // "You" or the sender's name
    var snippet: String
    var thumb: Thumb
    var isStatus: Bool
    /// Who is quoted: the small face and the name's colour on a plain chat's reply line (2026-12-25).
    var authorUid: String = ""
    var authorPhoto: String? = nil
}

/// Time, edited tag and delivery tick — the footer inside every bubble.
struct MetaChrome: Equatable {
    var timeText: String
    var edited: Bool
    /// A channel post's views (2026-10-28): an eye and the count before the time. Nil elsewhere.
    var views: Int? = nil
    /// A signed channel post's admin (Sign Posts, 2026-10-28), first in the footer. Nil elsewhere.
    var signature: String? = nil
    /// A group message's replies (owner 2026-12-01): a reply arrow and the count before the time.
    /// Nil when there are none, in a channel, a 1:1 and inside the replies screen itself.
    var replies: Int? = nil
    var tick: BubbleTicks.Kind
    /// When the message was created, so the sending clock can honour its 0.8s grace window. A
    /// healthy send flips to a tick inside that window and the clock is never seen.
    var bornAt: Date?
    /// ⛔ WHEN THIS MESSAGE DISAPPEARS, if it is on a timer.
    ///
    /// Disappearing messages have been live server-side for a while and the row said nothing about
    /// it: a message could be sitting in the thread with minutes left and look exactly like one that
    /// will be there forever. Theirs puts a shrinking hourglass in the footer beside the timestamp
    /// for precisely this — the state is not a detail, it is the whole point of the feature.
    ///
    /// ⚠️ NOT PART OF THE FOOTER'S DRAWN TEXT. Its room is counted once in `BubbleText.footerWidth`
    /// (the expiry never changes), so a message does not change size as its timer
    /// runs down — a bubble that resized every second would be the bloom this file's notes warn
    /// about, once a second, on every expiring row on screen.
    var expiresAt: Date?

    /// No footer at all: a plain message's time is on its name line, and the later messages of a run
    /// carry none (2026-12-25).
    static let blank = MetaChrome(timeText: "", edited: false, tick: .none, bornAt: nil, expiresAt: nil)
    var isBlank: Bool { timeText.isEmpty && !edited && views == nil && signature == nil && replies == nil
        && tick == .none && expiresAt == nil }
    /// Says something besides the time, so it is drawn on the later messages of a plain run too.
    var saysMore: Bool { edited || views != nil || signature != nil || replies != nil || tick != .none || expiresAt != nil }
}

/// What sits inside the bubble. Phase 1 renders text, jumbomoji and the tombstone; the media and
/// card cases arrive in phases 2 and 3 and are absent here rather than stubbed, so a row that this
/// enum cannot describe is still routed to the old path by ThreadView instead of drawing wrong.
enum BubbleBody: Equatable {
    case text(TextBody)
    case jumbomoji(String)          // 1…5 emoji, drawn borderless at up to 3.5× the body size
    case tombstone(String)          // "You deleted this message" — a notice, not a message
    /// A photo, a video or a gif: ONE media box that wears the bubble's own corners, with the
    /// caption (when there is one) flush below it under the same background — never two bubbles.
    case media(MediaBody)
    /// 2+ photos and videos sent together as ONE message: a mosaic grid plus one caption.
    case album(AlbumBody)
    /// A document: an icon or a page preview, the name, the size.
    case file(FileBody)
    /// A shared place: the map picture flush to the top and sides, the label under it.
    case location(LocationBody)
    /// A shared contact: avatar, name, and a "message" button.
    case contact(ContactBody)
    /// A poll: the question and its options, with live vote bars.
    case poll(PollBody)
    /// A voice note: the play disc, the waveform, the duration line.
    case voice(VoiceBody)
    /// A capsule with a glyph and a word: a view-once photo, a one-time voice note, and the
    /// placeholder a media message wears while its bytes are still being prepared.
    ///
    /// ⛔ A VIEW-ONCE MESSAGE IS A PILL, NOT ITS MEDIA. That is the whole security property — the
    /// picture must never be drawn in the list — so these share a body kind precisely so no future
    /// change can quietly give one of them a media box.
    case pill(PillBody)
    /// A channel ARTICLE's card (owner 2026-12-01, SPEC 4.4 + 11.2): the cover with the title on it,
    /// a "Read" button, the summary under it. Never the post's `text` (that is the old-app fallback).
    case article(ArticleCardBody)

    /// Everything the card draws, from the post alone. No reading progress in here: it changes
    /// while the reader is open, and the card view reads it from `ArticlePositions` itself, so the
    /// row is never re-planned for it (R43).
    struct ArticleCardBody: Equatable {
        var cid: String
        var aid: String
        var card: ArticleCard
        /// The cover is the post's own photo fields (a normal channel photo's url, plain enc).
        var coverUrl: String?
        var coverEnc: EncMeta?
        var coverBlurhash: String?
        var coverWidth: Double?
        var coverHeight: Double?
        /// Seeds the channel colour used when there is no cover or no tint (`ArticleCardLook`).
        var accentSeed: String
        var edited: Bool
        /// Where the card sits (owner 2026-12-01, SPEC 11.7). `.post` = the channel's own post.
        var host: ArticleCardHost = .post
        /// The reading time is known (the card map was read). A card built from a quote's
        /// old-app lines alone does not know it, and its eyebrow says "ARTICLE" only.
        var minsKnown: Bool = true
        /// The words quoted from the article ("Quote in chat", 11.7), for the reader to open at.
        var quoted: String? = nil
    }

    /// Where an article card is drawn (owner 2026-12-01, SPEC 11.7).
    enum ArticleCardHost: Equatable {
        /// The channel's own post: the whole bubble is the card.
        case post
        /// F1, forwarded into a chat: the whole bubble is the card, with the accent
        /// "Forwarded from <channel>" line above the bubble.
        case forwarded
        /// L1, a pasted post link: the link stays as text, the full card under it inside the
        /// sender's bubble, 6 pt in.
        case linked
        /// A channel quote with nothing added: the full card inside the quote card.
        case quoted
    }

    struct PillBody: Equatable {
        var symbol: String
        var label: String
        /// Spent: viewed, or listened to. Drawn italic and dimmed.
        var spent: Bool
        /// The pill opens something (the view-once viewer). A pending placeholder does not.
        var opens: Bool
        /// A spinner in place of the glyph, for a message still being prepared.
        var busy: Bool
        /// Set for a view-once photo or voice note only, which then draws a dashed ring in place of
        /// the SF glyph (owner 2026-11-07). `.one` is the big unopened card, `.empty` the small
        /// "Opened" line. nil: the old capsule (pending media).
        var onceRing: OnceRing? = nil
        /// The unopened card's second line ("Tap to view", "Not opened yet").
        var onceSubtitle: String? = nil

        enum OnceRing: Equatable {
            case one        // a "1" inside the ring: not opened yet
            case empty      // the ring alone: opened
        }
    }

    /// ⚠️ NO PLAYBACK STATE IN HERE, for the same reason the poll carries no votes: it changes
    /// many times a second and would re-plan the row on every tick. The WIDTH is a constant
    /// derived from the note's own duration and nothing else, so it is identical at pre-measure,
    /// at render, and in every playback state — which is the property the old bubble's
    /// "width-on-play" bloom fix actually needed.
    struct VoiceBody: Equatable {
        var messageId: String
        var url: String?
        var enc: EncMeta?
        var localData: Data?
        var bars: [Int]
        var durationText: String
        /// The same length as a NUMBER, because the label counts through it now.
        ///
        /// ⛔ Owner, 2026-09-02: "when I click play Duration is not runing". The bubble only ever
        /// had the length as pre-formatted text, so the label could show how long the note is and
        /// nothing else — there was no total to multiply the player's 0…1 progress by. The text
        /// stays: it is what the label reads at rest, it is measured at plan time to size the
        /// label's rect, and re-deriving it from this number in two places would be two chances to
        /// format it differently.
        var durationSeconds: Int
        var unplayed: Bool          // the unread dot beside the duration
        /// The bytes are still on their way up. The bubble is the REAL voice bubble — the send
        /// writes the duration and the waveform before the first byte, exactly so it can be — and
        /// only the play disc says so, by spinning. His order, 2026-08-26: "when it is loading
        /// don't change the whole voice bubble".
        var loading: Bool
    }

    /// ⚠️ THE VOTES ARE NOT IN HERE, AND THAT IS THE DESIGN. They arrive from a Firestore listener
    /// and change constantly; putting them in the model would re-plan the row on every vote. They
    /// change no geometry — the bars fill inside a fixed track and the percentage sits in a fixed
    /// slot — so the plan is static and the VIEW subscribes and repaints. A poll never re-measures.
    struct PollBody: Equatable {
        var pollId: String
        var messageId: String
        var question: String
        var options: [String]
        var multiple: Bool
        // 2026-10-19 polls: quiz answers, an end time and Stop Poll. No geometry depends on these.
        var correct: [Int] = []
        var endsAt: Double? = nil
        var closed: Bool = false
        /// "Hide who voted": no voter faces on the bubble (owner 2026-10-21).
        var hideVoters: Bool = false
        /// A channel's poll (2026-10-29 review fix): read from the post's counts, decided by the row
        /// that knows, not guessed from the chat list (which can be empty on a cold open).
        var inChannel: Bool = false
        /// 2026-11-14: a picture per option (parallel to `options`), empty when none.
        var images: [PollImage?] = []
        func image(_ i: Int) -> PollImage? { i < images.count ? images[i] : nil }
    }

    struct LocationBody: Equatable {
        var lat: Double
        var lon: Double
        var label: String
        /// A running live location's full-width button: "Stop" (mine) / "Open Live Map".
        var action: String? = nil
        /// Live location: true while it runs, false once ended, nil for an ordinary location.
        var live: Bool? = nil
        /// Live location: the sharer's photo, on the map in a white ring.
        var photo: String? = nil
    }

    struct ContactBody: Equatable {
        var uid: String
        var name: String
        var photo: String?
        /// False for my own card and for the person I am already talking to — there is no chat to
        /// open, and a button that does nothing is worse than no button.
        var canMessage: Bool
    }

    struct AlbumBody: Equatable {
        struct Tile: Equatable {
            var url: String?
            var enc: EncMeta?
            /// w/h. ⚠️ IT DECIDES THE ARRANGEMENT, so it has to be right BEFORE the tiles exist —
            /// an optimistic album has only `localAlbum`, and a receiver's has only `albumSizes`.
            /// Falling through to 1 there made every pending photo measure as a square, the mosaic
            /// solved one arrangement, and it changed under the reader when the real tiles landed.
            var aspect: Double
            var isVideo: Bool
            var durationText: String?
            var localData: Data?
            /// This tile's own flight key, "<messageId>-<index>" — the same name the album pager
            /// is handed as its `startId`. See MediaBody.flightKey for why it is carried.
            var flightKey: String
            /// "clientId#index" while this ITEM is still uploading. Per-item, because `sendState` is
            /// per-MESSAGE and stays `.sending` until the whole batch commits — a finished tile kept
            /// its overlay while its siblings uploaded, and with its bytes gone from UploadProgress
            /// the ring degraded into a forever-spinner.
            var uploadKey: String?
            /// A video tile's clip and its cache key "<messageId>-<index>" (VideoCache's, DeadMedia's,
            /// the player's), so the tile can download in place like a single video.
            var videoUrl: String? = nil
            var videoEnc: EncMeta? = nil
            var itemId: String = ""
            var authorId: String = ""
        }
        var tiles: [Tile]
        var extra: Int                   // "+N" on the last tile, past the 10-item ceiling
        var caption: TextBody?
        var uploading: Bool
        /// The send failed. Read by every tile's ring so it stops rather than turning forever — see
        /// `MediaBody.sendFailed`.
        var sendFailed: Bool
        /// The per-tile X — mine only, for the reason `MediaBody.cancellable` states.
        var cancellable: Bool
        var blurhash: String?
        var inlineThumbBase64: String?
        var thumbCacheId: String
        /// A quoted channel post's card, under the caption (owner 2026-11-07). See `MediaBody.quoteCard`.
        var quoteCard: LinkPreview? = nil
        /// A quoted album sent with its text hidden (2026-11-21). See `MediaBody.quoteChip`.
        var quoteChip: QuoteChip? = nil
    }

    struct FileBody: Equatable {
        var name: String
        var sizeLabel: String
        /// A page preview (a PDF's first page) — 44×58 when there is one, else a 26pt doc glyph.
        /// ⚠️ The two slots are deliberately checked in this order and BOTH exist in the sending
        /// state, so only the spinner moves between them and the bubble never resizes mid-send.
        var previewUrl: String?
        var previewEnc: EncMeta?
        var localPreview: Data?
        var uploading: Bool
        /// Being fetched to open (audit 2026-11-26): a tap on a file not on the phone downloaded it
        /// for seconds with nothing shown, and the next taps were dropped. Only the spinner reads it;
        /// unlike `uploading` it never blocks a tap.
        var opening: Bool = false
        /// Set when the file is a song or a playlist (owner 2026-11-21): the row is then the music
        /// row, not the document row. nil for every other file, which draws exactly as before.
        var music: Music? = nil

        /// ⚠️ NO PLAYBACK STATE, the voice note's rule: the row subscribes to the player itself.
        /// `expanded` IS here because it changes the bubble's height.
        struct Music: Equatable {
            var messageId: String
            var tracks: [MusicTrackRef]
            var isPlaylist: Bool
            /// The playlist's name from the album tag, sealed by the sender; empty means "Playlist".
            var title: String
            var expanded: Bool
            var isMe: Bool
            /// The words sent with the song or the playlist (owner 2026-11-21, the send sheet), drawn
            /// under the music row like a photo's caption. nil = none.
            var caption: TextBody? = nil
        }
    }

    /// Phase 2. Everything the media box needs, resolved — no message, no app state.
    struct MediaBody: Equatable {
        /// ⚠️ THE THREE KINDS DO NOT SHARE A SIZING RULE, and that is not an accident to tidy up.
        /// A photo is measured by `MessageRowLayout.photoBox` (the 350 cap, the aspect clamp, the
        /// comfort width that lets a 9:16 grow, the anti-upscale floor); a video and a gif are
        /// measured by `displayBox` (240 × 340), and a video additionally takes the photo path's
        /// caption floor. Each of those was tuned against a report; collapsing them would undo
        /// several at once.
        /// `.sticker` (2026-10-17): no bubble, its own aspect-fit box (`MessageRowLayout.stickerBox`).
        enum Kind: Equatable { case photo, video, gif, sticker }
        var kind: Kind

        var url: String?                 // the encrypted bytes (a gif's is a public Giphy url)
        var enc: EncMeta?
        var posterUrl: String?           // a video's thumbnail
        var posterEnc: EncMeta?
        /// The optimistic local bytes, shown before the upload lands.
        var localData: Data?
        var blurhash: String?
        /// The inline thumbnail that travelled INSIDE the message — a real (tiny) photo, ready
        /// before anything has been asked of the network. Beats the hash whenever there is one.
        var inlineThumbBase64: String?
        var thumbCacheId: String
        /// ⛔ THE FLIGHT'S REGISTRY KEY, CARRIED EXPLICITLY. It is built from the MESSAGE id, and
        /// the row's own `id` is `clientId ?? id` — which differs for every message this device
        /// sent. Deriving it from the row id registered the rect under one name while the tap
        /// looked it up under another, `MediaOpenRects.rect` came back nil, and the viewer fell
        /// through to a plain presentation: the photo opened from the BOTTOM instead of out of its
        /// own bubble.
        var flightKey: String
        var pixelWidth: Double?
        var pixelHeight: Double?
        var durationText: String?        // a video's badge, "0:42"
        var caption: TextBody?           // nil when the media carries no words
        var uploading: Bool
        /// The send failed outright. The ring reads it to STOP: an upload that errors leaves no
        /// progress entry, is not done and is not cancelled, so without this the indicator turned
        /// forever on a photo that was never going to send.
        var sendFailed: Bool
        var clientId: String?
        /// Does the indicator carry an X? ⚠️ `uploading` is true on the RECEIVER too — a message
        /// exists before its bytes do, by design — and their upload is not ours to cancel. Only my
        /// own send offers the X.
        var cancellable: Bool
        /// The photos auto-download policy may hold the fetch until tapped.
        var gated: Bool
        /// A video's clip, downloaded IN the bubble with its progress (2026-09-26 media pass) — the
        /// reference apps' model; the player used to be the only thing that fetched it.
        var videoUrl: String? = nil
        /// The MESSAGE id (VideoCache's key and DeadMedia's), and who sent it (the mailman delete).
        var messageId: String = ""
        var authorId: String = ""
        /// `.sticker` only: which art (pack + file), so the row can draw the bundled copy.
        var sticker: Sticker? = nil
        /// `.sticker` and a VIDEO sticker only (2026-12-01): a trimmed copy of the message (id, author,
        /// poster link + key, the stk* fields) that `VideoStickerView` plays from. Trimmed so a reaction
        /// or a read tick on the message does not make this body unequal. nil for every other sticker.
        var stickerMessage: Message? = nil
        /// A quoted channel post's card (owner 2026-11-07): under the picture and the caption, the
        /// same card a text quote post draws, and the time under it.
        var quoteCard: LinkPreview? = nil
        /// A quote sent with its text hidden (2026-11-21): this media IS the quoted post's, and the
        /// chip at its bottom left names the channel. A tap on the media opens the viewer on it, a tap
        /// on the chip opens the post (owner 2026-11-21, `MessageRowCell`).
        var quoteChip: QuoteChip? = nil
        /// A Scratch Card photo whose cover is drawn (owner 2026-11-29): the cover's id. Set on my own
        /// (always) and on a received one not revealed on this phone yet; nil = the photo as usual.
        var scratchCover: String? = nil
        /// The cover is still to be scratched away by me (received, not revealed): the tap opens the
        /// scratch session, and VoiceOver says so.
        var scratchLocked: Bool = false
    }

    /// The channel's photo, name and tick on a quoted post's media (2026-11-21, `quote.mediaOnly`).
    struct QuoteChip: Equatable {
        var name: String
        var photoUrl: String?
        var verified: Bool
    }

    /// The OG card that travelled WITH the message. Two shapes, and they are not variations of one
    /// layout: an article leads with a 170pt hero image, which for a PERSON would be their face
    /// cropped into a letterbox above a headline. A profile takes the shape the rest of the app
    /// uses for people — round photo, name, @handle — plus the button that is the whole point of
    /// sending somebody's link.
    struct LinkPreview: Equatable {
        enum Shape: Equatable {
            case article
            case profile(handle: String)
            /// The account could not be resolved when this was sent: deleted, renamed, or never
            /// existed. The card says so rather than leaving a link that looks live.
            case profileUnavailable
            /// Our own call link (https://fariin.com/call/#key=…). Built on the VIEWER's side from
            /// the message text, not from a stored preview, so every call link ever sent gets the
            /// card. The bubble adds a "Join Call" button under the words.
            case call(key: String)
            /// One of our story links (fariin.com/<username>/s/<id>): the author's name, the
            /// picture, the caption and a View Story button, which opens it in the app.
            case story(id: String, handle: String?)
            /// owner 2026-10-18: one of our group links (fariin.com/g/<code>). The profile card's
            /// shape: the group photo, name, "N members", and View Group, or Open Group when I am
            /// already in it (`member`, read from `GroupLinkDoor` when the row is built).
            case group(code: String, member: Bool)
            /// The link was dead when it was sent, or the server says so now.
            case groupUnavailable
        }
        var shape: Shape
        var url: String
        var title: String
        var desc: String
        var host: String
        var imageUrl: String?
        var imageEnc: EncMeta?
        /// A quoted channel post's card: the channel's own photo beside its name (owner 2026-11-06).
        var avatarUrl: String? = nil
        /// A quoted channel post's card: the channel is verified, so its name wears the blue seal
        /// (2026-11-21). False for every other card.
        var titleVerified: Bool = false
        /// A channel post sent as its LINK (owner 2026-11-13, his pick "B"): the quote's data in the
        /// small link card (post picture left, channel photo + name, 2 lines, fariin.com), not the
        /// quote card a quote uses.
        var postLink: Bool = false
        /// A quoted ALBUM post's pictures, 2 to 4, first = `imageUrl` (owner 2026-11-08). Empty for
        /// every other card, which then draws exactly as before.
        var imageUrls: [String] = []
        /// A quoted or linked POLL post (owner 2026-11-14): the poll the post's marker carries and
        /// where its votes live (the source channel and post). nil for every other card.
        var quotedPoll: QuotedPoll? = nil
        /// A quoted VIDEO post (2026-11-21): its poster (`imageUrl`) wears a play badge, with its
        /// length when the quote knows it ("2:35"). False / nil for every other card.
        var quotedVideo: Bool = false
        var videoDuration: String? = nil
        /// A quoted SONG or PLAYLIST post (owner 2026-11-21, design "QA"): the cover (`imageUrl`,
        /// nil = a music-note square) with a play glyph, the name over its line. nil for every
        /// other card.
        var quotedMusic: QuotedMusic? = nil
        /// A quoted post whose picture, video or album came from another channel (owner 2026-11-26,
        /// `QuoteCard.viaTitle`): that channel's name, drawn under the post's words. nil otherwise.
        var quoteVia: String? = nil
        /// A quoted, linked or forwarded channel ARTICLE (owner 2026-12-01, SPEC 11.7): the full
        /// article card drawn in the bubble (`.linked`) or inside the quote card (`.quoted`). nil
        /// for every other card.
        var quotedArticle: ArticleCardBody? = nil
        /// A sentence quoted from that article ("Quote in chat", 11.7): the white quote box above
        /// the sender's words, in place of the card.
        var articleSentence: String? = nil
        /// A compact article quote (a channel quote with words or photos): "Article · 6 min read"
        /// under the title. nil otherwise.
        var articleLine: String? = nil
        /// That compact quote is drawn as the small card in the cover colour (mockup steps 16-17,
        /// `ArticleCompactLayout`), with `quotedArticle` as its article.
        var articleCompact: Bool = false
    }

    /// The music row inside a quote card. `track` is the song its play glyph plays (a playlist's
    /// first), nil when the quote carries no playable file: a tap there then opens the post.
    struct QuotedMusic: Equatable {
        var cid: String
        var name: String
        var line: String
        var track: MusicTrackRef?
    }

    /// The poll inside a quote or post-link card. Votes are read live from the ORIGINAL post.
    struct QuotedPoll: Equatable {
        var cid: String
        var mid: String
        var question: String
        var options: [String]
        var multiple: Bool
        var endsAt: Double?
    }

    struct TextBody: Equatable {
        var text: String
        var searchTerm: String      // in-chat search highlights this run
        /// The "@Display Name" tokens to bold and tint — resolved by ThreadView, which owns the
        /// group roster. Passing the finished tokens keeps the renderer free of app state, and it
        /// is also the only way the measuring pass can agree with the drawing pass about how wide
        /// a mention is (a name that resolves late would change the width after measurement).
        var mentionTokens: [String]
        /// The OG card, when one travelled with this message. It sits between the reply quote and
        /// the words, inside the same bubble.
        var linkPreview: LinkPreview? = nil
        /// Bold spans the author set (channel posts), UTF-16 ranges of `text`.
        var bold: [NSRange] = []
        /// Words the author linked (Format > Link, owner 2026-11-16).
        var links: [TextLink] = []
        /// Draw #hashtags and $cashtags in the link colour (every chat, owner 2026-11-21).
        /// Each tag is a run to `TagPosts.url`; a tap opens Tag Search unless the feature is off.
        var tags: Bool = false
        /// Drawn faint: the quote preview's "Your words appear here" (2026-11-21), never a real message.
        var placeholder: Bool = false
    }
}

/// A reply to somebody's STORY. It is not a quote inside the bubble — it is a caption line and a
/// big card floating on the wallpaper ABOVE it, and it rides the reply swipe with the bubble.
struct StoryReplyChrome: Equatable {
    var storyId: String
    var authorId: String
    var caption: String              // "You replied to their story" / "<name> replied to your story"
    var thumbUrl: String?
    /// This card's own anchor key. ⚠️ NEVER the quote's: one message can carry BOTH the big card
    /// above the bubble and a small thumbnail inside a quote, and when they shared a key whichever
    /// mounted last owned it and the story flew out of the wrong one.
    var anchorKey: String
    /// The story has expired or was deleted: the card says so instead of drawing an empty frame.
    var unavailable: Bool
    /// This card is a DOOR — tapping it flies the story open — so it registers a flight rect.
    /// False for the bubbles that draw a quote but never open one.
    var opens: Bool
    /// Sent from the story's react bar: the emoji is drawn on the card's corner (MessageRowLayout).
    var isReaction: Bool = false
}

/// A message bubble, fully resolved.
struct BubbleRow: Equatable {
    var isMe: Bool
    var body: BubbleBody
    var fill: BubbleFill
    var radii: BubbleRadii
    var meta: MetaChrome
    var sender: SenderChrome?          // groups, incoming only
    var quote: QuoteChrome?
    var storyReply: StoryReplyChrome?
    var forwarded: Bool
    /// The group or channel it was forwarded from (owner 2026-11-10): the line reads "Forwarded
    /// from <this>" and is a tap target. nil = plain "Forwarded" (from a person), no tap.
    var forwardFrom: String? = nil
    /// The source's photo as the message carries it (`fwd.p`), and whether it is a channel, for the
    /// two-line "Forwarded from" block (owner 2026-11-10): squircle and megaphone for a channel,
    /// circle and people for a group. None of the three changes the row's size. `forwardCid` lets
    /// the row find a photo the app already holds when the message carries none.
    var forwardPhoto: String? = nil
    var forwardIsChannel: Bool = false
    var forwardCid: String? = nil
    /// What the forward line says, measured by the layout and drawn by the row with the same words.
    var forwardedLine: String { forwardFrom.map { "Forwarded from \($0)" } ?? "Forwarded" }
    var reactions: [ReactionChip]
    /// A failed send: the red (!) outside the bubble, which is also the retry button. There is no
    /// text — his instruction, 2026-08-26. See `MessageRowLayout.decorations`.
    var showsFailedBadge: Bool
    var rim: Bool                      // the hairline an incoming bubble wears on a wallpaper
    var canSwipeToReply: Bool
    var opensOnTap: Bool               // media opens something → no double-tap recogniser
    var canDoubleTapReact: Bool
    /// A bubble style's text colour (owner 2026-11-06); nil = the usual mine / theirs colours.
    var textHex: UInt? = nil
    /// A styled bubble's decorations, placed (`BubbleDecorSets.placed`); empty for most bubbles.
    var decor: [PlacedDecor] = []
    /// A picture style's id (owner 2026-11-07, `PictureStyles`), on every text bubble sent with
    /// one. nil for most bubbles.
    var picture: String? = nil
    /// Dark mode and a dark picture: a thin light rim so it does not vanish on black.
    var pictureRim: Bool = false
    /// A channel post (owner 2026-10-29, the reference app's channel feed): the bubble takes the
    /// column's whole width and a photo or video fills it edge to edge.
    var wide: Bool = false
    /// The round share button beside a channel post; not where the channel restricts sharing.
    var shareable: Bool = false
    /// "N Quotes" along a channel post's bottom (owner 2026-11-06); nil when nobody quoted it.
    var quoteBar: QuoteBarChrome? = nil
    /// A `.jumbomoji` body made of custom emoji (owner 2026-11-28, `CustomEmojiText.jumbo`): where
    /// each sits in the words and which one it is. Empty for every other bubble.
    var customEmoji: [TextLink] = []
    /// Sent with Invisible Ink (owner 2026-11-29, fx "ink"): the words are under dust until rubbed
    /// (`InkCoverView`). Text bubbles only.
    var ink: Bool = false
    /// Someone else's message in a plain chat (owner 2026-12-25, `MessageStyle`): the photo, name and
    /// time head the run, the words and pictures sit on the page.
    var plain: Bool = false
    /// Mine in a plain chat: the bubble stays, in a soft tint with dark words (`SoftTint`).
    var soft: Bool = false
    /// A plain message drawn straight on the page. A plain poll, place, contact or article keeps a
    /// card, because it is a card with buttons and not a message bubble.
    var boxless: Bool { plain && fill == .clear }
    /// My strong bubble, the one white ink is made for.
    var strong: Bool { isMe && !soft }
}

/// The quotes bar's content: the count and up to three quoting channels' photos ("" = none).
struct QuoteBarChrome: Equatable {
    var count: Int
    var faces: [String]
    /// Replies under the post; nil when replies are off there (owner 2026-11-06).
    var replies: Int? = nil
    /// Up to three repliers' photos (owner 2026-11-07); shown when there are replies, else the icon.
    var replyFaces: [String] = []
}

/// A centred capsule notice: the day separator, a system event, a pin notice.
struct NoticeRow: Equatable {
    enum Style: Equatable {
        case pill                      // the day separator / system event / pin notice capsule
        case unsupported               // dashed-border card for a newer app version's message
        case storyCard                 // a story mention: the story in a ring, the line, View Story
    }
    var text: String
    var symbol: String?                // leading SF Symbol, inline with the text (the timer glyph)
    var style: Style
    var tapTargetId: String?           // a pin notice jumps to the pinned message
    var onWallpaper: Bool
    var wallpaperBlur: WallpaperBlurState?
    /// Answer buttons drawn under the notice, left to right (owner, 2026-10-12: a Restricted chat
    /// request arrives with Reject and Accept). Empty on every other notice.
    var actions: [NoticeAction] = []
    /// `.storyCard` only: the story's picture, and the key its flight opens from and closes into.
    var storyThumbUrl: String? = nil
    var flightKey: String = ""
    /// A person's name inside `text`, drawn bold (the story mention lines).
    var boldName: String? = nil
}

/// One button under a notice. `id` is what the tap reports back to the thread.
struct NoticeAction: Equatable {
    var id: String
    var title: String
}

/// A call-history row: disc, status, detail, and the bubble that hugs them.
struct CallRow: Equatable {
    var mine: Bool
    var status: String
    var detail: String
    var symbol: String
    var missedIncoming: Bool
    var live: Bool                     // ringing or ongoing → no call-back on tap
    var video: Bool
    var fill: BubbleFill
    var rim: Bool
    /// Silenced by this phone's Focus: grey title and icon instead of the missed red.
    var silenced: Bool = false
    /// Group call rows by someone else carry their face beside them (owner 2026-10-20).
    var callerName: String? = nil
    var callerPhoto: String? = nil
    var callerKey: String = ""
    var headerTime: String? = nil
    var cardDetail: String? = nil
    /// A plain chat (2026-12-25): theirs lines up with the plain messages, mine takes the soft tint's
    /// dark words.
    var plain: Bool = false
}

/// One row of the list. A message can carry a day separator and the unread divider ABOVE it — the
/// same shape the SwiftUI row had, which is what keeps row ids stable across the migration.
struct MessageRowModel: Equatable {
    enum Content: Equatable {
        case bubble(BubbleRow)
        case notice(NoticeRow)
        case call(CallRow)

        /// ⚠️ TEMPORARY — 2026-08-30, the scroll-cost measurement in `NativeMessageList`. Goes out
        /// with `JumpLog`.
        ///
        /// "bubble" is too coarse to act on: a text bubble and an album share the case and cannot
        /// share a fix. The whole point of timing rows is to learn WHICH kind spends the frame, so
        /// the label has to be the kind.
        var kindName: String {
            switch self {
            case .notice: return "notice"
            case .call:   return "call"
            case .bubble(let b):
                switch b.body {
                case .text:      return "text"
                case .jumbomoji: return "jumbo"
                case .tombstone: return "tombstone"
                case .media:     return "media"
                case .album:     return "album"
                case .file:      return "file"
                case .location:  return "location"
                case .contact:   return "contact"
                case .poll:      return "poll"
                case .voice:     return "voice"
                case .pill:      return "pill"
                case .article:   return "article"
                }
            }
        }
    }

    var id: String
    var dateHeader: NoticeRow?
    var showsUnreadDivider: Bool
    var content: Content

    /// Space above the row's content (cluster spacing). Held on the row rather than inside the
    /// bubble so a date header can sit in it without the bubble's own gap doubling up.
    var topSpacing: CGFloat

    // Row-level decorations. These change often and independently of the content, and they are
    // compared here so a selection flip or a highlight pulse reconfigures without re-resolving
    // the message.
    var selecting: Bool
    /// ⛔ WAS SELECTION MODE UP ON THE PREVIOUS PASS. The reference's `wasShowingSelectionUI`, and
    /// the thing this row system did not have.
    ///
    /// The checkbox exists in the cell while `selecting || wasSelecting`, and ONLY then. So leaving
    /// selection is two passes, not one: the first still carries the circle (with `selecting` false)
    /// and slides it out, the second has neither flag and the view is taken out of the hierarchy
    /// altogether. That second pass is what makes the circle actually GONE rather than parked at
    /// alpha 0 waiting for the cell to be recycled — the stranded-checkbox bug.
    var wasSelecting: Bool
    var selected: Bool
    /// The chat's own colour, for the filled tick. Theirs tints the selection indicator with
    /// `chatColorValue`, so the tick is red in a red chat; ours used one hard-coded blue everywhere.
    var selectionTint: UInt
    var highlighted: Bool

    /// True while a wallpaper is behind the list — the notice pills and incoming bubbles change
    /// surface with it.
    var onWallpaper: Bool
    var wallpaperBlur: WallpaperBlurState?
    /// The chat draws its messages plain (2026-12-25): the unread line wears chevrons.
    var plain: Bool = false
    /// Plain, selecting: the row above / below is selected too, with no date or unread line between,
    /// so the two bands are one. Decoration only, like `selected`.
    var bandJoinsAbove: Bool = false
    var bandJoinsBelow: Bool = false
}

extension BubbleBody {
    /// The article card this bubble draws, wherever it sits (2026-12-01): a channel's own card, a
    /// forwarded one, or one inside a text bubble (a pasted link, a channel quote, a quoted
    /// sentence). nil for every other bubble.
    var shownArticle: ArticleCardBody? {
        switch self {
        case .article(let a): return a
        case .text(let t): return t.linkPreview?.quotedArticle
        // A channel quote with photos (SPEC 11.7 FINAL): the full card under the photos.
        case .media(let m): return m.quoteCard?.quotedArticle
        case .album(let a): return a.quoteCard?.quotedArticle
        default: return nil
        }
    }
}
