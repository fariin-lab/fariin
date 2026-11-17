import SwiftUI

/// A small person sheet (owner 2026-11-17): tapping someone in a channel's Followers list opened
/// their whole profile page. Now a short sheet that hugs its content: the face (tap to look at the
/// photo full screen), the name, the @username, Message and View Profile. It shows only what the
/// list already had, so a photo hidden by the person's privacy is not shown here either.
struct PersonPeekSheet: View {
    let uid: String
    let name: String
    let photoUrl: String?
    let username: String
    /// View Profile: the full page, pushed by the list that opened this sheet.
    let onViewProfile: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var contentHeight: CGFloat = 320
    @State private var avatarFrame: CGRect = .zero
    @State private var showPhoto = false

    private var hasPhoto: Bool { !(photoUrl ?? "").isEmpty }

    var body: some View {
        VStack(spacing: 14) {
            AvatarView(name: name, photoUrl: photoUrl, size: 104)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { avatarFrame = $0 }
                .contentShape(Circle())
                .onTapGesture {
                    guard hasPhoto else { return }
                    // The viewer flies out of the circle itself, so the cover must not slide up.
                    var t = Transaction(); t.disablesAnimations = true
                    withTransaction(t) { showPhoto = true }
                }
                .accessibilityAddTraits(hasPhoto ? .isButton : [])
                .accessibilityHint(hasPhoto ? "Shows the photo" : "")
                .padding(.top, 28)
            VStack(spacing: 4) {
                Text(name.isEmpty ? "Fariin user" : name)
                    .font(.title3.weight(.semibold))
                    .lineLimit(1)
                if !username.isEmpty {
                    Text("@" + username).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.horizontal, 24)
            VStack(spacing: 10) {
                Button {
                    let me = AuthService.shared.uid ?? ""
                    let cid = ChatService.convId(me, uid)
                    dismiss()
                    Task {
                        await ChatService.openConversation(uid: uid)
                        GroupDirectory.openChat(cid, title: name, photo: photoUrl, push: true)
                    }
                } label: {
                    Text("Message").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glassProminent)
                Button {
                    dismiss()
                    onViewProfile()
                } label: {
                    Text("View Profile").font(.body.weight(.semibold)).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glass)
            }
            .padding(.horizontal, 24)
            .padding(.top, 6)
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
        .fullScreenCover(isPresented: $showPhoto) {
            ProfilePhotoViewer(name: name, photoUrl: photoUrl ?? "", sourceFrame: avatarFrame,
                               landsSquare: true, isPresented: $showPhoto)
                .ignoresSafeArea()
                .presentationBackground(.clear)
        }
    }
}
