import SwiftUI
import FirebaseFunctions

// ⛔ COLLAB POSTS (owner 2026-12-19: "build new feature collaborate post channel ... show only admin
// and also I want to control in admin panel that feature"). One post, two public channels.
//
//   • An admin of a public channel long-presses one of its posts > Add Collaborator > picks another
//     public channel (CollabPickerSheet). Server: functions-groups collabInvite.
//   • That channel's admins get a push and, on opening it, a banner (CollabInviteBanner) with
//     Accept / Decline (collabList, collabRespond). Accept copies the post into their channel.
//   • Both copies name both channels ("Kasim & Tech Daily", MessageRowModelBuilder.collabNames;
//     News: NewsExpandedCell.shownName): the original carries `collab`, the copy `collabOf`
//     (Message.collab / collabOf, written by the server only).
//
// Who sees any of it: the panel's "Collab posts" row (rollout key collabPosts). No rule = only
// the two owners. The server checks the same rule; the app only hides the doors.

enum CollabGate {
    static let owners: Set<String> = [
        "SVf0zxDVZzO8oLbGvM150QWgIWd2",   // @nan
        "a74hUgOoNYOmxMDoNCWI4nO81xH3",   // @kream
    ]
    static var isOn: Bool {
        FeatureRollout.ruleForMe(.collabPosts) ?? owners.contains(AuthService.shared.uid ?? "")
    }

    /// May I offer Add Collaborator on this post of channel `conv`?
    static func canInvite(_ m: Message, in conv: Conversation, me: String) -> Bool {
        guard isOn, conv.isChannel, conv.isPublic, !me.isEmpty else { return false }
        guard conv.admins.contains(me) || conv.createdBy == me else { return false }
        guard m.sendState == nil, !m.deleted, m.collabOf == nil, !m.viewOnce, m.enc == nil, m.thumbEnc == nil else { return false }
        if let c = m.collab, c.pending || c.accepted { return false }
        let type = m.type ?? ""
        return ["", "text", "image", "video", "album", "gif", "file", "audio"].contains(type)
    }
}

/// One invite waiting for a channel I run (collabList).
struct CollabInvite: Identifiable, Equatable {
    let id: String
    let fromCid: String
    let mid: String
    let fromTitle: String
    let fromPhoto: String
    let toTitle: String
    let toPhoto: String
    let preview: String
    let type: String
    let imageUrl: String

    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? String, !id.isEmpty, let from = d["fromCid"] as? String, !from.isEmpty else { return nil }
        self.id = id
        fromCid = from
        mid = d["mid"] as? String ?? ""
        fromTitle = (d["fromTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "A channel"
        fromPhoto = d["fromPhoto"] as? String ?? ""
        toTitle = (d["toTitle"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "your channel"
        toPhoto = d["toPhoto"] as? String ?? ""
        preview = d["preview"] as? String ?? ""
        type = d["type"] as? String ?? ""
        imageUrl = d["imageUrl"] as? String ?? ""
    }
}

enum CollabService {
    private static var fn: Functions { Functions.functions(region: "me-central1") }

    /// The server's own words for a refusal, else a plain line.
    static func words(_ error: Error) -> String {
        let ns = error as NSError
        let code = FunctionsErrorCode(rawValue: ns.code)
        if ns.domain == FunctionsErrorDomain, code != .internal, code != .unavailable, code != .deadlineExceeded,
           !ns.localizedDescription.isEmpty {
            return ns.localizedDescription
        }
        return "Couldn't reach Fariin. Try again."
    }

    static func invite(cid: String, mid: String, toCid: String) async throws {
        _ = try await fn.httpsCallable("collabInvite").call(["cid": cid, "mid": mid, "toCid": toCid])
    }

    static func list(cid: String) async -> [CollabInvite] {
        guard CollabGate.isOn, let r = try? await fn.httpsCallable("collabList").call(["cid": cid]) else { return [] }
        let rows = (r.data as? [String: Any])?["invites"] as? [[String: Any]] ?? []
        return rows.compactMap(CollabInvite.init)
    }

    /// I deleted a collab copy in channel `cid`: the original stops naming it (collabLeave).
    static func leave(cid: String, mid: String) async {
        _ = try? await fn.httpsCallable("collabLeave").call(["cid": cid, "mid": mid])
    }

    /// "accepted", "declined", "expired" (or the state another admin already gave it).
    static func respond(id: String, accept: Bool) async throws -> String {
        let r = try await fn.httpsCallable("collabRespond").call(["id": id, "accept": accept])
        return (r.data as? [String: Any])?["state"] as? String ?? ""
    }
}

// MARK: - Picking the other channel

struct CollabPickerSheet: View {
    let conv: Conversation
    let mid: String
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// The chosen channel, kept whole so a new search does not lose its name and photo.
    @State private var pickedRow: Row?
    private var picked: String? { pickedRow?.id }
    @State private var hits: [PublicGroupHit] = []
    @State private var suggested: [ChannelService.Discovered] = []
    @State private var sending = false
    @State private var error: String?

    private struct Row: Identifiable, Equatable {
        let id: String
        let title: String
        let photo: String?
        let line: String
    }

    private var me: String { AuthService.shared.uid ?? "" }

    /// Public channels I run, other than this one.
    private var mine: [Row] {
        ConversationsRepository.shared.conversations
            .filter { $0.isChannel && $0.isPublic && $0.id != conv.id && ($0.admins.contains(me) || $0.createdBy == me) }
            .map { Row(id: $0.id, title: $0.title.isEmpty ? "Channel" : $0.title, photo: $0.avatarUrl,
                       line: $0.publicName.isEmpty ? "Public channel" : "@\($0.publicName)") }
            .filter(matches)
    }

    private var others: [Row] {
        let mineIds = Set(mine.map(\.id))
        let rows: [Row]
        if query.trimmingCharacters(in: .whitespaces).count >= 3 {
            rows = hits.filter(\.isChannel).map {
                Row(id: $0.cid, title: $0.title, photo: $0.photoUrl, line: "@\($0.handle)")
            }
        } else {
            rows = suggested.map {
                Row(id: $0.cid, title: $0.title, photo: $0.photoUrl,
                    line: $0.handle.isEmpty ? GroupDirectory.followersLine($0.followerCount)
                        : "@\($0.handle) · " + GroupDirectory.followersLine($0.followerCount))
            }
        }
        return rows.filter { $0.id != conv.id && !mineIds.contains($0.id) }
    }

    private func matches(_ r: Row) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "@", with: "")
        return q.isEmpty || r.title.lowercased().contains(q) || r.line.lowercased().contains(q)
    }

    private var pickedTitle: String? { pickedRow?.title }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 10) {
                        HStack(spacing: -12) {
                            AvatarView(name: conv.title, photoUrl: conv.avatarUrl, size: 54)
                            ZStack {
                                Circle().fill(Color(uiColor: .systemBackground)).frame(width: 28, height: 28)
                                Image(systemName: "plus").font(.footnote.weight(.bold)).foregroundStyle(.blue)
                            }
                            .zIndex(1)
                            AvatarView(name: pickedTitle ?? "?", photoUrl: pickedRow?.photo, size: 54)
                                .opacity(picked == nil ? 0.35 : 1)
                        }
                        .avatarSquircle(true)
                        Text("Post together. It shows in both channels with both names once their admin accepts.")
                            .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
                if !mine.isEmpty {
                    Section("Channels you admin") { ForEach(mine) { row($0) } }
                }
                Section(query.count >= 3 ? "Public channels" : "Other public channels") {
                    if others.isEmpty {
                        Text(query.count >= 3 ? "No public channels found." : "Search by name or @link.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(others) { row($0) }
                }
                if let error {
                    Section { Text(error).foregroundStyle(.red).font(.footnote) }
                }
            }
            .searchable(text: $query, prompt: "Search public channels")
            .navigationTitle("Add Collaborator")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button { send() } label: {
                        if sending { ProgressView() } else { Text("Invite").fontWeight(.semibold) }
                    }
                    .disabled(picked == nil || sending)
                }
            }
            .task { suggested = (try? await ChannelService.discover()) ?? [] }
            .task(id: query) {
                let q = query
                guard q.trimmingCharacters(in: .whitespaces).count >= 3 else { hits = []; return }
                try? await Task.sleep(nanoseconds: 300_000_000)
                guard !Task.isCancelled else { return }
                let found = await GroupDirectory.search(q)
                if q == query { hits = found }
            }
        }
    }

    private func row(_ r: Row) -> some View {
        Button { pickedRow = picked == r.id ? nil : r } label: {
            HStack(spacing: 12) {
                AvatarView(name: r.title, photoUrl: r.photo, size: 42).avatarSquircle(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(r.title).font(.body.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Text(r.line).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Image(systemName: picked == r.id ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(picked == r.id ? Color.blue : Color(uiColor: .tertiaryLabel))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked == r.id ? .isSelected : [])
    }

    private func send() {
        guard let to = picked, !sending else { return }
        sending = true
        error = nil
        Task {
            do {
                try await CollabService.invite(cid: conv.id, mid: mid, toCid: to)
                ToastNotice.show("Invite sent to \(pickedTitle ?? "the channel")")
                dismiss()
            } catch {
                self.error = CollabService.words(error)
            }
            sending = false
        }
    }
}

// MARK: - The invite, for the other channel's admins

/// A glass strip at the top of a channel I run while invites wait for it. Tap = the card.
struct CollabInviteBanner: View {
    let cid: String
    @State private var invites: [CollabInvite] = []
    @State private var open: CollabInvite?

    var body: some View {
        // A VStack that is always there (a zero-height spacer inside), so `.task` runs while the
        // list is still empty; on an empty Group it would never start and no invite would show.
        VStack(spacing: 0) {
            Color.clear.frame(height: 0)
            if let first = invites.first {
                Button { open = first } label: {
                    HStack(spacing: 10) {
                        Capsule().fill(Color.blue).frame(width: 3)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(invites.count > 1 ? "\(invites.count) collab invites" : "Collab invite")
                                .font(.footnote.weight(.semibold)).foregroundStyle(.blue)
                            Text("\(first.fromTitle) wants to post with \(first.toTitle)")
                                .font(.subheadline).foregroundStyle(.primary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .glassEffect(.regular.interactive(), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .padding(.horizontal, 12)
                .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .task(id: cid) { await load() }
        .sheet(item: $open) { inv in
            CollabInviteCard(invite: inv) { _ in
                invites.removeAll { $0.id == inv.id }
                open = nil
            }
            .presentationDetents([.large])
        }
    }

    private func load() async {
        let rows = await CollabService.list(cid: cid)
        withAnimation(.snappy) { invites = rows }
    }
}

struct CollabInviteCard: View {
    let invite: CollabInvite
    let done: (String) -> Void
    @State private var busy: Bool? = nil   // the button being answered: true = Accept
    @State private var error: String?
    @State private var picture: UIImage?

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                HStack(spacing: -14) {
                    AvatarView(name: invite.fromTitle, photoUrl: invite.fromPhoto.isEmpty ? nil : invite.fromPhoto, size: 56)
                    AvatarView(name: invite.toTitle, photoUrl: invite.toPhoto.isEmpty ? nil : invite.toPhoto, size: 56)
                }
                .avatarSquircle(true)
                .padding(.top, 24)
                VStack(spacing: 6) {
                    Text("Post together?").font(.title3.weight(.bold))
                    (Text(invite.fromTitle).fontWeight(.semibold) + Text(" invited ") + Text(invite.toTitle).fontWeight(.semibold) + Text(" to share this post."))
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                VStack(alignment: .leading, spacing: 0) {
                    if let picture {
                        Image(uiImage: picture).resizable().scaledToFill()
                            .frame(maxWidth: .infinity).frame(height: 170).clipped()
                    }
                    Text(invite.preview.isEmpty ? "Post" : invite.preview)
                        .font(.subheadline).lineLimit(5)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                VStack(alignment: .leading, spacing: 8) {
                    Label("It shows in both channels with both names", systemImage: "rectangle.on.rectangle")
                    Label("\(invite.toTitle) keeps its own views and reactions", systemImage: "eye")
                    Label("Delete it from \(invite.toTitle) any time", systemImage: "trash")
                }
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                }
                HStack(spacing: 10) {
                    Button { answer(false) } label: {
                        Group { if busy == false { ProgressView() } else { Text("Decline") } }
                            .font(.body.weight(.semibold)).frame(maxWidth: .infinity).frame(height: 30)
                    }
                    .buttonStyle(.glass)
                    Button { answer(true) } label: {
                        Group { if busy == true { ProgressView().tint(.onFariinAction) } else { Text("Accept") } }
                            .font(.body.weight(.semibold)).foregroundStyle(Color.onFariinAction)
                            .frame(maxWidth: .infinity).frame(height: 30)
                    }
                    .buttonStyle(.glassProminent).tint(.fariinAction)
                }
                .disabled(busy != nil)
            }
            .padding(.horizontal, 20).padding(.bottom, 24)
        }
        .task { await loadPicture() }
    }

    private func loadPicture() async {
        let raw = invite.imageUrl
        guard !raw.isEmpty else { return }
        // An "r2:" file through the post (the server signs it for anyone who may see the public
        // channel), an https one as it is.
        let via: (cid: String, mid: String)? = invite.mid.isEmpty ? nil : (cid: invite.fromCid, mid: invite.mid)
        guard let data = try? await MediaSession.fieldData(raw, via: via),
              let img = NewsMediaLoader.downsample(data, px: 1200) else { return }
        picture = img
    }

    private func answer(_ accept: Bool) {
        guard busy == nil else { return }
        busy = accept
        error = nil
        Task {
            do {
                let state = try await CollabService.respond(id: invite.id, accept: accept)
                switch state {
                case "accepted": ToastNotice.show("The post is now in \(invite.toTitle)")
                case "declined": ToastNotice.show("Invite declined")
                case "expired": ToastNotice.show("This invite ran out")
                case "gone": ToastNotice.show("That post is gone")
                default: ToastNotice.show("Another admin already answered")
                }
                done(state)
            } catch {
                self.error = CollabService.words(error)
            }
            busy = nil
        }
    }
}
