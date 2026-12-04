import SwiftUI
import UIKit

/// ⛔ THE CHANNEL BAR FOR EVERYONE WHO IS NOT AN ADMIN (owner 2026-12-03, from his screenshot of
/// Fariin News): a round glass button on the left (add to Chats, or the chat's choices once it is
/// there), the wide capsule in the centre (Follow, then Mute / Unmute), a round glass Search on the
/// right. Share went to the header's right side (`ThreadView.navigationBar`). Admins keep their
/// composer. The pieces both bars draw (`NewsChannelBar`, `ChannelFollowerBar`, `PublicJoinBar`)
/// live here so the three look the same.
enum ChannelViewerBar {
    /// The round buttons are as tall as the centre capsule (`NewsChannelIsland.height`).
    static let side: CGFloat = 46
    static let spacing: CGFloat = 10

    /// "Add to Chats" (not followed, or News only): our chat bubble with a plus, drawn in the
    /// `ic_chat_outline` style (no system symbols, owner).
    static let addIcon = "ic_chat_add"
    /// In Chats already: the chat's choices (Archive, Move to News, Remove from Chats).
    static let chatIcon = "ic_chat_more"

    /// A round glass button face with one of our template icons.
    @MainActor static func round(asset: String) -> some View {
        Image(asset).renderingMode(.template).resizable().scaledToFit()
            .frame(width: 24, height: 24)
            .modifier(ChannelRoundGlass())
    }

    /// Words said when a private channel's link is not mine to share (the channel page's Share).
    static let privateLink = "This channel is private. Only admins who can invite followers can share its link."

    /// The header's Share: the channel's link in the Share with sheet, the channel page's own words.
    @MainActor static func share(_ conv: Conversation) {
        Task { @MainActor in
            guard let link = await ChannelService.shareLink(conv) else {
                let me = AuthService.shared.uid ?? ""
                ToastNotice.show(conv.adminCan(me, .inviteUsers)
                                 ? "Couldn't get the channel's link. Check your connection and try again."
                                 : privateLink)
                return
            }
            present("Follow \u{201C}\(conv.title)\u{201D} on Fariin: " + link)
        }
    }

    /// The same for a channel seen from outside (its guest page): only a public one has a link.
    @MainActor static func share(guest p: PublicGroupPreview) {
        guard !p.username.isEmpty else { ToastNotice.show(privateLink); return }
        present("Follow \u{201C}\(p.title)\u{201D} on Fariin: https://fariin.com/" + p.username)
    }

    /// Presented from UIKit, so the chat's long SwiftUI body gains no sheet (stack budget).
    @MainActor private static func present(_ text: String) {
        guard let top = WebLink.topViewController() else { return }
        let host = UIHostingController(rootView: SendContactSheet(contactText: text))
        host.modalPresentationStyle = .pageSheet
        // Half height first, like every other Share with sheet (owner 2026-12-04, "opening full").
        // A UIKit presentation ignores the SwiftUI sheet's own presentationDetents.
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.selectedDetentIdentifier = .medium
            sheet.prefersGrabberVisible = false
        }
        top.present(host, animated: true)
    }
}

/// The glass circle under a round button's icon.
struct ChannelRoundGlass: ViewModifier {
    func body(content: Content) -> some View {
        content
            .foregroundStyle(Color.primary)
            .frame(width: ChannelViewerBar.side, height: ChannelViewerBar.side)
            .liquidGlass(Circle(), interactive: true)
            .contentShape(Circle())
    }
}

/// The bar's right button: the chat's own search (`ThreadView.activateSearch`). Nil = posts not
/// readable from here (a locked guest page): drawn faded, as the channel page draws it.
struct ChannelBarSearchButton: View {
    let action: (() -> Void)?

    var body: some View {
        Button { action?() } label: { ChannelViewerBar.round(asset: "ic_search_outline") }
            .buttonStyle(.plain)
            .disabled(action == nil)
            .opacity(action == nil ? 0.45 : 1)
            .accessibilityLabel("Search")
    }
}
