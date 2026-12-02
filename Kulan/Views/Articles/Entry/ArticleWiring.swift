import SwiftUI
import UIKit

// THE JOINS BETWEEN THE ARTICLE LANES (integration, 2026-12-01).
//
// The card lane opens the writer through `ArticleEntry.writerDoor` and the reader through
// `ArticleOpener`; the editor lane exposes `ArticleEditor.start` / `openEdit`; the reader takes
// `ArticleReaderActions`. Nobody set the door or the reader's default actions, so the Article tile
// and "Edit article" only ever said "Articles aren't available right now." This file is the one
// place that connects them. A door set by a later caller (`ArticleEntry.writerDoor`,
// `ArticleOpener.hostActions`) still wins; these are the defaults behind them.

@MainActor enum ArticleWiring {

    /// The writer door used when nothing else set one.
    static func defaultWriterDoor() -> (ArticleEntry.WriterRequest) -> Void {
        return { request in openWriter(request) }
    }

    /// The reader's actions when its caller passed none and no host actions are set: Comments (n)
    /// (the post's Replies sheet), Report (the post report sheet), Edit (through the writer door),
    /// and Share and Quote in chat through the article's own sheets (owner 2026-12-01, SPEC 11.7,
    /// `ArticleShare`). The reader already hides Comments when replies are off and Report for the
    /// people who run the channel.
    static func defaultReaderActions(cid: String) -> ArticleReaderActions {
        ArticleReaderActions(
            openComments: { cid, aid in openComments(cid: cid, aid: aid) },
            report: { cid, aid in report(cid: cid, aid: aid) },
            edit: { cid, aid in
                ArticleEntry.openWriter(.init(cid: cid, kind: .edit(aid: aid), source: nil),
                                        say: { ToastNotice.show($0) })
            },
            share: { cid, aid, channel in ArticleShare.share(cid: cid, aid: aid, channel: channel) },
            quoteInChat: { cid, aid, text, channel in
                ArticleShare.quoteInChat(cid: cid, aid: aid, sentence: text, channel: channel)
            })
    }

    /// The post's Replies sheet (SPEC 4.2.6 "Comments (n)"), the same sheet the channel opens. A
    /// quote or the channel name in it opens that post through its link, once the sheet is down.
    private static func openComments(cid: String, aid: String) {
        guard let top = WebLink.topViewController() else { return }
        let conv = ArticleOpener.knownConversation(cid)
        let box = SheetBox()
        let openPost: (String, String) -> Void = { c, m in
            let target = ChannelPostLink.Target(name: nil, cid: c, mid: m)
            let go = { Task { @MainActor in _ = await ChannelPostLink.open(target, push: false) } }
            if let host = box.host { host.dismiss(animated: true) { _ = go() } } else { _ = go() }
        }
        var sheet = PostThreadSheet(cid: cid, mid: aid, post: nil,
                                    repliesOff: conv?.repliesOff == true,
                                    sourceTitle: conv?.title ?? "Channel", sourcePhoto: conv?.avatarUrl,
                                    sourceVerified: conv?.groupVerified == true,
                                    picture: { nil },
                                    onOpen: { item in openPost(item.cid, item.mid) },
                                    quotesOff: conv?.quotesOff == true)
        sheet.onOpenPerson = { _, _ in box.host?.dismiss(animated: true) }
        sheet.onOpenChannel = {
            guard conv?.fariinLocked != true else { return }
            openPost(cid, aid)
        }
        let host = UIHostingController(rootView: sheet)
        box.host = host
        if let s = host.sheetPresentationController {
            s.detents = [.large()]
            s.prefersGrabberVisible = false
        }
        top.present(host, animated: true)
    }

    /// The post's report sheet, kind "post" as on any channel post (SPEC 3.7: the server adds the
    /// article's words and pins the reported version).
    private static func report(cid: String, aid: String) {
        guard let top = WebLink.topViewController() else { return }
        let name = ArticleOpener.knownConversation(cid)?.title ?? ""
        let host = UIHostingController(rootView: ReportSheet(target: ReportTarget(kind: .post, cid: cid, mid: aid,
                                                                                  aid: aid, name: name)))
        top.present(host, animated: true)
    }

    private final class SheetBox { weak var host: UIViewController? }

    /// The channel's tint, the same one the reader uses, so the editor's links, bullets and the
    /// Publish button match the article as it will be read.
    static func accent(for conv: Conversation) -> UIColor? {
        guard let c = AvatarPalette.gradient(for: conv.title).first else { return nil }
        return UIColor(c)
    }

    private static func openWriter(_ request: ArticleEntry.WriterRequest) {
        guard let me = AuthService.shared.uid, !me.isEmpty else { return }
        let cid = request.cid
        // The writer is a channel admin, so the channel is among the conversations this phone holds.
        guard let conv = ArticleOpener.knownConversation(cid) else {
            ToastNotice.show(ArticleReason.off.text())
            return
        }
        guard ArticleFeature.canWrite(conv, me: me) else {
            ToastNotice.show(ArticleReason.off.text())
            return
        }
        let tint = accent(for: conv)
        // "See their version" after someone else's update: the reader on the live article.
        let openLive: (String) -> Void = { aid in
            Task { @MainActor in ArticleOpener.open(cid: cid, aid: aid, from: nil, card: nil) }
        }
        switch request.kind {
        case .start:
            ArticleEditor.start(conv: conv, me: me, accent: tint, onPublished: nil, onOpenLive: openLive)
        case .edit(let aid):
            ArticleEditor.openEdit(conv: conv, me: me, aid: aid, accent: tint, onPublished: nil, onOpenLive: openLive)
        }
    }
}
