import UIKit
import FirebaseFirestore

// THE ONE DOOR INTO THE ARTICLE READER (SPEC.md 4.2, 11.1).
//
// Every place that opens an article comes through `ArticleOpener.open`: the channel card, a deep
// link, a quote card, the channel's Articles list, the reader's own end card and a link inside an
// article to another article. One door, so the stack limit, the open transition and the view count
// are decided once.
//
// ⛔ THE READER IS A SHEET OVER THE CHAT, PRESENTED EXACTLY AS THE IN-APP BROWSER IS (owner
// 2026-12-02 on build 1297: "X goes to the chat list"; "make it a sheet exactly like when the
// browser is opening, the same size"). It used to be `.fullScreen` with the system zoom from the
// card. A `.fullScreen` presentation takes the presenting screen OUT OF THE WINDOW for as long as
// it is up, and the presenter here is the window's root: the whole tab shell with the chat pushed
// in it. The chat's onDisappear then ran its full leave path (ThreadView: repo.close,
// releaseActiveChat, ...) as if the person had gone back to the list, and X brought him back to
// the chat list instead of the post. A page sheet leaves the chat in the window, untouched: no
// onDisappear, same scroll position, the card still there under the dimmed backdrop. The zoom
// transition always presents full screen, so it went with it: the standard sheet slide. Same
// style and detent as `InAppBrowserViewController` (Services/InAppBrowser.swift: `.pageSheet`,
// detents `[.large()]`, no grabber). Keep it a sheet; never go back to `.fullScreen`.
//
// What only the channel screen can do (its Replies sheet, its report flow, the editor, its Share
// sheet, a quote into another chat) is handed in as `ArticleReaderActions`. The reader closes
// first and then runs the action, because the channel screen presents its sheets from SwiftUI and
// a sheet cannot go up while this controller is on top. A nil action hides its row.

/// What the screen that opened the reader can do for it. All optional: nil hides the row.
struct ArticleReaderActions {
    /// The post's Replies sheet ("Comments (n)").
    var openComments: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil
    /// The post's report flow.
    var report: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil
    /// "Edit article" / "Continue editing" for the author or the channel owner.
    var edit: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil
    /// The channel's own Share sheet for this post. nil = the system share sheet with the post link.
    /// `channel` = the channel as the reader loaded it (nil when not loaded), for a channel this
    /// phone does not follow: its name and photo, and "Forwarded from <channel>".
    var share: (@MainActor (_ cid: String, _ aid: String, _ channel: Conversation?) -> Void)? = nil
    /// "Quote in chat" on selected text: the forward picker, then a quote of the post with `text`.
    var quoteInChat: (@MainActor (_ cid: String, _ aid: String, _ text: String, _ channel: Conversation?) -> Void)? = nil
    /// The channel itself (byline and end card). nil = the channel opens at this post.
    var openChannel: (@MainActor (_ cid: String) -> Void)? = nil

    init(openComments: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil,
         report: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil,
         edit: (@MainActor (_ cid: String, _ aid: String) -> Void)? = nil,
         share: (@MainActor (_ cid: String, _ aid: String, _ channel: Conversation?) -> Void)? = nil,
         quoteInChat: (@MainActor (_ cid: String, _ aid: String, _ text: String, _ channel: Conversation?) -> Void)? = nil,
         openChannel: (@MainActor (_ cid: String) -> Void)? = nil) {
        self.openComments = openComments
        self.report = report
        self.edit = edit
        self.share = share
        self.quoteInChat = quoteInChat
        self.openChannel = openChannel
    }
}

@MainActor enum ArticleOpener {
    /// At most this many readers stacked (a link to another article opens a new one on top).
    static let maxStack = 5

    /// The actions a reader gets when its caller passes none (a deep link, a link inside an
    /// article). The app shell sets this once (I10); nil = no host actions.
    static var hostActions: ((_ cid: String) -> ArticleReaderActions)?

    /// Readers on screen, oldest first.
    private static var stack: [Weak] = []
    private struct Weak { weak var vc: ArticleReaderController? }

    /// Opens the reader for `aid` in channel `cid`.
    /// - sourceView: the card's cover. Unused since the reader became a sheet (kept for callers).
    /// - card: the live card the caller holds (`message.article`). nil = read from the post first.
    /// - post: the card's post as the caller holds it (counts, author, link number). Optional.
    /// - conversation: the channel, when the caller holds it. Otherwise found or read.
    /// - quoted: words quoted from the article (SPEC 11.7): the reader opens at them and lights
    ///   them for 2 s. Not found in the body = the usual open.
    /// - coverRef / coverBlurhash: the cover the card already drew, so the hero has it on its first
    ///   frame (the image cache holds it) instead of a flat colour until the post is read.
    static func open(cid: String, aid: String, from sourceView: UIView?, card: ArticleCard?,
                     post: Message? = nil, conversation: Conversation? = nil,
                     actions: ArticleReaderActions? = nil, quoted: String? = nil,
                     coverRef: String? = nil, coverBlurhash: String? = nil) {
        guard KulanApp.safeSegment(cid), KulanApp.safeSegment(aid) else { return }
        stack.removeAll { $0.vc == nil || $0.vc?.isBeingDismissed == true }
        // The same article already on top: nothing to open, but a quote still lands on its part.
        if let top = stack.last?.vc, top.cid == cid, top.aid == aid {
            if let quoted { top.land(on: quoted) }
            return
        }
        let acts = actions ?? hostActions?(cid) ?? ArticleWiring.defaultReaderActions(cid: cid)
        let conv = conversation ?? knownConversation(cid)
        let vc = ArticleReaderController(cid: cid, aid: aid, card: card, post: post, conversation: conv, actions: acts,
                                         quoted: quoted, coverRef: coverRef, coverBlurhash: coverBlurhash)
        // The in-app browser's presentation, exactly (see the note at the top of this file).
        vc.modalPresentationStyle = .pageSheet
        vc.sheetPresentationController?.detents = [.large()]
        // A view counts once per post; a card that was on screen already counted it.
        if post == nil { ArticleService.noteOpened(cid: cid, aid: aid) }
        DiagLog.add("ARTICLE# open cid=\(cid.suffix(5)) aid=\(aid.suffix(5)) card=\(card != nil) src=\(sourceView != nil) q=\(quoted != nil)")

        // The sixth replaces the top one.
        if stack.count >= maxStack, let top = stack.last?.vc, let under = top.presentingViewController {
            stack.removeLast()
            top.dismiss(animated: false) {
                under.present(vc, animated: true)
                stack.append(Weak(vc: vc))
            }
            return
        }
        guard let host = WebLink.topViewController() else { return }
        host.present(vc, animated: true)
        stack.append(Weak(vc: vc))
    }

    /// Opens the article behind a post id when that post is a live article; false otherwise
    /// (deleted, not an article, not readable). One read of the post.
    static func openIfArticle(cid: String, mid: String) async -> Bool {
        guard KulanApp.safeSegment(cid), KulanApp.safeSegment(mid) else { return false }
        let ref = FirestoreHub.db.collection("conversations").document(cid).collection("messages").document(mid)
        guard let snap = try? await ref.getDocument(), snap.exists, let data = snap.data(),
              data["deleted"] as? Bool != true,
              let raw = data["article"] as? [String: Any], let card = ArticleCard(map: raw) else { return false }
        open(cid: cid, aid: mid, from: nil, card: card)
        return true
    }

    /// Closes every reader, then runs `then` (an action that needs the screen under them).
    static func closeAll(then: (@MainActor () -> Void)? = nil) {
        stack.removeAll { $0.vc == nil }
        guard let bottom = stack.first?.vc, let under = bottom.presentingViewController else {
            stack = []
            then?()
            return
        }
        stack = []
        under.dismiss(animated: true) { then?() }
    }

    /// Called by a reader as it leaves.
    static func readerClosed(_ vc: ArticleReaderController) {
        stack.removeAll { $0.vc == nil || $0.vc === vc }
    }

    /// The channel as this phone already holds it: one I run, then one I follow.
    static func knownConversation(_ cid: String) -> Conversation? {
        ConversationsRepository.shared.conversations.first { $0.id == cid }
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }
    }
}
