import SwiftUI
import UIKit

/// Where a tapped News post opens (newsfeed SPEC 8.7): a channel I follow, run or belong to opens as
/// its chat; any other one opens its guest page. Both jump to the post (`mid`). The page (L3) registers
/// ONE `.navigationDestination(for: NewsRoute.self)` inside its own view type.
enum NewsRoute: Hashable {
    case followed(ChatTarget, mid: String)
    case publicChannel(PublicGroupTarget, mid: String)
}

/// Opening things from a News row (newsfeed SPEC 8.7). Stage 1 fills `route` and `openPost`; the rest
/// stay stubs until stages 2 and 3.
@MainActor enum NewsOpenRouter {
    /// A channel I follow (the listener's entry, or the server's yes just now), run or belong to opens as
    /// its chat, the way a post link or a found message opens it; any other opens its guest page, whose
    /// Follow swaps the chat in (`openInStack`, L3). The tapped row's name and photo go with it as a hint,
    /// so the page draws its header on the first frame.
    static func route(for post: NewsPost) -> NewsRoute {
        let cid = post.channel.cid
        let mid = post.pos.mid
        let me = AuthService.shared.uid ?? ""
        let mine = ConversationsRepository.shared.conversations.first {
            $0.id == cid && ($0.users.contains(me) || $0.isFollower(me))
        } ?? ChannelFollows.shared.conversations.first { $0.id == cid }
        // Added rows carry the channel doc's raw `avatarUrl` in `photoRef` (the same string a
        // Conversation's `avatarUrl` holds, which the chat and guest headers already resolve);
        // `photoUrl` is only a resolved link, filled by surfaces that have one.
        let photo = post.channel.photoRef.flatMap { $0.isEmpty ? nil : $0 } ?? post.channel.photoUrl?.absoluteString
        if let mine {
            return .followed(ChatTarget(id: cid, name: mine.title, photo: mine.avatarUrl ?? photo), mid: mid)
        }
        if ChannelFollows.shared.followsNow(cid) {
            return .followed(ChatTarget(id: cid, name: post.channel.title, photo: photo), mid: mid)
        }
        return .publicChannel(PublicGroupTarget(cid: cid, name: nil, title: post.channel.title, photo: photo,
                                                isChannel: true, verified: post.channel.verified),
                              mid: mid)
    }

    /// Reports `open_post`, closes swipes, sets the jump target and pushes `route(for:)`.
    ///
    /// The jump goes through `AppRouter.pendingMessageId`, read by the chat's ThreadView as it is built
    /// and by `PublicGroupSheet.init` (`focusMid`), so it is set BEFORE the push. One that is never spent
    /// (a refused or private page) is cleared after 10 s, the same clear ChannelService and
    /// PublicGroupSheet use, so it cannot land the next chat on a stranger's post. Back is the stack's own
    /// pop: the list under it is not rebuilt, so it returns where it was.
    static func openPost(_ post: NewsPost, surface: NewsSurface, push: (NewsRoute) -> Void) {
        let dest = route(for: post)
        NewsEvents.shared.report(NewsEvent(cid: post.channel.cid, mid: post.pos.mid, action: .open_post,
                                           surface: surface, recId: post.rec?.recId, rank: post.rec?.rank,
                                           t: Int64(Date().timeIntervalSince1970 * 1000),
                                           rid: UUID().uuidString))
        NewsSwipeController.openController?.close(animated: false)
        let mid = post.pos.mid
        if mid.isEmpty {
            AppRouter.shared.pendingMessageId = nil
        } else {
            AppRouter.shared.pendingMessageId = mid
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                if AppRouter.shared.pendingMessageId == mid { AppRouter.shared.pendingMessageId = nil }
            }
        }
        push(dest)
    }

    static func openMedia(_ post: NewsPost, index: Int, from: UIView) {}

    /// A link in a post (SPEC 8.3, 6.7): web links open in the app's own browser (`WebLink`, the chat's
    /// way); `open_link` (kind `in_app`) is reported when the browser closes, with the time it was up.
    /// Any other scheme does nothing, as in the chat.
    static func openLink(_ url: URL, post: NewsPost, surface: NewsSurface) {
        let scheme = url.scheme?.lowercased()
        guard scheme == "https" || scheme == "http" else { return }
        NewsSwipeController.openController?.close(animated: false)
        let started = Date()
        WebLink.open(url) {
            let ms = max(0, Int((Date().timeIntervalSince(started) * 1000).rounded()))
            Task { @MainActor in
                NewsEvents.shared.report(NewsEvent(cid: post.channel.cid, mid: post.pos.mid, action: .open_link,
                                                   surface: surface, kind: "in_app", recId: post.rec?.recId,
                                                   rank: post.rec?.rank, durationMs: ms,
                                                   t: Int64(Date().timeIntervalSince1970 * 1000),
                                                   rid: UUID().uuidString))
            }
        }
    }
    static func openArticle(_ post: NewsPost) {}
    /// Share (newsfeed SPEC 8.7, stage 3): the app's "Share with" sheet for the post's own link (its
    /// Copy Link and the round system-share button). Nothing for a `noForwarding` channel (the menu
    /// hides Share there too); no system share for `noSaving`. "Sent" lands as a toast on the list.
    static func share(_ post: NewsPost, from: UIView) {
        let cid = post.channel.cid
        let rules = NewsRestrictions.lookup(cid: cid)
        guard !rules.noForwarding, let link = NewsPostShare.link(for: post) else { return }
        guard let presenter = NewsPostShare.presenter(for: from) else { return }
        let toastHost = NewsPostShare.listView(for: from)
        let host = UIHostingController(rootView: AnyView(EmptyView()))
        host.view.backgroundColor = .clear
        host.modalPresentationStyle = .overFullScreen
        weak var weakHost = host
        host.rootView = AnyView(NewsShareSheetHost(
            link: link, cid: cid, allowsSystemShare: !rules.noSaving,
            onSent: { text in
                if let toastHost { NewsUndoToast.show(in: toastHost, text: text) }
            },
            onClose: { weakHost?.dismiss(animated: false) }))
        presenter.present(host, animated: false)
    }
}

/// The post's own link and where to present from (stage 3 Share).
@MainActor enum NewsPostShare {
    /// `fariin.com/<name>/<n>` for a public channel whose @name is known here, else the id form
    /// `fariin.com/c/<cid>/<n>`; `<n>` is the post number (`postSeq`) or, before numbers, its id
    /// (the same shapes as `ChannelPostLink`).
    static func link(for post: NewsPost) -> String? {
        let cid = post.channel.cid
        let ref = post.postSeq > 0 ? String(post.postSeq) : post.pos.mid
        guard KulanApp.safeSegment(ref), KulanApp.safeSegment(cid),
              let r = ref.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        let conv = ConversationsRepository.shared.conversations.first { $0.id == cid }
            ?? ChannelFollows.shared.conversations.first { $0.id == cid }
        if let conv, conv.isPublic, !conv.publicName.isEmpty,
           let n = conv.publicName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) {
            return "\(KulanApp.linkHost)/\(n)/\(r)"
        }
        guard let c = cid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }
        return "\(KulanApp.linkHost)/c/\(c)/\(r)"
    }

    /// The top-most controller over the row's window.
    static func presenter(for view: UIView) -> UIViewController? {
        var top = view.window?.rootViewController ?? AppWindow.rootViewController
        while let p = top?.presentedViewController, !p.isBeingDismissed { top = p }
        return top
    }

    /// The view of the controller that owns the row (the list), so a toast sits above its tab bar
    /// inset; the window as a fallback.
    static func listView(for view: UIView) -> UIView? {
        var r: UIResponder? = view
        while let next = r?.next {
            if let vc = next as? UIViewController { return vc.view }
            r = next
        }
        return view.window
    }
}

/// Presents the app's Share with sheet the SwiftUI way (its detents, search height and `dismiss`
/// are SwiftUI presentation features), from a clear full-screen host that closes with it.
private struct NewsShareSheetHost: View {
    let link: String
    let cid: String
    let allowsSystemShare: Bool
    let onSent: (String) -> Void
    let onClose: () -> Void
    @State private var shown = false

    var body: some View {
        Color.clear
            .ignoresSafeArea()
            .sheet(isPresented: $shown, onDismiss: onClose) {
                SendContactSheet(contactText: link, sourceCid: cid, allowsSystemShare: allowsSystemShare,
                                 onSent: onSent)
            }
            .onAppear { shown = true }
    }
}
