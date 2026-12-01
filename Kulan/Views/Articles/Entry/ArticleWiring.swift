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

    /// The reader's actions when its caller passed none and no host actions are set. Only what
    /// needs no channel screen: Edit (through the writer door), and Share and Quote in chat
    /// through the article's own sheets (owner 2026-12-01, SPEC 11.7, `ArticleShare`). Comments
    /// and report need the channel's own sheets, so their rows stay hidden (nil) until the thread
    /// passes them.
    static func defaultReaderActions(cid: String) -> ArticleReaderActions {
        ArticleReaderActions(
            edit: { cid, aid in
                ArticleEntry.openWriter(.init(cid: cid, kind: .edit(aid: aid), source: nil),
                                        say: { ToastNotice.show($0) })
            },
            share: { cid, aid in ArticleShare.share(cid: cid, aid: aid) },
            quoteInChat: { cid, aid, text in ArticleShare.quoteInChat(cid: cid, aid: aid, sentence: text) })
    }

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
