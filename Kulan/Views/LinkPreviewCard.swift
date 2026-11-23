import SwiftUI

// The link-preview card inside a text bubble (the the big messengers look the user asked for, reference
// screenshots 2026-07-29): big image on top, then title / description / domain, tappable to open.
// Renders ONLY what travelled inside the message (Message.LinkPreviewData) — the sender fetched and
// sealed it; this view never contacts the site. A pending (just-sent) bubble carries the plaintext
// draft with an UNencrypted local image key, so the card is identical before and after the server echo.
struct LinkPreviewCard: View {
    let preview: Message.LinkPreviewData
    let cid: String
    let isMe: Bool
    let dark: Bool

    /// 2026-09-24 fix-all #207: Send Message said nothing when it could not open the chat (offline,
    /// or the lookup failed). While it works the button shows a spinner; a failure replaces its
    /// label for a moment with the reason, in the same 40pt slot so the bubble never changes height.
    @State private var opening = false
    @State private var openFailure: String?
    /// The profile card's photo as THIS viewer may see it (audit L-80, 2026-11-23, shared with
    /// Android): read from the person's own record, through the same check every profile page uses,
    /// never from the card. nil = the letter.
    @State private var personPhoto: String?

    /// The explicit init the private `@State` above needs: a struct with any private stored
    /// property gets a PRIVATE memberwise init, and ThreadView builds this card from another file.
    init(preview: Message.LinkPreviewData, cid: String, isMe: Bool, dark: Bool) {
        self.preview = preview
        self.cid = cid
        self.isMe = isMe
        self.dark = dark
    }

    private var fg: Color { isMe ? Theme.onAccent(dark) : (dark ? .white : .black) }

    /// The handle this card is about, when it is one of our own profile links. Read from the URL
    /// rather than stored, so every message ever sent — including ones from before profile cards
    /// existed — answers the same way with no migration.
    private var profileHandle: String? {
        URL(string: preview.url).flatMap { LinkPreviewService.profileHandle(in: $0) }
    }

    /// The account could not be resolved when this was sent: a deleted account, a released name, or
    /// a typed handle that never existed. The card says so instead of leaving a link that looks live.
    private var profileUnavailable: Bool { preview.desc.isEmpty && preview.title == "Unavailable" }

    @ViewBuilder
    var body: some View {
        if let handle = profileHandle {
            profileCard(handle)
        } else if let code = URL(string: preview.url).flatMap({ LinkPreviewService.groupCode(in: $0) }) {
            groupCard(code)
        } else if let link = URL(string: preview.url).flatMap({ LinkPreviewService.storyLink(in: $0) }) {
            storyCard(id: link.id, handle: link.handle)
        } else {
            articleCard
        }
    }

    // MARK: - A person

    /// ⛔ A PROFILE IS NOT AN ARTICLE. The article layout leads with a 170pt hero image, which for a
    /// person means their face cropped into a letterbox above a headline. A profile card is the
    /// shape the rest of the app already uses for people: round photo, name, @handle — and, because
    /// the whole point of sending somebody's link is that the person receiving it can reach them, a
    /// button that opens the chat.
    @ViewBuilder private func profileCard(_ handle: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Group {
                    if profileUnavailable {
                        Image(systemName: "person.fill.questionmark")
                            .font(.system(size: 20))
                            .foregroundStyle(fg.opacity(0.55))
                            .frame(width: 44, height: 44)
                            .background(fg.opacity(0.10), in: Circle())
                    } else {
                        // ⛔ NEVER THE CARD'S OWN IMAGE (L-80): the sender cannot know who the person
                        // hid their photo from, so a photo sealed into the card could reach them. Old
                        // cards that carry one are drawn the same way, from this phone's own read.
                        AvatarView(name: preview.title, photoUrl: personPhoto, size: 44)
                    }
                }
                .task(id: handle) {
                    guard !profileUnavailable,
                          let u = await ChatService.findByHandle(handle, allowSelf: true) else { return }
                    ProfilePhotoIndex.record(uid: u.id, photo: u.photoUrl, poster: u.posterUrl,
                                             thumb: u.photoThumb, privacy: u.privacy)
                    personPhoto = ProfilePhotoIndex.header(uid: u.id, fallbackPhoto: nil, fallbackPoster: nil,
                                                           iAmContact: PrivacyPrefs.isContact(u.id)).photoUrl
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(profileUnavailable ? "Unavailable" : preview.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(fg).lineLimit(1)
                    Text(profileUnavailable ? "This account is no longer available"
                                            : (preview.desc.isEmpty ? "@\(handle)" : preview.desc))
                        .font(.system(size: 13))
                        .foregroundStyle(fg.opacity(0.75)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, profileUnavailable ? 10 : 8)

            if !profileUnavailable {
                Divider().overlay(fg.opacity(0.12))
                Button { openChat(with: handle) } label: {
                    // 2026-09-24 fix-all #207: progress and failure in the button's own slot.
                    Group {
                        if opening {
                            ProgressView().tint(fg)
                        } else {
                            Text(openFailure ?? "Send Message")
                                .font(.system(size: 14, weight: openFailure == nil ? .semibold : .regular))
                                .foregroundStyle(openFailure == nil ? fg : fg.opacity(0.75))
                                .lineLimit(1).minimumScaleFactor(0.8)
                        }
                    }
                    .frame(maxWidth: .infinity).frame(height: 40)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(opening)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fg.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - A group

    /// owner 2026-10-18: the SwiftUI copy of the list's group card (`MessageRowLayout`, `.group`):
    /// photo, name, "N members", View Group or Open Group. Tapping opens `GroupLinkDoor`.
    @ViewBuilder private func groupCard(_ code: String) -> some View {
        let live = GroupLinkDoor.lastFound(code)
        let fromServer = preview.desc.range(of: #"^[0-9.,KM]+ (members?|followers?)$"#, options: .regularExpression) != nil
        let name = live?.title ?? (fromServer ? preview.title : "Group invite")
        let line = live?.membersLine ?? (fromServer ? preview.desc : "Fariin group")
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                // A channel's card wears the channel's squircle (owner 2026-10-29).
                let channel = live?.isChannel ?? GroupDirectory.isChannelLine(line)
                Group {
                    if let p = live?.photoUrl {
                        AvatarView(name: name, photoUrl: p, size: 44)
                    } else if fromServer, let img = preview.imageUrl, let enc = preview.imageEnc {
                        SecureImageView(imageUrl: img, enc: enc, cid: cid, smallSync: true)
                            .frame(width: 44, height: 44)
                            .clipShape(channel ? AnyShape(SquircleShape()) : AnyShape(Circle()))
                    } else if channel {
                        AvatarView(name: name, photoUrl: nil, size: 44)   // the squircle's megaphone
                    } else {
                        // A group with no photo: the group glyph, not a person (2026-11-06).
                        ZStack {
                            AvatarPalette.placeholderFill
                            Image(systemName: "person.2.fill").font(.system(size: 44 * 0.35, weight: .medium))
                                .foregroundStyle(.white)
                        }
                        .frame(width: 44, height: 44).clipShape(Circle())
                    }
                }
                .avatarSquircle(channel)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name).font(.system(size: 15, weight: .semibold)).foregroundStyle(fg).lineLimit(1)
                    Text(line).font(.system(size: 13)).foregroundStyle(fg.opacity(0.75)).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10).padding(.top, 10).padding(.bottom, 8)
            Divider().overlay(fg.opacity(0.12))
            Text((live?.isChannel ?? GroupDirectory.isChannelLine(line)) ? (GroupLinkDoor.isMember(code) ? "Open Channel" : "View Channel")
                 : (GroupLinkDoor.isMember(code) ? "Open Group" : "View Group"))
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(fg)
                .frame(maxWidth: .infinity).frame(height: 40)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fg.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture { GroupLinkDoor.open(code, push: true) }
        .onAppear { GroupLinkDoor.prewarm(code) }
    }

    // MARK: - A story

    /// The UIKit list's story card (`MessageRowLayout.linkPreview`, `.story`) for this path: name,
    /// picture, caption, View Story. The whole card opens it, as the button does.
    @ViewBuilder private func storyCard(id: String, handle: String?) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(preview.title.isEmpty ? "Story" : preview.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(fg).lineLimit(1)
                if let img = preview.imageUrl {
                    Group {
                        if let enc = preview.imageEnc {
                            SecureImageView(imageUrl: img, enc: enc, cid: cid, smallSync: true)
                        } else if let ui = DiskImageCache.shared.smallImageSync(img) {
                            Image(uiImage: ui).resizable().scaledToFill()
                        } else {
                            Rectangle().fill(fg.opacity(0.10))
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .aspectRatio(1 / 1.2, contentMode: .fit)
                    .frame(maxHeight: 300)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                if !preview.desc.isEmpty {
                    Text(preview.desc)
                        .font(.system(size: 13))
                        .foregroundStyle(fg.opacity(0.75))
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Divider().overlay(fg.opacity(0.12))
            Text(openFailure ?? "View Story")
                .font(.system(size: 14, weight: openFailure == nil ? .semibold : .regular))
                .foregroundStyle(openFailure == nil ? fg : fg.opacity(0.75))
                .lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity).frame(height: 40)
        }
        // Same size as the list's own story card (`MessageRowLayout`, 240 wide): not the bubble cap.
        .frame(maxWidth: 240, alignment: .leading)
        .background(fg.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            Task { @MainActor in
                if !(await StoryDoor.openLink(storyId: id, handle: handle)) {
                    showOpenFailure("Story unavailable")
                }
            }
        }
    }

    private func cardImage(_ key: String) -> UIImage? {
        DiskImageCache.shared.smallImageSync(key)
    }

    /// The same two steps the deep link takes, so a tap here and a tap on the link itself land in
    /// exactly one place. `AppRouter.pendingChatId` is what the shell watches.
    private func openChat(with handle: String) {
        // 2026-09-24 fix-all #207: offline is said at once rather than after a lookup that cannot
        // answer; any other failure says the existing "Couldn't connect". Existing wording both.
        guard NetworkState.shared.isOnline else { showOpenFailure("No internet connection. Try again."); return }
        opening = true
        openFailure = nil
        Task {
            let opened = await ProfileCardDoor.open(handle, push: false)
            await MainActor.run {
                opening = false
                if !opened {
                    showOpenFailure(NetworkState.shared.isOnline ? "Couldn't connect. Check your connection and try again."
                                                                 : "No internet connection. Try again.")
                }
            }
        }
    }

    /// 2026-09-24 fix-all #207: the reason sits in the button for three seconds, then the label returns.
    private func showOpenFailure(_ text: String) {
        openFailure = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if openFailure == text { openFailure = nil }
        }
    }

    // MARK: - A page

    private var articleCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let img = preview.imageUrl {
                Group {
                    if let enc = preview.imageEnc {
                        SecureImageView(imageUrl: img, enc: enc, cid: cid, smallSync: true)
                    } else if let ui = DiskImageCache.shared.smallImageSync(img) {
                        // The pending bubble's draft image (cached locally under a draft key).
                        Image(uiImage: ui).resizable().scaledToFill()
                    } else {
                        Rectangle().fill(fg.opacity(0.10))
                    }
                }
                // Taller hero image — the reference card leads with a big photo, and 140 read as a
                // thin strip next to it (user side-by-side comparison).
                .frame(maxWidth: .infinity)
                .frame(height: 170)
                .clipped()
            }
            VStack(alignment: .leading, spacing: 2) {
                if !preview.title.isEmpty {
                    Text(preview.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fg)
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                if !preview.desc.isEmpty {
                    Text(preview.desc)
                        .font(.system(size: 12))
                        .foregroundStyle(fg.opacity(0.75))
                        .lineLimit(2).multilineTextAlignment(.leading)
                }
                Text(preview.host)
                    .font(.system(size: 11))
                    .foregroundStyle(fg.opacity(0.55))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(fg.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onTapGesture {
            // In-app Safari sheet, not a trip out to Safari — see WebLink.
            if let u = URL(string: preview.url) { WebLink.open(u) }
        }
    }
}
