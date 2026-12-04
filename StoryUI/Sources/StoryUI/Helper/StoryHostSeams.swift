//
//  StoryHostSeams.swift
//  StoryUI
//
//  The two small places where the library asks the APP a question, plus the one call the app makes
//  when the viewer goes away.
//
//  ⚠️ THIS FILE REPLACES `StoryPlaybackResume.swift`, AND ALMOST ALL OF THAT FILE IS DELETED RATHER
//  THAN MOVED. What it held was a frame bank, a separate cover cache, a memo of card-sized copies and
//  a weak map from a shared `AVPlayer` to whichever story last claimed it. Every one of those existed
//  to paper over a single player being handed clip after clip:
//
//    * `frames` / `cardFrames` — a photograph of the live clip, because a paused card could not BE a
//      player. A clip's own player stays alive and paused now, and `StoryVideoFrames` generates the
//      picture from the file at the second that player is on.
//    * `covers` / `usableCoverFrame` — a SECOND slot, added because the card's question ("where was
//      this clip") and the cover's question ("what is about to play") were fighting over one, and one
//      shipped build had the opening frame overwriting the card's. Two questions, two entry points on
//      `StoryVideoFrames`, no shared slot to fight over.
//    * `StoryPlaybackClock` — a weak `AVPlayer → URL` map so the progress bar could tell whether the
//      shared player was on the story it was drawing. A session claimed by the item view itself
//      answers that by construction.
//

import UIKit
import SwiftUI

/// A MENTION IS A PERSON, AND ONLY THE APP KNOWS PEOPLE.
///
/// Caption mentions are drawn by the library as links carrying this scheme, and the HOST resolves the
/// username and opens that profile. Keeping the resolution outside means the library never learns
/// what a username is, which is the same line every other host callback here draws.
///
/// ⚠️ IT REUSES THE APP'S OWN DEEP LINK RATHER THAN INVENTING A SCHEME. `kulan://u/<handle>` is
/// already the app's "open this person" route — the same one a shared profile link and a chat
/// @username use — so a caption mention needs NO new host code and cannot drift from what a mention
/// means everywhere else in the app: one route, one meaning.
/// ⛔ A CAPTION LINK OPENS IN THE APP'S OWN BROWSER — owner 2026-10-16: "it opens a browser but not
/// mine". The library knows no browser; the host installs this and the caption hands links to it.
/// Nil = the system (the old behaviour).
public enum StoryLinkOpener {
    public static var handler: ((URL) -> Void)?
}

public enum StoryMention {
    /// ⛔ MY OWN @NAME IS PLAIN TEXT — owner 2026-10-16: "when the mention is my username I can't
    /// click it". The host sets the signed-in user's username (lowercased); a caption mention that
    /// matches it is drawn as ordinary text, not a link, so there is nothing to tap.
    public static var selfUsername: String = ""

    public static func url(for username: String) -> URL? {
        URL(string: "kulan://u/\(username)")
    }
}

/// A WAY FOR THE LIBRARY TO ASK THE APP FOR A POSTER IT HAS ALREADY DECODED.
///
/// A story video is hidden until its first frame exists, and what you look at until then is the
/// still underneath it. The library's own poster lookup reads `URLCache.shared` and `StoryDiskCache`,
/// both of which are ITS caches, while the app draws the stories row and the carousel through its own
/// and warms that one. For a story just posted, or one whose cover came down for the ROW rather than
/// for the viewer, both of the library's caches miss, the poster becomes a network fetch, and there
/// is nothing to hold the frame — which is the black.
///
/// So this is the seam that gives the hide-until-ready rule something to hide BEHIND. One synchronous
/// memory-only closure, installed by the app. Nil is a normal answer and falls straight through to
/// the two caches and the network exactly as before, so this can never make a poster arrive later
/// than it used to; it can only make one arrive sooner.
/// "GET NOTIFICATIONS" ON SOMEBODY'S STORY — whether this author's new stories notify me. Only the
/// app knows (owner, 2026-10-16). Nil, or a nil answer, means the menu does not offer it.
/// SOMETHING THE APP PUTS AT THE LEFT OF A PLAIN STORY'S BOTTOM ROW (owner 2026-10-18: an admin
/// sees the view count on Fariin's official stories). Asked per story id while the row draws; nil, or
/// a nil answer, draws nothing and the row is exactly as before. Who may see it is the app's call.
public enum StoryFooterAccessory {
    public static var view: ((String) -> AnyView?)?
}

public enum StoryNotifySeam {
    public static var isOn: ((String) -> Bool?)?
}

/// The header photo's shape for a ring (key "g:" + group id), nil = the usual circle. A channel's is
/// the app's squircle (owner 2026-10-29); the library draws whatever shape it is handed.
public enum StoryAvatarShapeSeam {
    public static var shape: ((String) -> AnyShape?)?
}

/// Is the viewer the owner or an admin of the group whose ring this is (key "g:" + group id)? Then
/// the menu has no Hide Stories or Report: it is their own group (owner 2026-10-26).
public enum StoryGroupStaffSeam {
    public static var isStaff: ((String) -> Bool)?
    /// The admin panel hid Report on this group (an official group): no Report, Hide Stories stays.
    public static var noReport: ((String) -> Bool)?
}

/// Has the viewer hidden this author's stories (key = the story's user id)? Then the menu offers
/// "Show Stories" in Hide Stories' place and posts "storyActionUnhide" with the user id as the
/// object (owner 2026-12-03: a hidden person's story opened from the Hidden list said Hide again).
public enum StoryHiddenSeam {
    public static var isHidden: ((String) -> Bool)?
}

/// May the viewer edit the story on screen? The host sets it as the story changes: true when I
/// posted it, a group story included. The menu offers "Edit Story" (owner 2026-11-20, it replaced
/// Edit Caption / Add Caption) and posts "storyActionEditStory".
public enum StoryCaptionEditSeam {
    public static var canEditCurrent = false
    /// ⛔ ASKED FOR THE STORY THE MENU IS DRAWN FOR (owner 2026-11-29: "Edit Story" on my repost did
    /// nothing). `canEditCurrent` is written by the host AFTER the header has drawn the new story, and
    /// a static write redraws nothing, so the menu kept the previous story's answer: Edit Story on a
    /// repost, whose editor the host then refused. Nil (a story the host does not know) falls back to
    /// `canEditCurrent`.
    public static var canEdit: ((String) -> Bool?)?
    /// Does that story have a caption now? Kept for the host; the menu no longer reads it.
    public static var hasCaption = false
}

/// May the viewer save (download) somebody else's story on screen? Fariin's official stories, and
/// a group story that may be passed on (owner 2026-10-27). My own always have Save.
public enum StorySaveSeam {
    public static var canSaveCurrent = false
}

/// One diagnostic line into the app's own log (the host wires its `DiagLog`). Nil writes nothing.
public enum StoryDiagSeam {
    public static var log: ((String) -> Void)?
    /// Ask the host to send its log soon (a slow or failed story load). Nil does nothing.
    public static var flag: (() -> Void)?
}

/// The STORYIMG# lines, photo and video alike: at most 30 a launch, and at most 3 upload requests,
/// so a bad network cannot fill the log or send it over and over. Any thread.
enum StoryLoadDiag {
    private static let lock = NSLock()
    private static var lines = 0
    private static var flags = 0

    static func line(_ text: String, flag: Bool) {
        lock.lock()
        let write = lines < 30
        if write { lines += 1 }
        let send = write && flag && flags < 3
        if send { flags += 1 }
        lock.unlock()
        guard write, let log = StoryDiagSeam.log else { return }
        log(text)
        if send { StoryDiagSeam.flag?() }
    }
}

public enum StoryPosterSource {
    /// Must be synchronous and memory-only — it is called on the main thread on the frame a story
    /// opens, which is the whole point of it.
    public static var provider: ((String) -> UIImage?)?
    /// The same, but only the full picture and never a card's small copy: safe to keep as the media.
    public static var fullMedia: ((String) -> UIImage?)?
}

/// WHAT THE APP CALLS WHEN THE VIEWER IS GONE.
///
/// One entry point, because the two things it does have to happen together: a retained item view
/// holds a live `AVPlayer`, and a generated frame is several megabytes. Leaving either behind after
/// the viewer closes is a story that keeps decoding in the background, or a card that opens showing
/// where a clip was in a session that has ended.
@MainActor
public enum StoryVideoHost {
    /// THE STORIES THE PREVIEW ROW LAID OUT THIS PASS — their `validIds`, published by the thing that
    /// computes it.
    ///
    /// ⚠️ IT COMES FROM THE ROW NOW, AND THAT IS THE FIX RATHER THAN THE PLUMBING.
    ///
    /// The reference app has ONE loop: the same pass that positions an item is the pass that decides
    /// the item is still valid, so what is laid out and what is retained cannot disagree. We had two
    /// answers to that one question — the row's own visibility window (their formula, verbatim) and a
    /// separate hand-written "centre ±1" on the library side. The ±1 was the narrower of the two, so
    /// a story two cards away was destroyed while the row was still drawing it: watch A, open the
    /// sheet, swipe to B then C, and A's player was torn down on the second swipe. Swiping back
    /// built a new one, and a new player starts at zero.
    ///
    /// Now there is one answer and it is the row's, which is theirs.
    public static func previewWindow(_ storyIds: Set<String>) {
        StoryItemViewStore.setWindow(storyIds)
    }

    /// ⚠️ ONLY THE CENTRAL STORY MAY PLAY, RE-ASSERTED BY THE THING THAT DECIDES WHAT CENTRAL MEANS.
    ///
    /// Theirs settles this inside the layout loop, per item, on every pass:
    ///
    ///     var itemProgressMode = self.itemProgressMode()
    ///     if index != centralIndex { itemProgressMode = .pause }
    ///     view.setProgressMode(mode: itemProgressMode, isCentral: index == centralIndex && ...)
    ///
    /// So "which one is playing" is a pure function of the row's own centre, recomputed with the
    /// positions rather than reacted to afterwards.
    ///
    /// Ours had it as an EVENT — `StoryDetailView` calls `pauseAllExcept` when the library's item
    /// changes — and since the pager jump was deferred to the row settling, that event now fires only
    /// at rest. Anything that moved the centre without changing the library's item left a retained
    /// player un-re-paused. Belt in most states, because the sheet pauses everything anyway; it stops
    /// being belt the moment a state change misses, and half a second is the window a poll leaves.
    ///
    /// The row calls this whenever its answer changes, which is the same invariant without the
    /// per-frame cost of walking the table sixty times a second.
    /// Where a story's clip is in the viewer right now (or was last paused), for a repost to open
    /// its editor at the same second, as the reference app does (`initialVideoPosition`).
    public static func playbackSecond(of storyId: String) -> Double? {
        StoryItemViewStore.pausedSecond(of: storyId)
    }

    public static func central(_ storyId: String) {
        guard !storyId.isEmpty else { return }
        StoryItemViewStore.pauseAllExcept(storyId)
    }

    public static func viewerClosed() {
        StoryItemViewStore.retainDismounted = false
        // ⚠️ AND EXPLICITLY, NOT ONLY THROUGH THE FLAG. The flag's own `didSet` releases on a
        // true→false EDGE, and a viewer closed with the sheet already down never crosses that edge.
        // The store is empty in that case, so this is belt — but a live `AVPlayer` surviving behind
        // a chat list is not a thing to leave to an edge.
        StoryItemViewStore.releaseAll()
        StoryVideoFrames.clearAll()
        // The players are gone: give the audio session back so other apps' audio resumes.
        StoryAudioSession.release()
    }
}

/// ⛔ THE REACTION STICKER'S ANIMATED EMOJI (2026-11-30; moved INSIDE the bubble 2026-12-01, owner:
/// the big copy spilling over the bubble was ugly). The library asks the app for a moving version
/// of the emoji, sized `side` points (the emoji's box), and loops it in the bubble in place of the
/// still one; a tap restarts it. The library has no player for the app's animation files, so the
/// app hands back a ready view. Nil, or a nil answer, means there is none: the still emoji stays.
public enum StoryReactionEffectSeam {
    public static var animated: ((String, CGFloat) -> AnyView?)?
}
