import SwiftUI
import UIKit

// ===== Sharing an article from the reader (owner 2026-12-01, SPEC 11.7, mockup steps 9-17) =====
//
// "Quote in chat" on selected words opens "Send quote to": the quote as it will look, the chats
// with checkmarks, my own words, a blue send. Each chat gets a quote of the article's post with
// the sentence first in my words (`ArticleQuotes.quoteText`), drawn as the white quote box.
//
// "Share" opens "Share article" with a switch: "To a chat" (the same list; each chat gets the post
// link with its quote, marked forwarded, so it draws the full card under "Forwarded from
// <channel>", as Forward does) or "Post in my channel" (only channels I can post in; Next opens
// that channel's composer with the article attached as a quote, ✕ removes it, words and photos
// optional, the existing channel quote path).
//
// Nothing new is stored: the quote, the link and the words are what a quote or a pasted link
// already sends.

@MainActor enum ArticleShare {

    /// "Quote in chat" from the reader's text menu.
    static func quoteInChat(cid: String, aid: String, sentence: String) {
        let s = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return }
        present(cid: cid, aid: aid, sentence: String(s.prefix(600)))
    }

    /// "Share" from the reader.
    static func share(cid: String, aid: String) {
        present(cid: cid, aid: aid, sentence: nil)
    }

    private static func present(cid: String, aid: String, sentence: String?) {
        // Protect Content (SPEC 4.4.2): nothing leaves a channel that turned sharing off.
        if ChatRestrictions.isOn(.noForwarding, cid: cid) {
            ToastNotice.show("This channel doesn't allow sharing")
            return
        }
        guard let top = WebLink.topViewController() else { return }
        let box = HostBox()
        let sheet = ArticleSendSheet(cid: cid, aid: aid, sentence: sentence,
                                     close: { box.host?.dismiss(animated: true) })
        let host = UIHostingController(rootView: sheet)
        box.host = host
        if let s = host.sheetPresentationController {
            s.detents = [.large()]
            s.prefersGrabberVisible = true
        }
        top.present(host, animated: true)
    }

    private final class HostBox { weak var host: UIViewController? }

    // MARK: Sending

    /// A quote of article `aid` in channel `cid`, made by the server; nil when it cannot be made.
    static func makeQuote(cid: String, aid: String) async -> String? {
        let token = QuoteStore.shared.start(cid: cid, mid: aid) { nil }
        return (try? await QuoteStore.shared.made(token))?.qid
    }

    /// The quoted sentence and my words to each chat.
    static func sendSentence(_ sentence: String, words: String, cid: String, aid: String, to targets: [String]) {
        let text = ArticleQuotes.quoteText(sentence: sentence, words: words)
        Task { @MainActor in
            var failed = false
            for target in targets {
                let qid = await makeQuote(cid: cid, aid: aid)
                // No quote (Quotes off there, no network): the words with the post link, which a new
                // app still opens on the article.
                let body = qid == nil ? text + "\n\n" + ChatService.articleLink(cid: cid, aid: aid) : text
                do { try await ChatService.sendText(cid: target, text: body, quote: qid) } catch { failed = true }
            }
            ToastNotice.show(failed ? "Couldn't send to some chats. Try again." : "Sent")
        }
    }

    /// The article to each chat as a forward (F1), then my words as their own message.
    static func sendArticle(words: String, cid: String, aid: String, to targets: [String]) {
        let me = AuthService.shared.uid ?? ""
        let source: ForwardSource? = ArticleOpener.knownConversation(cid).flatMap { conv in
            ForwardSource(cid: conv.id, mid: aid, title: conv.displayName(me), photo: conv.displayPhoto(me),
                          isPublic: conv.isPublic, isChannel: conv.isChannel)
        }
        let note = words.trimmingCharacters(in: .whitespacesAndNewlines)
        let link = ChatService.articleLink(cid: cid, aid: aid)
        Task { @MainActor in
            var failed = false
            var reached: [String] = []
            for target in targets {
                let qid = await makeQuote(cid: cid, aid: aid)
                do {
                    try await ChatService.$forwardSourceNow.withValue(source) {
                        try await ChatService.sendText(cid: target, text: link, forwarded: target != cid, quote: qid)
                    }
                    reached.append(target)
                    if !note.isEmpty { try await ChatService.sendText(cid: target, text: note) }
                } catch { failed = true }
            }
            if !reached.isEmpty { PostStats.noteShare(cid: cid, mid: aid, to: reached) }
            ToastNotice.show(failed ? "Couldn't send to some chats. Try again." : "Sent")
        }
    }

    /// "Post in my channel": that channel's composer opens with the article attached as a quote
    /// (the same hand-off a channel post's Quote uses).
    static func postInChannel(_ dest: Conversation, cid: String, aid: String, entry: ArticleSourceCards.Entry?,
                              channel: Conversation?) {
        let me = AuthService.shared.uid ?? ""
        var card = QuoteCard(state: .ok)
        card.cid = cid
        card.mid = aid
        card.title = channel?.title ?? "Channel"
        card.photoUrl = channel?.avatarUrl ?? ""
        card.verified = channel?.groupVerified == true
        if let e = entry {
            card.text = ArticleCodec.fallbackText(title: e.card.title, sum: e.card.sum, cid: cid, aid: aid).text
            card.kind = e.imageUrl == nil ? "text" : "photo"
            card.image = e.imageUrl ?? ""
        }
        let token = QuoteStore.shared.start(cid: cid, mid: aid, local: card) { nil }
        let r = AppRouter.shared
        r.pendingQuote = (dest.id, token, card, nil)
        r.pendingChatName = dest.displayName(me)
        r.pendingChatPhoto = dest.displayPhoto(me)
        r.pendingChatPush = true
        r.pendingChatId = dest.id
    }

    // MARK: Who

    /// Chats I can send to, newest first (the forward picker's rules).
    static func chats(channelsOnly: Bool) -> [Conversation] {
        let me = AuthService.shared.uid ?? ""
        return ConversationsRepository.shared.conversations
            .filter { ((Flags.groupsEnabled && $0.isGroup) || !$0.otherUid(me).isEmpty) && (Flags.groupsEnabled || !$0.isGroup) }
            .filter { !$0.isBlockedByMe(me) && !DemoMode.isDemoConversation($0.id) }
            .filter { $0.canPostHere(me) }
            .filter { MessageRequests.stance($0, myUid: me) != .incoming }
            .filter { !channelsOnly || $0.isChannel }
            .sorted { $0.displayUpdatedAt(me) > $1.displayUpdatedAt(me) }
    }
}

// MARK: - The sheet

private struct ArticleSendSheet: View {
    let cid: String
    let aid: String
    /// The quoted words; nil = sharing the article itself.
    let sentence: String?
    let close: () -> Void

    @State private var entry: ArticleSourceCards.Entry?
    @State private var toChannel = false
    @State private var picked = Set<String>()
    @State private var words = ""
    @State private var query = ""

    private var me: String { AuthService.shared.uid ?? "" }
    private var channel: Conversation? { ArticleOpener.knownConversation(cid) }
    private var channelName: String { channel?.title ?? "Channel" }

    private var list: [Conversation] {
        let all = ArticleShare.chats(channelsOnly: toChannel)
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return q.isEmpty ? all : all.filter { $0.displayName(me).lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if sentence == nil { modeSwitch }
                    preview
                    chatList
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
            footer
        }
        .task { entry = await ArticleSourceCards.shared.load(cid: cid, mid: aid) }
    }

    private var header: some View {
        Text(sentence == nil ? "Share article" : "Send quote to")
            .font(.system(size: 17, weight: .semibold))
            .frame(maxWidth: .infinity)
            .padding(.top, 18)
            .padding(.bottom, 10)
    }

    private var modeSwitch: some View {
        Picker("", selection: $toChannel) {
            Text("To a chat").tag(false)
            Text("Post in my channel").tag(true)
        }
        .pickerStyle(.segmented)
        .onChange(of: toChannel) { _, _ in picked.removeAll() }
    }

    @ViewBuilder private var preview: some View {
        if let s = sentence {
            ArticleQuotePreview(sentence: s, title: entry?.card.title ?? "", channel: channelName,
                                tint: tint)
        } else {
            ArticleShareCardPreview(title: entry?.card.title ?? "", channel: channelName, tint: tint)
        }
    }

    private var tint: Color {
        if let hex = entry?.card.coverTint, let c = ArticleColor.hex(hex) { return Color(c) }
        return Color(ArticleCardLook.channelAccent(seed: channelName))
    }

    private var chatList: some View {
        LazyVStack(spacing: 0) {
            ForEach(list, id: \.id) { conv in
                ArticleChatRow(conv: conv, me: me, on: picked.contains(conv.id)) { toggle(conv.id) }
            }
            if list.isEmpty {
                Text(toChannel ? "You have no channel to post in." : "No chats yet.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            }
        }
    }

    private func toggle(_ id: String) {
        if toChannel {
            picked = picked.contains(id) ? [] : [id]   // one channel
        } else if picked.contains(id) {
            picked.remove(id)
        } else {
            picked.insert(id)
        }
    }

    @ViewBuilder private var footer: some View {
        if toChannel {
            Button(action: next) {
                Text("Next")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Capsule().fill(picked.isEmpty ? Color.gray.opacity(0.4) : Color(ArticleColor.fariinAccent)))
            }
            .disabled(picked.isEmpty)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        } else {
            HStack(spacing: 8) {
                TextField("Add a message", text: $words)
                    .font(.system(size: 16))
                    .padding(.horizontal, 16)
                    .frame(height: 44)
                    .background(Capsule().fill(Color(UIColor.secondarySystemFill)))
                Button(action: send) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(picked.isEmpty ? Color.gray.opacity(0.4) : Color(ArticleColor.fariinAccent)))
                }
                .disabled(picked.isEmpty)
                .accessibilityLabel("Send")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    private func send() {
        let targets = list.map(\.id).filter { picked.contains($0) }
        guard !targets.isEmpty else { return }
        if let s = sentence {
            ArticleShare.sendSentence(s, words: words, cid: cid, aid: aid, to: targets)
        } else {
            ArticleShare.sendArticle(words: words, cid: cid, aid: aid, to: targets)
        }
        close()
    }

    private func next() {
        guard let id = picked.first, let dest = list.first(where: { $0.id == id }) else { return }
        let e = entry, src = channel, c = cid, a = aid
        close()
        // After the sheet is gone, so the chat opens on the screen under it.
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            ArticleShare.postInChannel(dest, cid: c, aid: a, entry: e, channel: src)
        }
    }
}

/// One chat in the list, with its checkmark.
private struct ArticleChatRow: View {
    let conv: Conversation
    let me: String
    let on: Bool
    let tap: () -> Void

    var body: some View {
        Button(action: tap) {
            HStack(spacing: 12) {
                AvatarView(name: conv.displayName(me), photoUrl: conv.displayPhoto(me), size: 42)
                    .avatarSquircle(conv.isChannel)
                Text(conv.displayName(me))
                    .font(.system(size: 16))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                check
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var check: some View {
        ZStack {
            Circle().strokeBorder(Color.secondary.opacity(0.4), lineWidth: 1.5)
                .opacity(on ? 0 : 1)
            Circle().fill(Color(ArticleColor.fariinAccent)).opacity(on ? 1 : 0)
            Image(systemName: "checkmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.white)
                .opacity(on ? 1 : 0)
        }
        .frame(width: 24, height: 24)
    }
}

/// The quote as it will look in the chat: the white box (4 pt bar in the cover colour, the
/// sentence in semibold, the title and the channel under it).
private struct ArticleQuotePreview: View {
    let sentence: String
    let title: String
    let channel: String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 4)
                Text(sentence)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color(white: 0.07))
                    .lineLimit(8)
            }
            .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 7, style: .continuous).fill(tint).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Color(white: 0.07)).lineLimit(1)
                    Text("\(channel) \u{00B7} tap to open").font(.system(size: 12)).foregroundStyle(Color(white: 0.45)).lineLimit(1)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.white))
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(UIColor.secondarySystemBackground)))
    }
}

/// The article as it will be attached: the cover-colour card, "<CHANNEL> · ARTICLE", the title,
/// a white "Open article".
private struct ArticleShareCardPreview: View {
    let title: String
    let channel: String
    let tint: Color

    var body: some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.18))
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text("\(channel.uppercased()) \u{00B7} ARTICLE")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
                Text(title)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("Open article")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 12)
                    .frame(height: 26)
                    .background(Capsule().fill(Color.white))
                    .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(tint))
    }
}
