import SwiftUI
import UIKit

// Flattened story image awaiting the audience sheet (used by both the photo editor + text composer).
/// `video` is the FIRST item when that item is a clip. It used to be missing, and the multi-item
/// editor had nowhere to put one: it handed the sheet only `data`, which for a video is its poster.
/// So a post whose first item was a video silently posted a still of it. Reachable by picking a
/// photo, adding a video, then deleting the photo — the X on the thumbnail strip does exactly that.
struct StoryShareData: Identifiable {
    let id = UUID()
    /// ⚠️ A `var`, AND THE SHEET OPENING EARLY IS WHY. The editor presents this sheet before the
    /// picture has been rendered and fills the bytes in a moment later; mutating the property keeps
    /// the SAME `id`, so `.sheet(item:)` updates the sheet in place instead of dismissing it and
    /// presenting a second one, which is what a fresh value would do.
    var data: Data
    var caption: String = ""
    var video: StoryVideoPayload? = nil
    /// The Link and Location stickers on this item — see `StoryTapTarget`.
    var stickers: [StoryTapTarget] = []
    /// The JPEG budget the editor encoded `data` to; see `ShareStorySheet.byteLimit`.
    var byteLimit: Int = StoryPhoto.budget
}

/// A STICKER THAT STILL DOES SOMETHING AFTER IT HAS BEEN POSTED.
///
/// ⚠️ THE PICTURE CANNOT CARRY THIS AND THAT IS THE ENTIRE PROBLEM IT SOLVES. A story is a flat JPEG
/// (or a clip with the art burned into its frames), so a Link sticker is, by the time it reaches
/// anybody, a photograph of a button. What is missing is not the drawing — that survives perfectly —
/// but WHERE it is and WHAT it opens. Those two facts travel beside the media, on the story document,
/// and the viewer lays an invisible tap area over the picture from them.
///
/// ⚠️ EVERYTHING IS NORMALISED 0-1 AGAINST THE STORY'S OWN FRAME, never points. The author's card,
/// the exported file and the viewer's card are three different sizes on three different phones; a
/// rectangle in points would be right on exactly one of them.
/// `Codable` and `Hashable` because `Story` is both and carries an array of these. All six members
/// are plain values, so both are synthesised — but leaving them off does not fail here, it fails on
/// `Story`, several hundred lines away, saying only that `Story` no longer conforms.
struct StoryTapTarget: Equatable, Codable, Hashable {
    var x: Double        // centre, 0-1 across the frame
    var y: Double        // centre, 0-1 down the frame
    var w: Double        // 0-1 of the frame's width
    var h: Double        // 0-1 of the frame's height
    var rotation: Double // radians, the same turn the sticker was left at
    /// Where it goes. A link sticker carries what was typed; a place carries a maps url built from
    /// its coordinates — ONE field, because "open this" is one behaviour and a second field would be
    /// a second thing for the viewer to branch on.
    var url: String

    /// ⛔ THE SHAPE OF THE PICTURE THESE FRACTIONS WERE MEASURED AGAINST — owner, 2026-08-23: a text
    /// story's link card only answers a tap on its upper part, "it only works when I tap the preview
    /// image".
    ///
    /// ⚠️ A FRACTION IS ONLY A PLACE IF YOU KNOW THE SHAPE IT IS A FRACTION OF, and the viewer did
    /// not. The four numbers above are measured against the FILE; the viewer laid them over the CARD
    /// on screen. For a photo story those are the same shape and nobody noticed for months. A text
    /// story renders at 1:2.5 so that it fills full-bleed on every phone — which means the viewer
    /// shows the middle of it and CROPS about 14% off the top and the bottom. Every fraction is
    /// therefore in the wrong place and about 1.4× too small, which puts the rectangle up over the
    /// card's picture and short of the words underneath it. Exactly what he can and cannot press.
    ///
    /// Width over height of the rendered file. Optional because every story posted before today has
    /// none, and for those the viewer keeps doing what it does now — right for the photo stories that
    /// are the vast majority of them, and no worse than today for the rest.
    var aspect: Double? = nil

    /// ⛔ A REACTION STICKER (2026-11-30): the emoji a tap sends as the viewer's reaction. Its `url`
    /// is EMPTY on purpose — `from` below drops anything that is not http/https, and so does every
    /// build from before this field, so an older app ignores the entry instead of offering a
    /// "Visit link" over the bubble. Optional (all three) so outbox records written before today
    /// still decode: a synthesised `Codable` only skips a missing key for an optional.
    var reaction: String? = nil
    /// The bubble was drawn dark (black at half opacity) / with its tail on the left. Only the
    /// owner's live count bubble reads these, to sit exactly over the baked one.
    var dark: Bool? = nil
    var flipped: Bool? = nil

    var asDictionary: [String: Any] {
        var d: [String: Any] = ["x": x, "y": y, "w": w, "h": h, "rotation": rotation, "url": url]
        if let aspect, aspect > 0 { d["aspect"] = aspect }
        if let reaction, !reaction.isEmpty {
            d["reaction"] = reaction
            d["dark"] = dark ?? false
            d["flipped"] = flipped ?? false
        }
        return d
    }

    /// One emoji and nothing else: what a reaction field may hold, from any phone.
    static func isReactionEmoji(_ s: String) -> Bool {
        guard s.count == 1, s.unicodeScalars.count <= 10, let first = s.unicodeScalars.first else { return false }
        return first.properties.isEmojiPresentation
            || (first.properties.isEmoji && s.unicodeScalars.count > 1)
    }

    /// ⚠️ ANYTHING THAT IS NOT A WEB OR MAPS URL IS DROPPED ON THE WAY IN, not on the way out. This
    /// is a string another phone wrote, handed to `openURL` — so `tel:`, `sms:` and every custom
    /// scheme some other app has registered are refused here, where the rule is written once, rather
    /// than at each of the places that might one day open one.
    static func from(_ raw: Any?) -> StoryTapTarget? {
        // A reaction sticker carries no url to check; it is kept by its emoji instead. `url` stays
        // empty whatever the document says, so nothing downstream can ever open it.
        if let d = raw as? [String: Any], let emoji = d["reaction"] as? String {
            guard isReactionEmoji(emoji),
                  let x = d["x"] as? Double, let y = d["y"] as? Double,
                  let w = d["w"] as? Double, let h = d["h"] as? Double,
                  w > 0, h > 0 else { return nil }
            return StoryTapTarget(x: x, y: y, w: w, h: h,
                                  rotation: d["rotation"] as? Double ?? 0, url: "",
                                  aspect: (d["aspect"] as? Double).flatMap { $0 > 0 ? $0 : nil },
                                  reaction: emoji,
                                  dark: d["dark"] as? Bool ?? false,
                                  flipped: d["flipped"] as? Bool ?? false)
        }
        guard let d = raw as? [String: Any],
              let url = d["url"] as? String,
              let scheme = URL(string: url)?.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let x = d["x"] as? Double, let y = d["y"] as? Double,
              let w = d["w"] as? Double, let h = d["h"] as? Double,
              w > 0, h > 0 else { return nil }
        return StoryTapTarget(x: x, y: y, w: w, h: h,
                              rotation: d["rotation"] as? Double ?? 0, url: url,
                              // Absent on every story posted before 2026-08-23, and absent is a real
                              // answer: the viewer then lays the fractions over the card as it
                              // always has. See the note on `aspect`.
                              aspect: (d["aspect"] as? Double).flatMap { $0 > 0 ? $0 : nil })
    }
}

/// One more item posted behind the first, in the order the user arranged them. The audience sheet is
/// answered ONCE and every item inherits that answer — being asked who can see it seven times for one
/// post is the thing this avoids.
struct StoryExtra: Identifiable {
    let id = UUID()
    var photo: Data? = nil
    var video: StoryVideoPayload? = nil
    /// Per ITEM, not per post: each picture in a post has its own stickers, and posting them all
    /// against the first one is how a link ends up on somebody else's photograph.
    var stickers: [StoryTapTarget] = []
    /// ⚠️ AND SO IS THE CAPTION, which used to be posted as `""` on every extra. See below.
    var caption: String = ""
}

// A picked video awaiting the audience sheet: the source file + the poster frame the editor
// already generated (drives the uploading ring immediately; the transcode runs in the background).
// muted = the editor's speaker toggle → the upload strips the audio track (real, as standard messengers do).
// `trim`: the range the user kept on the trim screen, in seconds. nil = the whole clip. Carried
// rather than exported on the spot, so opening trim and changing your mind costs nothing and the
// clip is encoded exactly once, at post time.
struct StoryVideoPayload {
    let url: URL
    let thumbnail: Data
    var muted: Bool = false
    var trim: ClosedRange<Double>? = nil
    /// What the editor's tools did to this clip, if anything. nil = a plain video, which still takes
    /// the original untouched export path.
    var burn: StoryBurnIn? = nil
}

/// The story editor's Aa, Crop and Pen, as they apply to a VIDEO.
///
/// A photo can have its edits flattened into a picture. A video cannot, so they travel as far as the
/// export and are composited into the frames there — one transparent image for everything drawn, and
/// a rectangle for what was kept. See `VideoTranscoder.burnIn`.
struct StoryBurnIn {
    /// Text and pen strokes, rendered once at the size of the canvas they were placed on.
    var overlay: UIImage? = nil
    /// The crop, normalised (0-1) inside that same canvas.
    var cropRect: CGRect? = nil
    /// The canvas's own width/height, so the export can rebuild the exact frame he drew against.
    var canvasAspect: CGFloat? = nil
    /// HOW BIG THE CLIP IS ON THAT CANVAS, 1 being the fitted size the crop rectangle assumes.
    ///
    /// ⚠️ A ZOOM-OUT CANNOT BE A CROP, which is why this exists at all: `cropRect` says which piece
    /// of the frame to keep, and there is no piece of a frame that means "the clip, smaller, with
    /// canvas around it". Only ever below 1 — a zoom IN is still expressed as a crop, because that
    /// is exactly what it is.
    var contentScale: CGFloat = 1
    /// What sits BEHIND a clip that does not cover the canvas, rendered by the editor from the same
    /// two sampled colours it draws on screen, so the surround he framed against is the surround
    /// that lands.
    var backdrop: UIImage? = nil
    /// Rounded corners on a shrunken clip, as a fraction of its width. 0 = square, which is what
    /// every pinch-to-shrink has always posted; only the repost card sets it.
    var holeCorner: CGFloat = 0

    /// The trim page's Adjust dial, -1…1 with 0 untouched. It rides here rather than on
    /// `StoryVideoPayload` because everything else the editor did to the picture rides here, and the
    /// export reads them together.
    var brightness: Double = 0

    /// Nothing to do — so the caller can hand back nil and keep the untouched path.
    ///
    /// ⚠️ BRIGHTNESS COUNTS. Leaving it out is how an adjusted clip would take the untouched export
    /// path and post at its original light.
    var isEmpty: Bool {
        overlay == nil && cropRect == nil && backdrop == nil && contentScale == 1
            && StoryVideoBrightness.isNeutral(brightness)
    }
}

// MARK: - Share Story

/// "Who can see your story", then Post.
///
/// REBUILT AROUND NAMED AUDIENCES (owner 2026-08-06, with his eight reference screens). It used to
/// be three radio buttons over two loose uid sets kept in UserDefaults, answered fresh every time.
/// It is a list of the audiences he owns now — Everyone, My Friends, and every custom story he has
/// made — with a + New that builds another one without leaving the post.
///
/// WHAT MAKES "changes won't affect stories you've already sent" TRUE is not care here, it is the
/// shape: `recipients(contacts:)` is resolved at this moment and written onto the story, and nothing
/// on a posted story points back at the list it came from. Edit the list tomorrow, rename it, delete
/// it — yesterday's story cannot notice. The reference app is built the same way for the same reason.
///
/// Posting kicks off a BACKGROUND upload (StoriesService.postStoryBackground) and pops to chat.
struct ShareStorySheet: View {
    /// Defaulted because the EDIT door has no picture to hand over: it is changing who can see a
    /// story whose media was uploaded hours ago and is not being touched. Every posting call site
    /// still passes one, exactly as before.
    var image: Data = Data()
    var caption: String = ""
    var video: StoryVideoPayload? = nil   // set → posts a video story instead of the photo
    /// Everything after the first item, in order. They post behind it and share this audience.
    var extras: [StoryExtra] = []
    /// The Link and Location stickers on the FIRST item. Each extra carries its own — see
    /// `StoryTapTarget` and the note on `StoryExtra.stickers`.
    var stickers: [StoryTapTarget] = []
    /// The first item's JPEG byte budget as the editor encoded it (`StoryPhoto.postCardBudget` for a
    /// post card's story, else `budget`), handed to the post so the service never re-encodes it.
    var byteLimit: Int = StoryPhoto.budget
    /// How long the story stays up: the panel's `storyExpiryHours`, or a Fariin Plus pick from the
    /// editor's caption bar (owner 2026-10-31, Plus 2026-11-19).
    var expiryHours: Double = Double(Limits.storyExpiryHours)
    /// ⚠️ THE STORY WHOSE AUDIENCE IS BEING CHANGED — set only by the "Edit viewers" door on a
    /// story that is already up, and nil for every post.
    ///
    /// His 2026-08-18 ask, and the reference app's own behaviour: the visibility of an active story
    /// can be changed after posting instead of deleting it and posting it again. It is the SAME
    /// sheet deliberately — he asked for his design left alone — with four differences, each of
    /// which is a thing that cannot mean anything about a story that already exists:
    ///
    ///   • "+ New" is gone, so no audience is created from here (his restriction), and with it the
    ///     One-Time Story entry, which is a kind of post rather than a setting on one.
    ///   • Block screenshots is gone: it is a property of the picture, not of who can see it, and
    ///     he asked for viewers only.
    ///   • The button says Update and writes to the existing story — no upload, no second story.
    ///   • The tick starts on the audience the story ACTUALLY went to, not on the store's default.
    var editing: Story? = nil
    /// ⛔ SET WHEN THIS POST IS A REPOST — see `StoryRepost`. It rides all the way from the story
    /// viewer's repost button, through the editor, to the document, and it is the ONLY thing that
    /// makes this post different from any other: the reposter picks their own audience here, their
    /// own caption, their own stickers, and the story gets its own 24 hours. All this carries is the
    /// credit line.
    var repostOf: StoryRepost? = nil
    var onPosted: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var store = StoryAudienceStore.shared
    @State private var contacts: [StoryContact] = []
    @State private var creating = false
    @State private var emptyAudienceAlert = false
    @State private var posting = false   // one-shot guard so a double-tap can't double-post
    /// ONE-TIME STORY: the people picked for THIS post, and nothing else.
    ///
    /// Deliberately not a `StoryAudience` and deliberately not in the store (the owner's call: "pick
    /// people each time… nothing is saved and there is no new row in the list"). It lives for the
    /// length of this sheet, becomes the audience while it is non-empty, and is gone the moment the
    /// sheet is. Choosing any saved audience clears it, which is what makes the tick mean one thing.
    /// ⛔ THE AUTHOR'S "do not let this be copied" SWITCH, per story.
    ///
    /// ⚠️ THE WORDING IS THE FEATURE'S HONESTY. `CaptureShield` holds what iOS actually enforces: a
    /// screen recording is genuinely defeated, a screenshot comes out black through a mechanism
    /// Apple has never documented, and a second phone photographing the screen defeats both and
    /// always will. So the row says "Block screenshots" and the line under it does not promise more
    /// than that.
    @State private var captureProtectedChoice = false
    @State private var groupAllowsReplies = true
    /// WHICH AUDIENCE THE SHEET HAS TICKED WHILE EDITING, held here rather than in the store.
    ///
    /// `StoryAudienceStore.selectedId` is the default for the NEXT post and is remembered between
    /// posts on purpose. Changing the audience of a story that is already up must not quietly change
    /// that — opening this sheet on an old Everyone story to look at it and closing it again would
    /// otherwise leave the next new story aimed at Everyone. Nil until `seedFromStory` runs.
    @State private var editSelection: String?
    /// An update that did not land, and it has to be SAID: the story keeps playing to its old
    /// audience either way, so a silent failure looks exactly like a success.
    @State private var updateError = false
    /// WHY it did not land, in the service's own words. A refusal and a dropped connection are two
    /// different things to be told, and `PostRefusal` already writes the sentence for each of them.
    @State private var updateErrorText = ""

    /// ⛔ WHAT ACTUALLY GETS POSTED, and a one-time story has no say in it. His 2026-08-18 order: "if
    /// user using One-Time Story it must always block screenshot, user cant make off".
    ///
    /// He is right that they belong together. A one-time story is the strongest promise this app
    /// makes about a picture — one person, one look, then gone — and a screenshot is the one move
    /// that breaks that promise permanently. Leaving the switch free would let somebody choose a
    /// guarantee and then quietly turn off the only thing defending it.
    ///
    /// Computed rather than written into the state, so the choice he made for ordinary stories is
    /// still there when he stops using one-time — the switch does not silently learn a new default
    /// from a post he made under a rule.
    /// NEVER ON A REPOST (owner 2026-10-15: "a repost can't block screenshots, it is already
    /// public"). Someone else's story was already shown to its own viewers; blocking captures of this
    /// copy would protect nothing, so a repost posts with it off and the switch is shown off, dimmed.
    private var captureProtected: Bool { repostOf == nil && (oneTimeActive || captureProtectedChoice) }
    @State private var oneTimePicking = false
    @State private var oneTimeViewers: Set<String> = []
    private var oneTimeActive: Bool { !oneTimeViewers.isEmpty }
    /// SEVERAL custom lists at once (owner 2026-08-09): ticking a second list ADDS it, and the post
    /// is ONE story whose audience is the union — his explicit answer, "do not create a separate
    /// story for each list". Sheet-local like the one-time set: the STORE still remembers exactly
    /// one audience between posts (the first-ticked list), because "which lists went together" is a
    /// property of a post, not a setting. Empty = the store's single selection rules, as always.
    @State private var multiCustom: Set<String> = []
    /// GROUP STORY (owner 2026-10-23): picked from Groups & Channels here, or handed in by the camera
    /// opened for a group (`GroupStoryCompose`). Either way the sheet becomes `groupBody`.
    @State private var pickedGroup: GroupStoryTarget?
    @State private var groupPicking = false
    private var groupTarget: GroupStoryTarget? {
        guard editing == nil, repostOf == nil else { return nil }
        return pickedGroup ?? GroupStoryCompose.target
    }

    private var contactIds: Set<String> { StoryContact.ids(contacts) }
    /// The Glowers audience's people, read here on the main actor and handed DOWN to the audience
    /// value — which is a pure struct and refuses to reach for a main-actor singleton itself. See
    /// the note on `StoryAudience.recipients`; this sheet is the one place that knows both sets.
    private var glowIds: Set<String> { GlowService.shared.glowRelationship }

    /// ⛔ WHO A GLOWERS STORY IS ACTUALLY ADDRESSED TO. The one answer, used by BOTH the post path
    /// and the audience edit, because they had drifted and the drift was the feature's worst bug —
    /// see the note at the edit's own call site.
    ///
    /// ⚠️ `realGlowRelationship`, NEVER `glowRelationship`. The screen-facing set carries demo
    /// people so he can see the feature working while testing; this one is what gets written into
    /// `recipientUids`, which the rules pin immutable at create. A demo uid in there is a real
    /// document naming somebody who does not exist, forever, with no way to edit it out. That is
    /// trap two of the two this feature has — see the Glow notes.
    ///
    /// ⛔ AND THE EXCEPT-LIST IS SUBTRACTED HERE, which is the audit's second finding. The Glowers
    /// page writes the people you have hidden from your glow into this audience's own `members`
    /// with `mode == .except` (`setHiddenFromGlow`), and the post path read the relationship
    /// straight out and never looked at them — so hiding somebody from your glow did nothing at all
    /// to the next Glowers post. The page said it worked; the story went to them anyway.
    ///
    /// ⚠️ `.only` NEVER REACHES THIS AUDIENCE (`GlowersPrivacyView` offers no such mode), so the
    /// `.except` test is the whole of it; written as a test rather than an unconditional subtract so
    /// that if a later mode is added this fails loudly instead of quietly subtracting the wrong set.
    private func glowersRecipients(_ a: StoryAudience) -> Set<String> {
        let hidden: Set<String> = a.mode == .except ? Set(a.members) : []
        return GlowService.shared.realGlowRelationship.subtracting(hidden)
    }

    /// The audience the sheet currently has ticked, and the one door that writes it. See
    /// `editSelection` for why editing does not touch the store.
    private var chosenId: String { editing == nil ? store.selectedId : (editSelection ?? store.selectedId) }
    private var chosen: StoryAudience { store.audience(id: chosenId) ?? store.myFriends }
    private func choose(_ id: String) {
        if editing == nil { store.select(id) } else { editSelection = id }
    }

    /// START ON THE AUDIENCE THE STORY ACTUALLY WENT TO. The store remembers the last audience
    /// POSTED to, which has nothing to do with the story being edited — without this, opening the
    /// sheet on a friends-only story could show Everyone already ticked, and one careless Update
    /// would widen it to the whole app.
    ///
    /// A custom list is matched BY NAME, because that is all a posted story carries: nothing on a
    /// story points back at the list it came from, which is what makes "changes never affect stories
    /// you've already sent" true by construction rather than by care. A comma-joined name is a post
    /// that went to several lists at once, and every one of them is ticked again. A name this phone
    /// does not know — the list was deleted, or the story was posted from another device — falls
    /// back to My Friends, which is the narrow way to be wrong rather than the wide one.
    private func seedFromStory(_ s: Story) {
        switch s.audienceLabel {
        case "everyone": editSelection = store.everyone.id
        // Without this, re-opening the audience sheet on a Glowers story would show My Friends
        // ticked — and saving would then MOVE the story to an audience he never chose.
        case "glowers": editSelection = StoryAudience.glowersId
        case "custom":
            let remembered = StoryPrefs.audienceName(storyId: s.id) ?? ""
            let names = Set(remembered.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty })
            let hits = store.all.filter { $0.kind == .custom && names.contains($0.name) }
            editSelection = hits.first?.id ?? store.myFriends.id
            if hits.count > 1 { multiCustom = Set(hits.map(\.id)) }
        default: editSelection = store.myFriends.id
        }
    }

    /// How tall the sheet has to be to show every audience without scrolling.
    ///
    /// Measured from the pieces rather than guessed as a fraction of the screen, because the same
    /// fraction is a different number of rows on every phone. The row height is the real one: two
    /// lines of text plus the 40pt badge and its padding.
    ///
    /// Bounded at both ends. The floor stops a two-row sheet from being a sliver; the ceiling is 88%
    /// of the screen, so even a full five custom stories leaves the story visible above it and the
    /// sheet still reads as a sheet. With his ceiling of five that works out at seven rows, which
    /// fits inside 88% on every phone we support — but the clamp stays, because a number that only
    /// happens to fit is a number waiting to stop fitting.
    private var sheetHeight: CGFloat {
        // Badge 40 + the row's own 2pt above and below + `audienceRowInsets`. It followed the list's
        // default padding before and has to follow ours now, or the detent budgets for a row taller
        // than the one it is drawing.
        let rowH: CGFloat = 60
        let chrome: CGFloat = 56      // the inline navigation bar
            + 44                      // "Who can see your story" + the New button
            + 76                      // Post Story and its padding
            + Self.bottomSafeInset    // the home indicator, which the button sits above
        let wanted = chrome + footerHeight
            // The Block-screenshots section is not drawn while editing viewers, so it is not budgeted
            // for either — a sheet measured from its pieces has to be measured from the pieces it has.
            + (editing == nil ? Self.captureSectionHeight : 0)
            // ⚠️ AND THE ONE-TIME ROW, WHICH IS DRAWN ABOVE THE LIST AND WAS NEVER COUNTED. His
            // 2026-08-18: the sheet is the right size for custom folders every time and wrong the
            // moment a one-time story is on it.
            //
            // `store.all` is the audiences he owns — Everyone, My Friends, his custom lists — and
            // the One-Time Story row is NOT one of them. It is inserted ahead of the `ForEach` by
            // `if oneTimeActive`, so the list draws one row more than the budget below pays for and
            // the sheet comes up exactly 60pt short. That shortfall lands on the last thing in the
            // sheet, which is why what he circled is the Block-screenshots switch squashed against
            // Post Story. Same shape of bug as the capture section not being budgeted at all, one
            // row further up.
            //
            // Safe to make the height depend on this one, unlike the ticked row: `oneTimeActive` is
            // `!oneTimeViewers.isEmpty`, which only moves when the one-time PICKER is used, and that
            // is a separate sheet that has been dismissed by the time this one is on screen again.
            // Nothing here can resize under the finger that is choosing.
            + (oneTimeActive ? rowH : 0)
            + rowH * CGFloat(max(2, store.all.count))
        return min(wanted, AppWindow.bounds.height * 0.88)
    }

    /// ⚠️ MEASURED, NOT BUDGETED. This used to be a flat 44 for "the footer line under the list",
    /// and the public footer is not a line — it is two sentences that wrap to two lines on a normal
    /// phone and three on a small one. So the sheet came up too short: the last audience row was cut
    /// in half and the paragraph was not on screen at all, which is his 2026-08-07 screenshot with
    /// the gap circled. The bottom safe area was missing from the budget too, so the shortfall was
    /// the footer's overflow PLUS the home indicator.
    ///
    /// Measured off the real string at the real font and the real width, so it cannot drift when the
    /// wording changes — and the wording here has already changed twice. Erring wide by design: the
    /// width is taken narrower than the text really gets, so an estimate that is wrong is wrong in
    /// the direction that leaves room rather than the one that clips.
    private var footerHeight: CGFloat {
        // ⚠️ THE TALLEST OF ALL THREE, NOT THE ONE CURRENTLY SHOWING, and that is not laziness.
        //
        // The footer changes with the selection: the public sentence is two lines, "Only the people
        // in this list can watch it." is one. Measuring the CURRENT one would make the detent a
        // function of which row is ticked — so tapping from Everyone to a custom story would resize
        // the sheet under his finger, mid-tap. A sheet that moves while you are choosing is worse
        // than one that is slightly tall, and it would have been my own regression rather than a bug
        // I inherited.
        //
        // Sizing to the maximum costs at most one line of empty space on the shorter texts and makes
        // the height depend only on the number of audiences, which is what he asked for.
        let candidates = [
            "Each person can open this once. As soon as they do it is gone for them, and they cannot open it again.",
            "Anyone on Fariin who opens your profile can watch this. People you have chatted with also get it in their stories.",
            "Only the people in this list can watch it."
        ]
        // A grouped list footer is footnote, inset from both edges by the list AND the cell.
        let width = max(120, AppWindow.bounds.width - 72)
        let font = UIFont.preferredFont(forTextStyle: .footnote)
        let tallest = candidates.map { text -> CGFloat in
            (text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: font], context: nil).height
        }.max() ?? 40
        return ceil(tallest) + 22   // the footer's own top and bottom padding
    }

    /// One line, and it is a `static let` for the same reason `footerHeight` measures its own
    /// strings: the height budget below reads THIS, so the sheet cannot be sized against a sentence
    /// the screen is no longer showing.
    static let captureFooter = "Screenshots and screen recordings come out blank."
    /// Why the switch will not move. Same length class as the line above it, so the sheet's height
    /// does not change when the audience does.
    static let captureLockedFooter = "Always on for a one-time story."

    /// What the Block-screenshots section costs the sheet — his "I can't see it without scrolling".
    ///
    /// ⚠️ IT WAS NOT IN THE BUDGET AT ALL. `sheetHeight` is measured from its pieces rather than
    /// guessed, and a whole new section was added to the list without adding it here, so the detent
    /// came up exactly one section too short and the switch sat below the fold. Same measured rule as
    /// the footer: the real string, the real font, the real width.
    private static var captureSectionHeight: CGFloat {
        let width = max(120, AppWindow.bounds.width - 72)
        // The taller of the two, never the one currently showing — the same rule and the same reason
        // as `footerHeight`: a detent that depends on which audience is ticked resizes the sheet
        // under the finger that is ticking it.
        let h = [captureFooter, captureLockedFooter].map { text -> CGFloat in
            (text as NSString).boundingRect(
                with: CGSize(width: width, height: .greatestFiniteMagnitude),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                attributes: [.font: UIFont.preferredFont(forTextStyle: .footnote)], context: nil).height
        }.max() ?? 20
        return 44                    // the switch's own row
            + 18                     // the gap a grouped list puts between two sections
            + ceil(h) + 14           // the footer and its padding
    }

    /// ⚠️ TIGHTER THAN THE LIST'S OWN, ON HIS 2026-08-18 "each one has more space, cut slightly".
    ///
    /// The row's CONTENT was never the problem: a 40pt badge and two lines with 2pt around them. What
    /// he circled is the grouped list's default padding, which measures about 15pt above and below
    /// every row — a 44pt row sitting in a 74pt slot. 8 leaves the touch target well over Apple's
    /// minimum and takes 14pt off each one, which on six audiences is most of a row's worth of sheet.
    ///
    /// ⚠️ HORIZONTAL IS MEASURED OFF HIS SCREENSHOT, NOT GUESSED AT THE DEFAULT. `listRowInsets`
    /// replaces all four, so naming only the vertical pair would shift every avatar and every tick
    /// sideways. 16 is where they already sit.
    /// ⚠️ THE NUMBER LIVES ON THE ROW NOW, not here, because the settings list draws the same row
    /// and had kept the grouped list's own 15pt — his 2026-08-18 "make it less, like the share
    /// sheet". One source, two lists. See `StoryAudienceRow.insets`.
    private static let audienceRowInsets = StoryAudienceRow<EmptyView>.insets

    /// The home indicator's strip. `postButton` is an edge-attached BAR now (`floatingBottomBar`)
    /// rather than a plain inset, and a bar still sits above the indicator — so the sheet's height
    /// budget needs the room for both exactly as before. The detent measures from the bottom of the
    /// screen and has to cover the bar, which is why this term stays even though nothing pads by it.
    private static var bottomSafeInset: CGFloat {
        UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow?.safeAreaInsets.bottom }
            .max() ?? 0
    }

    var body: some View {
        // ⛔ FARIIN'S LAST STEP — owner 2026-10-18. The camera opened from the "+" on Fariin's page
        // (`OfficialStoryCompose`): no audience (a Fariin story is for everyone), a link and how long
        // it stays up instead. Never for an edit or a repost.
        if OfficialStoryCompose.active, editing == nil, repostOf == nil {
            OfficialStoryForm(image: image, video: video, caption: caption, extras: extras, onPosted: onPosted)
        } else if let g = groupTarget {
            groupBody(g)
        } else {
            standardBody
        }
    }

    private var standardBody: some View {
        NavigationStack {
            List {
                Section {
                    // Only while it exists. A one-time story is this post and no other, so an empty
                    // row sitting here between posts would be an audience you cannot pick.
                    if oneTimeActive { oneTimeRow.listRowInsets(Self.audienceRowInsets) }
                    ForEach(store.all) { a in
                        Button { tapAudience(a) } label: {
                            StoryAudienceRow(audience: a, contacts: contactIds, glow: glowIds) {
                                StoryTick(on: tickOn(a))
                            }
                        }
                        // ⚠️ EVERY WORD IN THIS ROW WAS BLUE, AND `StoryAudienceRow` ALREADY ASKS FOR
                        // `.primary` AND `.secondary` — WHICH IS THE TRAP.
                        //
                        // Those two are HIERARCHICAL styles: they do not name a colour, they name a
                        // level of whatever the current foreground style is. Inside a `Button` that
                        // style is the tint, so `.primary` resolved to solid accent and `.secondary`
                        // to a faded accent. That is exactly his screenshot — a blue title over a
                        // paler blue subtitle — and it is why the row looked correct everywhere the
                        // accent happens to be white (see the accent-is-white-at-night family) and
                        // wrong the moment this sheet is drawn light.
                        //
                        // `.plain` takes the tint out of the label's foreground, so the two levels
                        // resolve against the label colour they were written for. The tick keeps its
                        // own colour, because it sets one.
                        .buttonStyle(.plain)
                        .listRowInsets(Self.audienceRowInsets)
                    }
                } header: {
                    HStack {
                        Text("Who can see your story")
                        Spacer()
                        // NOTHING NEW IS MADE FROM THE EDIT DOOR, on his restriction: no custom
                        // audience is created here, and no One-Time Story either — a one-time story
                        // is a kind of post, not a setting an existing story can be moved on to.
                        if editing == nil {
                            // ⛔ NO ONE-TIME REPOST — owner 2026-10-15: a repost is someone else's story
                            // passed on, so it cannot become a one-time story. The item stays in the
                            // menu, dimmed (a nil handler), as on the Settings page.
                            NewAudienceButton(onCustom: { creating = true },
                                              canAddCustom: store.canAddCustom,
                                              onOneTime: repostOf == nil ? { oneTimePicking = true } : nil,
                                              onGroup: repostOf == nil ? { groupPicking = true } : nil)
                        }
                    }
                    // Sentence case, his reference. A section header uppercases its text by
                    // default, and the + New button is not a header at all.
                    .textCase(nil)
                } footer: {
                    if oneTimeActive {
                        Text("Each person can open this once. As soon as they do it is gone for them, and they cannot open it again.")
                    } else if multiCustom.count > 1 {
                        // Same length class as the singular line, so `footerHeight`'s tallest-of-all
                        // measure is untouched.
                        Text("Only the people in these lists can watch it.")
                    } else {
                        Text(chosen.isPublic
                             ? "Anyone on Fariin who opens your profile can watch this. People you have chatted with also get it in their stories."
                             : "Only the people in this list can watch it.")
                    }
                }
                // ⚠️ NO ICON AND ONE SHORT LINE, both on his 2026-08-18 order with the row and the
                // paragraph circled. The eye-slash was the only glyph in a sheet whose other rows
                // carry a photograph of a person, so it read as a broken avatar rather than a symbol;
                // and three sentences of caveat under a switch is a warning label, not a subtitle.
                //
                // The honesty survives the cut, which was the condition on this string: it says the
                // capture comes out blank rather than that it cannot happen. What is gone is the
                // sentence about photographing the screen with another phone — true, and not
                // something to spend three lines of a posting sheet on.
                // ⚠️ VIEWERS ONLY WHILE EDITING, on his "only the already-available viewer options
                // can be selected and updated". Block screenshots is a property of the picture rather
                // than of who can see it, and a switch that is shown but never written would be worse
                // than one that is not shown at all.
                if editing == nil {
                    Section {
                        Toggle("Block screenshots", isOn: Binding(
                            get: { captureProtected },
                            // A locked switch that still moves under the finger is worse than one that
                            // does not move at all: it says the choice is yours and then takes it back.
                            set: { if !oneTimeActive && repostOf == nil { captureProtectedChoice = $0 } }))
                            // ⚠️ EXPLICIT GREEN, AND THAT IS NOT DECORATION. A `Toggle` wears the app's
                            // accent, and this app's accent is WHITE in dark mode — so the switch read as
                            // on-and-white against the track, which is his circle. Apple's own switch is
                            // `systemGreen` and everybody's eye already knows what that means.
                            .tint(Color(.systemGreen))
                            .disabled(oneTimeActive || repostOf != nil)
                    } footer: {
                        Text(repostOf != nil ? "A repost was already shared, so screenshots of it can't be blocked."
                             : oneTimeActive ? Self.captureLockedFooter : Self.captureFooter)
                    }
                }
            }
            // ⛔ A SYSTEM BAR, NOT A PADDED ROW AT THE BOTTOM — owner, 2026-09-11, quoting his own
            // rule back at me with this button ringed: "content inside the safe area is APP
            // CONTENT; system chrome / edge-attached UI is a SYSTEM BAR, system-positioned".
            //
            // It was already a `safeAreaInset`, which is the right PLACE but not the right THING:
            // an inset reserves a strip and the view fills it, so this button was carrying its own
            // `systemGroupedBackground` behind itself — a hand-drawn plate standing in for a bar.
            // `floatingBottomBar` is the app's own wrapper over `safeAreaBar` (iOS 26) with the
            // inset as its fallback, and a real bar brings its own material, its own height and its
            // own clearance over the home indicator. The hand-drawn background goes with it.
            //
            // Same change, same reasoning and the same sentence from him as the wallpaper sheet's
            // Apply buttons on 2026-09-02 — that note is worth reading beside this one.
            .floatingBottomBar { postButton }
            .navigationTitle("Share Story")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
            .alert("Couldn't update", isPresented: $updateError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(updateErrorText.isEmpty
                     ? "Who can see this story hasn't changed. Check your connection and try again."
                     : updateErrorText)
            }
            .alert("No one will see this", isPresented: $emptyAudienceAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Everyone in this list has been excluded or is no longer a chat. Pick another audience or add people to this one.")
            }
        }
        .onAppear {
            contacts = StoryContact.all()   // recomputed: a block made since this sheet was built must count
            if let editing, editSelection == nil { seedFromStory(editing) }
        }
        // A new list is SELECTED the moment it is made: he built it in the middle of posting, so it
        // is obviously the one he means. The reference app does the same.
        .sheet(isPresented: $creating) {
            CreateCustomStoryFlow(
                onCreated: { a in
                    oneTimeViewers = []
                    choose(a.id)
                    // Mid-multi-pick, the new list JOINS the ticks instead of replacing them — he
                    // built it while choosing lists, so it is one of the lists he is choosing.
                    if !multiCustom.isEmpty { multiCustom.insert(a.id) }
                    creating = false
                },
                onCancel: { creating = false })
        }
        // PICK THE PEOPLE, THEN COME BACK. Done does not post: the sheet already has a Post Story
        // button, and two ways to send from one screen is how somebody sends a story they meant to
        // reconsider. The picker's own Done is disabled until somebody is ticked, so a one-time
        // story can never arrive here with no recipients; the X clears the selection outright.
        .sheet(isPresented: $groupPicking) {
            GroupStoryPicker(onPick: { t in
                oneTimeViewers = []
                multiCustom = []
                pickedGroup = t
                groupPicking = false
            }, onCancel: { groupPicking = false })
        }
        .sheet(isPresented: $oneTimePicking) {
            NavigationStack {
                SelectViewersView(title: "One-Time Story", actionTitle: "Done",
                                  selected: $oneTimeViewers,
                                  onAction: { oneTimePicking = false },
                                  onCancel: { oneTimeViewers = []; oneTimePicking = false })
            }
        }
        // THE SHEET IS AS TALL AS ITS LIST (owner 2026-08-06: "the sheet height should fit the
        // content instead of using a fixed height"). It was a flat 60%, which fitted the two
        // built-ins and one custom story; his fourth row was cut off behind the Post button.
        .presentationDetents([.height(sheetHeight), .large])
        .presentationDragIndicator(.visible)
        // SOLID background — the default translucent material let the story photo show through the
        // sheet ("looks different"); this makes it a normal opaque grouped-list sheet.
        .presentationBackground(Color(.systemGroupedBackground))
    }

    /// The one-time selection, drawn as a row so it reads as the audience it currently is. Hand-built
    /// rather than squeezed into `StoryAudienceRow`, because that row takes a `StoryAudience` and
    /// this is deliberately not one — inventing a throwaway audience to satisfy a view is how a
    /// "nothing is saved" feature ends up saved.
    private var oneTimeRow: some View {
        Button { oneTimePicking = true } label: {
            HStack(spacing: 12) {
                ZStack {
                    Circle().fill(Color.orange.gradient)
                    Image(systemName: "flame.fill").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: 40, height: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text("One-Time Story").foregroundStyle(.primary).lineLimit(1)
                    Text(oneTimeViewers.count == 1 ? "1 person · viewed once"
                                                   : "\(oneTimeViewers.count) people · viewed once")
                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                StoryTick(on: true)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
    }

    /// ⛔ THE SHEET NOW OPENS BEFORE THE PICTURE EXISTS, so this is the one control that has to know
    /// (2026-08-21: "when i click Next, share story sheet is coming late, feeling lag").
    ///
    /// The editor used to render every item — a `flatten` per photo, a burn-in per video — and only
    /// then hand the finished bytes over, so the tap on Next bought a wait with nothing on screen but
    /// a spinner where the word had been. It presents immediately now and the render lands a moment
    /// later, which means for that moment `image` is empty.
    ///
    /// ⚠️ AND AN EMPTY POST IS THE ONE THING THAT MUST NOT GET THROUGH. `send` has always ended with
    /// `guard !data.isEmpty` for exactly that reason; with the sheet up early, the guard has to be
    /// HERE too or a fast thumb posts a zero-byte story. Editing an existing story is exempt: it
    /// uploads nothing and only changes who can see what is already up.
    private var isPreparing: Bool { editing == nil && image.isEmpty }

    /// THE LAST SHEET OF A GROUP STORY, owner 2026-10-23, his second picture: "Post story as" the
    /// group, one row, and the same Post Story button. No audience list: the group is the audience.
    private func groupBody(_ g: GroupStoryTarget) -> some View {
        NavigationStack {
            List {
                Section {
                    GroupStoryRow(name: g.name, photoUrl: g.photoUrl, members: g.memberCount,
                                  channel: g.isChannel || Conversation.Right.isChannel(g.id)) {
                        StoryTick(on: true)
                    }
                    .listRowInsets(Self.audienceRowInsets)
                } header: {
                    Text("Post story as \(g.name)")
                } footer: {
                    Text(g.isChannel || Conversation.Right.isChannel(g.id)
                         ? "The channel's followers see this story. It disappears after 24 hours."
                         : "Only members of this group can see this story. It disappears after 24 hours.")
                }
                Section {
                    Toggle("Block screenshots", isOn: $captureProtectedChoice)
                        .tint(Color(.systemGreen))
                } footer: {
                    Text(Self.captureFooter)
                }
                // owner 2026-10-27: a group story could not turn replies off.
                // Never for a channel (owner 2026-10-29: a channel has no replies). Its stories still
                // post with replies ON underneath: followers get no reply field anyway (the counts
                // footer), and the live rules refuse a story's heart when replies are off, so OFF
                // would cost a channel story its likes until the new rules (d024d561) are live.
                if !(g.isChannel || Conversation.Right.isChannel(g.id)) {
                    Section {
                        Toggle("Allow Replies", isOn: $groupAllowsReplies)
                            .tint(Color(.systemGreen))
                    }
                }
            }
            .floatingBottomBar { postButton }
            .navigationTitle("Share Story")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    // Back to the normal audiences when the group was picked here; a camera opened
                    // for a group has nowhere else to go, so its X closes the sheet.
                    Button {
                        if pickedGroup != nil { pickedGroup = nil } else { dismiss() }
                    } label: { Image(systemName: pickedGroup != nil ? "chevron.backward" : "xmark") }
                }
            }
        }
        // One height only (owner 2026-10-25, "don't open this sheet full"): picked from the audience
        // list, the old height went away and the sheet jumped to the large detent with empty room.
        .presentationDetents([.height(groupSheetHeight(g))])
        .presentationDragIndicator(.visible)
        .presentationBackground(Color(.systemGroupedBackground))
    }

    /// The same pieces `sheetHeight` adds up, for one row and its footer.
    private func groupSheetHeight(_ g: GroupStoryTarget) -> CGFloat {
        // + Allow Replies (72), + 3% of the screen (owner 2026-10-27, "add like 3": it was ~54%).
        // A channel has no Allow Replies row (owner 2026-10-31: "more empty space" over Post Story),
        // so its sheet is that much shorter.
        let channel = g.isChannel || Conversation.Right.isChannel(g.id)
        return 56 + 44 + 60 + 40 + Self.captureSectionHeight + 76 + Self.bottomSafeInset + (channel ? 0 : 72)
            + (AppWindow.bounds.height * 0.03).rounded()
    }

    /// Posts to the group: `StoriesService` reads its members from the server and the rules check I
    /// may still post there. The tag carries the group through the upload queue and any retry.
    private func postToGroup(_ g: GroupStoryTarget) {
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        posting = true
        let tag = StoryAudienceTag.group(g.id, name: g.name)
        if let video {
            StoriesService.shared.postVideoStoryBackground(
                videoURL: video.url, thumbnail: video.thumbnail, muted: video.muted,
                burn: video.burn, trim: video.trim, caption: caption, stickers: stickers,
                excluded: [], included: [], everyone: false,
                allowsReplies: groupAllowsReplies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
        } else {
            StoriesService.shared.postStoryBackground(
                image: image, caption: caption, stickers: stickers, byteLimit: byteLimit,
                excluded: [], included: [], everyone: false,
                allowsReplies: groupAllowsReplies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
        }
        for extra in extras {
            if let v = extra.video {
                StoriesService.shared.postVideoStoryBackground(
                    videoURL: v.url, thumbnail: v.thumbnail, muted: v.muted, burn: v.burn, trim: v.trim,
                    caption: extra.caption, stickers: extra.stickers,
                    excluded: [], included: [], everyone: false,
                    allowsReplies: groupAllowsReplies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            } else if let p = extra.photo {
                StoriesService.shared.postStoryBackground(
                    image: p, caption: extra.caption, stickers: extra.stickers,
                    excluded: [], included: [], everyone: false,
                    allowsReplies: groupAllowsReplies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            }
        }
        onPosted()
    }

    private var postButton: some View {
        Button { post() } label: {
            // UPDATE, NOT POST — his word, and the honest one: nothing is uploaded and no second
            // story is made, the one already up simply changes who can see it.
            Group {
                if isPreparing { ProgressView().tint(Color(.systemBackground)) }
                else { Text(editing == nil ? "Post Story" : "Update").font(.headline) }
            }
            // ⛔ BLUE, AND IT REVERSES THIS MORNING'S PASS — owner, 2026-09-11, with the button
            // ringed: "posted story button make it blue".
            //
            // What was here was `GlowStyle.accent` on his 2026-09-02 rule that the app is black and
            // white, and the note argued this capsule was the last loud blue on the story surface.
            // He has looked at the finished sheet and decided the primary action is the one place
            // that should be loud. His newer word, and the older note is kept above this one as
            // history rather than deleted.
            //
            // ⚠️ `Color.fariinAction` LITERALLY, WHICH IS NOT A FRESH CHOICE. The audience tick a few rows
            // above this button is `.blue` for a reason already written down in
            // `StoryAudienceViews`: the app's accent resolves near-grey there. Two blues in one
            // sheet that did not match would be worse than the grey was.
            //
            // ⚠️ AND THE LABEL IS A HARDCODED WHITE NOW, DELIBERATELY. It was
            // `Color(.systemBackground)` because the accent behind it flipped with the theme —
            // white by day, black by night — so the label had to flip with it. Blue does not flip,
            // so a flipping label would put BLACK text on blue at night. White on blue is right in
            // both themes and is what every system-blue capsule in iOS does.
            .foregroundStyle(Color.onFariinAction)
                .frame(maxWidth: .infinity).frame(height: 52)
                .background(Color.fariinAction, in: Capsule())
        }
        .buttonStyle(StoryPressStyle())
        .disabled(posting || isPreparing)
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    /// One tap on an audience row. Everyone and My Friends stay exclusive — a public post and a
    /// union of lists are different sentences, not different degrees. Custom lists TOGGLE, so a
    /// second tick ADDS a list rather than replacing the first (his 2026-08-09 ask).
    private func tapAudience(_ a: StoryAudience) {
        oneTimeViewers = []
        guard a.kind == .custom else { multiCustom = []; choose(a.id); return }
        var set = multiCustom
        // The single tick the store shows counts as one: tapping a SECOND list while "oky" is
        // ticked must read as adding to oky, not as replacing it silently.
        if set.isEmpty, chosen.kind == .custom { set.insert(chosen.id) }
        if set.contains(a.id) { set.remove(a.id) } else { set.insert(a.id) }
        multiCustom = set
        if set.isEmpty {
            // Unticking the last list cannot leave the post aimed at nothing — the same fallback
            // the store itself uses when a selected list is deleted.
            choose(store.myFriends.id)
        } else if chosen.kind != .custom || !set.contains(chosenId) {
            // The store remembers exactly ONE audience between posts; keep it on a ticked list.
            if let keep = store.all.first(where: { set.contains($0.id) }) { choose(keep.id) }
        }
    }

    private func tickOn(_ a: StoryAudience) -> Bool {
        guard !oneTimeActive else { return false }
        if multiCustom.isEmpty { return chosenId == a.id }
        return a.kind == .custom && multiCustom.contains(a.id)
    }

    private func post() {
        guard !posting else { return }   // ignore a second tap while the first is in flight
        if editing != nil { updateAudience(); return }
        if let g = groupTarget { postToGroup(g); return }
        if oneTimeActive { postOneTime(); return }
        if !multiCustom.isEmpty { postToLists(); return }
        let a = chosen
        let recipients = a.recipients(contacts: contactIds, hiddenFrom: store.hiddenFrom, glow: glowIds)
        // Block ONLY when you HAVE chats but this audience narrows down to literally no one. With no
        // chats at all, posting is still fine: it is YOUR OWN story and always visible to you, it
        // just has no other recipients yet. Without that carve-out a brand-new user could never post
        // their first story.
        if recipients.isEmpty && !contactIds.isEmpty {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyAudienceAlert = true
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        posting = true

        // The service still speaks in excluded/included/everyone, and that is the right seam to keep:
        // it resolves the audience against the LIVE chat list at upload time, which is what stops a
        // list holding somebody you blocked five minutes ago from reaching them. Everything above is
        // a nicer way of arriving at these three values.
        let everyone = a.isPublic
        // ⛔ EACH AUDIENCE'S OWN EXCLUSIONS, AND NOBODY ELSE'S (owner, 2026-08-20). The hide list is
        // Everyone's — see `StoryAudience.appliesGlobalHide`. My Friends brings its own except-list
        // and inherits nothing; a custom list brings names, which need no exclusions at all.
        let ownExcept: Set<String> = (a.kind == .myFriends && a.mode == .except) ? Set(a.members) : []
        let excluded: Set<String> = a.appliesGlobalHide ? ownExcept.union(store.hiddenFrom) : ownExcept
        let included: Set<String> = {
            if a.kind == .custom { return Set(a.members) }
            if a.kind == .myFriends && a.mode == .only { return Set(a.members) }
            // ⛔ GLOWERS TRAVELS AS AN EXPLICIT `included` SET, resolved HERE, not as a fourth flag
            // through four post entry points. The three-value seam this comment block describes is
            // deliberately narrow and worth keeping narrow.
            //
            // ⚠️ `resolveAudience` re-checks these against the live chat list at upload time, and
            // it carries a matching exception so glow-only people survive that intersection —
            // without it this resolves to nobody for exactly the people Glow exists for. The two
            // halves have to stay together; the note there says so too.
            if a.kind == .glowers { return glowersRecipients(a) }
            return []
        }()
        let replies = a.allowReplies
        // The label the header will show, decided here where the audience is actually known. The
        // NAME rides along for a custom list and is stored on this device only — see StoryAudienceTag.
        let tag: StoryAudienceTag = {
            switch a.kind {
            case .everyone: return .everyone
            case .glowers:  return .glowers
            case .custom:   return StoryAudienceTag(label: "custom", name: a.name, listIds: [a.id])
            default:        return .friends
            }
        }()

        if let video {
            StoriesService.shared.postVideoStoryBackground(
                videoURL: video.url, thumbnail: video.thumbnail, muted: video.muted,
                burn: video.burn, trim: video.trim, caption: caption, stickers: stickers,
                excluded: excluded, included: included, everyone: everyone, allowsReplies: replies,
                tag: tag, captureProtected: captureProtected,
                repostOf: repostOf, expiryHours: expiryHours)   // a video repost credits its author too
        } else {
            StoriesService.shared.postStoryBackground(
                image: image, caption: caption, stickers: stickers, byteLimit: byteLimit,
                excluded: excluded, included: included, everyone: everyone, allowsReplies: replies,
                tag: tag, captureProtected: captureProtected,
                // ⚠️ THE FIRST ITEM ONLY, AND THAT IS CORRECT RATHER THAN AN OVERSIGHT. A repost
                // comes from one story and produces one story; the `extras` loop below exists for a
                // multi-pick from the photo library, which the repost path cannot reach.
                repostOf: repostOf, expiryHours: expiryHours)
        }
        // The rest, in order, behind the first. The background posters already CHAIN rather than
        // cancel each other, so this queues instead of racing — which is what keeps a multi-item
        // post in the order the user arranged it.
        //
        // ⚠️ EACH EXTRA CARRIES ITS OWN CAPTION NOW. This used to send `""` on every one of them,
        // on the reasoning that a caption "belongs to the post" and repeating it would read as a
        // stutter. His 2026-08-17 report is that the premise was wrong: each picked picture becomes
        // its own story in the viewer, so a caption written on the third one had nowhere to go and
        // the field showed the first one's words whichever thumbnail was selected. The editor holds
        // one per item now, beside the crop and the drawing and the stickers.
        for extra in extras {
            if let v = extra.video {
                StoriesService.shared.postVideoStoryBackground(
                    videoURL: v.url, thumbnail: v.thumbnail, muted: v.muted, burn: v.burn, trim: v.trim,
                    caption: extra.caption, stickers: extra.stickers,
                    excluded: excluded, included: included, everyone: everyone,
                    allowsReplies: replies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            } else if let p = extra.photo {
                StoriesService.shared.postStoryBackground(
                    image: p, caption: extra.caption, stickers: extra.stickers,
                    excluded: excluded, included: included, everyone: everyone,
                    allowsReplies: replies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            }
        }
        onPosted()   // dismisses the editor -> back to chat; upload runs in the background
    }

    /// UPDATE, NOT POST. The story keeps its id, its posting time, its media, its caption and
    /// everybody who has already seen it; only who can see it changes. Nothing is uploaded and no
    /// second story is created — see `StoriesService.updateStoryAudience`.
    ///
    /// ⚠️ IT ARRIVES AT THE SAME THREE VALUES THE POST PATH DOES, and that is deliberate rather
    /// than repetitive. The service speaks in excluded/included/everyone and resolves them against
    /// the live chat list, so an EDITED audience and a POSTED one have to be derived the same way or
    /// "My Friends" would quietly mean two different sets of people depending on which door you came
    /// through. The empty-audience guard is the post path's, for the same reason.
    ///
    /// ⚠️ THE FAILURE IS SHOWN. The story goes on playing to its old audience when this does not
    /// land, so a swallowed error is indistinguishable from success — and the one error that is
    /// likely here is a refusal from the security rules, which is invisible by nature.
    private func updateAudience() {
        guard let story = editing else { return }
        // Several custom lists ticked at once resolve to their UNION, exactly as a post to several
        // lists does: one story, one audience, no copies. See `postToLists`.
        let lists = store.all.filter { $0.kind == .custom && multiCustom.contains($0.id) }
        let multi = lists.count > 1
        let a = chosen
        let recipients = multi
            ? lists.reduce(into: Set<String>()) {
                $0.formUnion($1.recipients(contacts: contactIds, hiddenFrom: store.hiddenFrom, glow: glowIds))
              }
            : a.recipients(contacts: contactIds, hiddenFrom: store.hiddenFrom, glow: glowIds)
        // Block ONLY when there are chats and this audience narrows to nobody — the post path's rule.
        // With no chats at all it is still my own story and still visible to me.
        if recipients.isEmpty && !contactIds.isEmpty {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyAudienceAlert = true
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        posting = true

        let everyone = !multi && a.isPublic
        // Each audience's own exclusions and nobody else's — see `StoryAudience.appliesGlobalHide`.
        // A multi-list edit names people, so it carries none at all.
        let ownExcept: Set<String> = (!multi && a.kind == .myFriends && a.mode == .except)
                                     ? Set(a.members) : []
        let excluded: Set<String> = (!multi && a.appliesGlobalHide)
                                    ? ownExcept.union(store.hiddenFrom) : ownExcept
        let included: Set<String> = {
            if multi { return lists.reduce(into: Set<String>()) { $0.formUnion(Set($1.members)) } }
            if a.kind == .custom { return Set(a.members) }
            if a.kind == .myFriends && a.mode == .only { return Set(a.members) }
            // ⛔ THE BRANCH THAT WAS MISSING — the audit's first finding, and the worst bug in the
            // feature. The `tag` block below has said `.glowers` all along, so an edit to Glowers
            // shipped `included == []` with a Glowers label: `resolveAudience`'s bottom line handed
            // back the WHOLE POOL, the header still read "glowers", and `recipientUids` was pinned
            // immutable on the way out. Editing a story to a narrower audience made it wider, and
            // nothing said so. Same helper as the post path so the two cannot drift again.
            if a.kind == .glowers { return glowersRecipients(a) }
            return []
        }()
        // The strictest list wins when several are combined, the same direction every other privacy
        // rule in this sheet leans.
        let replies = multi ? lists.allSatisfy { $0.allowReplies } : a.allowReplies
        let tag: StoryAudienceTag = {
            if multi {
                return StoryAudienceTag(label: "custom",
                                        name: lists.map(\.name).joined(separator: ", "),
                                        listIds: lists.map(\.id))
            }
            switch a.kind {
            case .everyone: return .everyone
            case .glowers:  return .glowers
            case .custom:   return StoryAudienceTag(label: "custom", name: a.name, listIds: [a.id])
            default:        return .friends
            }
        }()

        // ⚠️ THE PILL IS CHANGED HERE, NOT BY THE RELOAD, AND THAT IS HIS "not chnaging real time".
        //
        // The old comment below promised the reload was what kept the header pill honest. It cannot
        // be: `StoryViewer` takes `let groups: [StoryGroup]`, an immutable snapshot captured when the
        // viewer was presented, so re-reading the repository changes nothing that is already on
        // screen. And the reconcile that DOES push fresh buckets into mounted pages is keyed on
        // `reconcileSignature`, which is bucket and item IDs only — an audience change moves no id,
        // so it never fires. That is why the new label only appeared after leaving the story and
        // coming back, which is a fresh snapshot.
        //
        // The title travels with it because the words are the audience's own (`a.title`, or the
        // joined list names when several are ticked) and the host would otherwise have to re-derive
        // them from a story it has not been told about yet.
        NotificationCenter.default.post(
            name: .init("storyAudienceUpdatedLocally"), object: nil,
            userInfo: ["id": story.id, "label": tag.label,
                       "title": multi ? lists.map(\.name).joined(separator: ", ") : a.title])
        // ⚠️ AND THE SHEET GOES NOW, NOT TWO ROUND TRIPS LATER — his "its taking time to close sheet".
        //
        // This used to await the write AND then a forced full reload of every story before it would
        // dismiss, so the sheet sat there for two networks in series after the tap. Nothing about
        // either was needed to CLOSE it: the choice is already made, the pill above is already
        // correct, and the write is the app's business rather than his.
        onPosted(); dismiss()
        Task {
            do {
                try await StoriesService.shared.updateStoryAudience(
                    story, excluded: excluded, included: included, everyone: everyone,
                    allowsReplies: replies, tag: tag)
                // Still worth doing, just not worth waiting for: it puts the repository in step for
                // the NEXT time the viewer is opened from a fresh snapshot.
                await StoriesRepository.shared.load(force: true)
            } catch {
                // ⚠️ THE FAILURE IS STILL SHOWN, and it has to be — the story goes on playing to its
                // old audience when this does not land, and the likeliest error here is a refusal
                // from the security rules, which is invisible by nature. The sheet is gone by now, so
                // it is the host that says so, the same way a failed delete does. The reload puts the
                // truthful label back underneath the toast.
                await StoriesRepository.shared.load(force: true)
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .init("storyAudienceUpdateFailed"), object: nil,
                        userInfo: ["id": story.id,
                                   "message": (error as? LocalizedError)?.errorDescription
                                       ?? "Couldn't update who can see this. Check your connection and try again."])
                }
            }
        }
    }

    /// SEVERAL LISTS, ONE STORY — his 2026-08-09 answer, in his words: "one single story that all
    /// the selected lists can see. Do not create a separate story for each list." So the audience
    /// is the UNION, resolved per list exactly the way a single list is (live chats, hidden-from
    /// subtracted), then joined; the service still receives one included set and posts one story.
    ///
    /// Replies are allowed only when EVERY selected list allows them: combining lists must never
    /// hand reply rights to people whose own list has them switched off — the strictest list wins,
    /// the same direction every other privacy rule here leans.
    private func postToLists() {
        let lists = store.all.filter { $0.kind == .custom && multiCustom.contains($0.id) }
        guard !lists.isEmpty else {
            // Every ticked list was deleted from another screen while this sheet sat open.
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyAudienceAlert = true
            return
        }
        let recipients = lists.reduce(into: Set<String>()) {
            $0.formUnion($1.recipients(contacts: contactIds, hiddenFrom: store.hiddenFrom, glow: glowIds))
        }
        if recipients.isEmpty && !contactIds.isEmpty {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyAudienceAlert = true
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        posting = true

        let included = lists.reduce(into: Set<String>()) { $0.formUnion(Set($1.members)) }
        // A custom list is a set of names somebody typed. Everyone's hide list has no business in it
        // — see `StoryAudience.appliesGlobalHide`.
        let excluded: Set<String> = []
        let replies = lists.allSatisfy { $0.allowReplies }
        // The header badge reads every list it went to. Device-local, like every custom name.
        let tag = StoryAudienceTag(label: "custom",
                                   name: lists.map(\.name).joined(separator: ", "),
                                   listIds: lists.map(\.id))

        if let video {
            StoriesService.shared.postVideoStoryBackground(
                videoURL: video.url, thumbnail: video.thumbnail, muted: video.muted,
                burn: video.burn, trim: video.trim, caption: caption, stickers: stickers,
                excluded: excluded, included: included, everyone: false, allowsReplies: replies,
                tag: tag, captureProtected: captureProtected,
                // A repost sent to a custom list keeps its credit (it was dropped on this path).
                repostOf: repostOf, expiryHours: expiryHours)
        } else {
            StoriesService.shared.postStoryBackground(
                image: image, caption: caption, stickers: stickers, byteLimit: byteLimit,
                excluded: excluded, included: included, everyone: false, allowsReplies: replies,
                tag: tag, captureProtected: captureProtected,
                repostOf: repostOf, expiryHours: expiryHours)
        }
        // ⚠️ `stickers:` HAS TO BE PASSED ON EVERY CALL IN EVERY ONE OF THE THREE POST PATHS — the
        // first item's as well as the extras'. It defaults to empty, so an omission is silent: the
        // sticker is still DRAWN into the picture by the editor, and only the tap target is missing.
        // That is what a Link sticker to a custom list looked like for a while, a photograph of a
        // button that does nothing, while the same post to friends kept working. The extras were
        // repaired first and the first item was left behind, so check both halves, not one.
        for extra in extras {
            if let v = extra.video {
                StoriesService.shared.postVideoStoryBackground(
                    videoURL: v.url, thumbnail: v.thumbnail, muted: v.muted, burn: v.burn, trim: v.trim,
                    caption: extra.caption, stickers: extra.stickers,
                    excluded: excluded, included: included, everyone: false,
                    allowsReplies: replies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            } else if let p = extra.photo {
                StoriesService.shared.postStoryBackground(
                    image: p, caption: extra.caption, stickers: extra.stickers,
                    excluded: excluded, included: included, everyone: false,
                    allowsReplies: replies, tag: tag, captureProtected: captureProtected, expiryHours: expiryHours)
            }
        }
        onPosted()
    }

    /// The one-time post. Same pipeline, same background upload, one flag different.
    ///
    /// The people are the ones just picked, full stop — no `recipients(contacts:)` resolve against an
    /// audience, because there is no audience. "Hide my stories from X" still applies: it is a
    /// standing instruction about a person, not a property of a list, and the owner's rule is that no
    /// list however it is built can put a hidden person back in.
    ///
    /// Empty is impossible from the UI (the picker's Done is disabled until somebody is ticked), but
    /// it is checked anyway rather than trusted, because this is the one path where an empty audience
    /// would post a story nobody can ever open and the author could not tell.
    private func postOneTime() {
        // ⛔ NOT SUBTRACTED BY THE HIDE LIST, AND THIS WAS THE BUG HE PHOTOGRAPHED. A one-time story
        // is addressed to people picked one at a time, by hand, in this sheet. Subtracting Everyone's
        // hide list from that could empty an audience of exactly the person just chosen, and the
        // sheet then refused to post with "No one will see this" — refusing an instruction it had
        // just watched him give. Picking somebody outranks a standing rule about crowds; a BLOCK
        // still beats everything and is removed from the pool long before this.
        let people = oneTimeViewers
        guard !people.isEmpty else {
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            emptyAudienceAlert = true
            return
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        posting = true

        if let video {
            StoriesService.shared.postVideoStoryBackground(
                videoURL: video.url, thumbnail: video.thumbnail, muted: video.muted,
                burn: video.burn, trim: video.trim, caption: caption, stickers: stickers,
                excluded: [], included: people, everyone: false,
                allowsReplies: true, tag: StoryAudienceTag(label: "oneTime"), captureProtected: captureProtected,
                repostOf: repostOf, expiryHours: expiryHours)   // a repost sent one-time keeps its credit too
        } else {
            StoriesService.shared.postStoryBackground(
                image: image, caption: caption, stickers: stickers, byteLimit: byteLimit,
                excluded: [], included: people, everyone: false,
                allowsReplies: true, tag: StoryAudienceTag(label: "oneTime"), captureProtected: captureProtected,
                repostOf: repostOf, expiryHours: expiryHours)
        }
        for extra in extras {
            if let v = extra.video {
                StoriesService.shared.postVideoStoryBackground(
                    videoURL: v.url, thumbnail: v.thumbnail, muted: v.muted, burn: v.burn, trim: v.trim,
                    caption: extra.caption, stickers: extra.stickers,
                    excluded: [], included: people, everyone: false,
                    allowsReplies: true, tag: StoryAudienceTag(label: "oneTime"), captureProtected: captureProtected, expiryHours: expiryHours)
            } else if let p = extra.photo {
                StoriesService.shared.postStoryBackground(
                    image: p, caption: extra.caption, stickers: extra.stickers,
                    excluded: [], included: people,
                    everyone: false, allowsReplies: true, tag: StoryAudienceTag(label: "oneTime"), captureProtected: captureProtected, expiryHours: expiryHours)
            }
        }
        onPosted()
    }
}

/// Fariin's form at the end of the normal story flow (see `OfficialStoryCompose`). The words are the
/// admin panel's own: a button label and its link, both or neither, and how long it stays up.
private struct OfficialStoryForm: View {
    let image: Data
    let video: StoryVideoPayload?
    let caption: String
    let extras: [StoryExtra]
    let onPosted: () -> Void

    @State private var draft = OfficialStoryCompose.Draft()
    @State private var posting = false
    @State private var error: String?

    private var preparing: Bool { image.isEmpty && video == nil }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Learn more", text: $draft.buttonText)
                        .textInputAutocapitalization(.sentences)
                    TextField("https://", text: $draft.buttonUrl)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("Button").textCase(nil)
                } footer: {
                    Text("Optional. A button at the bottom of the story that opens this link. The link starts with https:// or kulan://")
                }
                Section {
                    Picker("Stays up", selection: $draft.hours) {
                        ForEach(OfficialStoryCompose.hourChoices, id: \.self) { Text("\($0) h").tag($0) }
                    }
                    .pickerStyle(.segmented)
                } header: {
                    Text("Stays up").textCase(nil)
                }
                // WHO SEES IT — owner 2026-10-23: the admin panel's choices, from the phone too.
                Section {
                    Picker("Who sees it", selection: $draft.scope) {
                        Text("All users").tag("everyone")
                        Text("New users").tag("welcome")
                        if AdminStore.shared.can(.targetCountry) { Text("Countries").tag("countries") }
                    }
                    .pickerStyle(.segmented)
                    if draft.scope == "countries" {
                        NavigationLink {
                            OfficialCountryPicker(selected: $draft.countries)
                        } label: {
                            LabeledContent("Countries", value: draft.countries.isEmpty
                                           ? "Choose" : draft.countries.joined(separator: ", "))
                        }
                    }
                } header: {
                    Text("Who sees it").textCase(nil)
                } footer: {
                    Text(audienceFooter)
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .navigationTitle("Post as Fariin")
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Button { post() } label: {
                    Group {
                        if posting || preparing { ProgressView().tint(Color.onFariinAction) }
                        else { Text("Post Story").font(.headline) }
                    }
                    .foregroundStyle(Color.onFariinAction)
                    .frame(maxWidth: .infinity).frame(height: 52)
                    .background(Color.fariinAction, in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(posting || preparing)
                .padding(.horizontal, 16).padding(.vertical, 10)
            }
        }
        .presentationDetents([.large])
        .interactiveDismissDisabled(posting)
    }

    private var audienceFooter: String {
        switch draft.scope {
        case "welcome": return "Only new accounts see it, as Fariin, until it comes down."
        case "countries": return "Only people in these countries see it, as Fariin, until it comes down."
        default: return "Everyone sees it, as Fariin, until it comes down."
        }
    }

    /// Posted here, not in the background like a person's story: the server can refuse (a bad link,
    /// a permission taken away), and the admin has to see that sentence on this sheet.
    private func post() {
        let t = draft.buttonText.trimmingCharacters(in: .whitespaces)
        let u = draft.buttonUrl.trimmingCharacters(in: .whitespaces)
        if t.isEmpty != u.isEmpty {
            error = t.isEmpty ? "Give the button a label, like \"Learn more\"." : "Give the button a link."
            return
        }
        if draft.scope == "countries", draft.countries.isEmpty {
            error = "Choose at least one country."
            return
        }
        // owner 2026-10-23 ("the page is frozen until the upload finishes"): the form closes now and
        // the upload goes on in the background, ringing Fariin's picture (`OfficialStoryUploads`);
        // a refusal is shown on Fariin's page instead of here.
        error = nil
        OfficialStoryUploads.shared.run(image, video: video, caption: caption, extras: extras, draft: draft)
        onPosted()
    }
}

/// The countries a Fariin story goes to, by two-letter code (the server's form). The phone's own
/// country is offered first and ticked when the list opens empty ("same country").
private struct OfficialCountryPicker: View {
    @Binding var selected: [String]
    @State private var query = ""

    private static let all: [(code: String, name: String)] = Locale.Region.isoRegions
        .map(\.identifier)
        .filter { $0.count == 2 && $0.allSatisfy(\.isLetter) }
        .compactMap { c in Locale.current.localizedString(forRegionCode: c).map { (c, $0) } }
        .sorted { $0.name < $1.name }

    private var mine: String? { Locale.current.region?.identifier }

    private var shown: [(code: String, name: String)] {
        let q = query.trimmingCharacters(in: .whitespaces)
        var list = Self.all
        if let mine, let i = list.firstIndex(where: { $0.code == mine }) { list.insert(list.remove(at: i), at: 0) }
        guard !q.isEmpty else { return list }
        return list.filter { $0.name.localizedCaseInsensitiveContains(q) || $0.code.localizedCaseInsensitiveContains(q) }
    }

    var body: some View {
        List(shown, id: \.code) { c in
            Button {
                if let i = selected.firstIndex(of: c.code) { selected.remove(at: i) } else { selected.append(c.code) }
            } label: {
                HStack {
                    Text(c.name).foregroundStyle(.primary)
                    Text(c.code).foregroundStyle(.secondary)
                    Spacer()
                    if selected.contains(c.code) { Image(systemName: "checkmark").foregroundStyle(Color.fariinAction) }
                }
            }
        }
        .searchable(text: $query)
        .navigationTitle("Countries")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if selected.isEmpty, let mine { selected = [mine] } }
    }
}
