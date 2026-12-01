import SwiftUI
import UIKit

// ⛔ TAP A FARIIN STICKER IN A CHAT — owner 2026-10-17, with the reference app's sheet: the sticker big,
// "<pack> · Fariin", Add to Favorites, View sticker pack.
//
// ⛔ A STICKER SOMEBODY MADE OPENS IT TOO — owner 2026-10-19: its own PNG big, no pack line, no
// pack button, two rows only: Add to / Remove from Favorites, and Edit Sticker (the Create Sticker
// Save page with this picture as the photo, so a new sticker can be made from it).
//
// ⛔ VIDEO AND PUBLIC STICKERS (2026-12-01, vsticker SPEC 7.4): the big sticker plays (a preview
// `VideoStickerView`, which always plays). A public one: Add to Favorites, Send, Report, Hide stickers
// from this maker (the maker is never named). A video one somebody sent: Add to Favorites keeps it as
// a sticker of my own (new key, my upload). My own made one: Share to Popular (never in one tap: an
// alert with the rule line first) or Stop sharing.

/// What a tapped sticker opens: the sticker, and the message it came in (a custom sticker's
/// picture and its Favorites copy both come from the message).
struct StickerSheetItem: Identifiable {
    let sticker: Sticker
    let message: Message
    /// The pack page as its own sheet (owner 2026-11-19: View sticker pack closes this sheet first,
    /// then the pack slides up fresh instead of growing out of it).
    var packOnly = false
    var id: String { message.rowId + (packOnly ? "-pack" : "") }
}

/// The animated sticker as a SwiftUI view (Core Animation underneath; never a SwiftUI repeat).
struct StickerPlayerRep: UIViewRepresentable {
    let sticker: Sticker
    var side: CGFloat
    func makeUIView(context: Context) -> StickerPlayerView { StickerPlayerView() }
    func updateUIView(_ v: StickerPlayerView, context: Context) {
        v.setSticker(url: StickerStore.shared.fileURL(for: sticker), pixelSize: Int(side * 2))
        v.play()
    }
}

/// A video or public sticker, big and playing (2026-12-01). The view loads its own mini and poster.
struct VideoStickerRep: UIViewRepresentable {
    let message: Message
    let cid: String
    func makeUIView(context: Context) -> VideoStickerView { VideoStickerView(role: .preview) }
    func updateUIView(_ v: VideoStickerView, context: Context) {
        v.show(message: message, cid: cid, still: nil)
    }
}

/// One report reason for a public sticker (SPEC 6), with the report contract's category.
private struct StickerReportReason: Identifiable {
    let title: String
    let category: String
    var id: String { category }
}

/// The 8 reasons. "Shows me or someone without permission" is the sticker-only `no_permission`
/// (the server's sticker report branch, B1, must accept it).
private let stickerReportReasons: [StickerReportReason] = [
    StickerReportReason(title: "Sexual content", category: "nudity"),
    StickerReportReason(title: "Child safety", category: "child_safety"),
    StickerReportReason(title: "Violence", category: "violence"),
    StickerReportReason(title: "Hate", category: "hate"),
    StickerReportReason(title: "Bullying", category: "bullying"),
    StickerReportReason(title: "Shows me or someone without permission", category: "no_permission"),
    StickerReportReason(title: "Copyright", category: "ip"),
    StickerReportReason(title: "Spam", category: "spam"),
]

struct StickerInfoSheet: View {
    let sticker: Sticker
    /// The message the sticker came in, and its chat (a custom sticker's picture lives there).
    let message: Message
    let cid: String
    /// Send a sticker from the pack into the chat this sheet was opened from.
    var onSend: (Sticker) -> Void
    /// Opens on the pack grid (the second sheet of View sticker pack).
    var startOnPack = false
    /// View sticker pack: the host closes this sheet and raises the pack as a new one. Nil keeps
    /// the old in-place swap.
    var onViewPack: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var showPack = false
    @State private var favorite = false
    @State private var minePicture: UIImage?    // a custom sticker's PNG, once it is read
    @State private var working = false          // a Favorites change or the Edit read is running
    // 2026-12-01 public / video stickers.
    @State private var askReport = false
    @State private var askHide = false
    @State private var askMadeIt = false
    @State private var askShare = false
    @State private var askStopSharing = false
    @State private var notice: String?          // a short result line (report sent, share refused...)

    private var pack: StickerPack? { StickerStore.shared.packs.first { $0.id == sticker.packId } }
    private var isMine: Bool { sticker.source == .mine }
    /// 2026-12-01: a video sticker (its message carries the MP4).
    private var isVideo: Bool { message.stickerWire?.isVideo == true }
    /// 2026-12-01: a public sticker (pack "pub", id = its sha).
    private var isPublic: Bool { sticker.isPublic }
    /// The big sticker is the preview player (video, or a public one whose poster is on the host).
    private var playsInPreview: Bool { isVideo || isPublic }
    /// The pack line and the pack button: built-in pack stickers only.
    private var showsPackLine: Bool { !isMine && !isPublic }

    /// 2026-12-01: this sticker as one of MY made stickers (in Favorites under its current id), when it
    /// may be shared to Popular at all (origin made or legacy, SPEC 6). nil hides both share rows.
    @MainActor private var myShareable: Sticker? {
        guard isMine, StickerFeatures.publish else { return nil }
        let id = StickerLibrary.shared.currentId(sticker.stickerId)
        guard let mine = StickerStore.shared.favorites.first(where: { $0.source == .mine && $0.stickerId == id }),
              mine.mayPublish else { return nil }
        return mine
    }
    /// Shown as shared now (waiting for the check, live, or under review): offers Stop sharing.
    @MainActor private var isShared: Bool {
        guard let s = myShareable, let st = s.pubState else { return false }
        return st == "pending" || st == "live" || st == "review"
    }
    /// May be offered Share to Popular (never shared, or sharing stopped by me).
    @MainActor private var canShare: Bool {
        guard let s = myShareable else { return false }
        return s.pubState == nil || s.pubState == "unlisted"
    }

    /// Rows on the sticker page, for the sheet's height (each row 54 pt).
    @MainActor private var rowCount: Int {
        var n = 1                                   // Save / Remove from Saved
        if canAddToSet { n += 1 }                   // Add to Set (2026-12-01)
        if showsPackLine, pack != nil { n += 1 }    // View sticker pack
        if isPublic { n += 3 }                      // Send, Report, Hide
        if canShare || isShared { n += 1 }          // Share to Popular / Stop sharing
        return n
    }
    /// 390 for one row and 470 for the pack sticker's two rows plus its pack line, as before.
    @MainActor private var pageHeight: CGFloat {
        let rows = CGFloat(rowCount) * 54
        let packLine: CGFloat = showsPackLine ? 26 : 0
        let noticeLine: CGFloat = notice == nil ? 0 : 44
        return 336 + rows + packLine + noticeLine
    }

    var body: some View {
        Group {
            if showPack || startOnPack, let pack {
                packPage(pack)
            } else {
                stickerPage
            }
        }
        .onAppear {
            favorite = StickerStore.shared.isFavorite(sticker)
        }
        .task {
            // A video sticker's player reads its own poster; only a still made sticker is read here.
            guard isMine, !isVideo, minePicture == nil, let png = await StickerSend.minePNG(message, cid: cid) else { return }
            minePicture = UIImage(data: png)
        }
        .presentationDetents(showPack || startOnPack ? [.large] : [.height(pageHeight)])
        .presentationDragIndicator(.hidden)
        .confirmationDialog("Why are you reporting this sticker?", isPresented: $askReport, titleVisibility: .visible) {
            ForEach(stickerReportReasons) { r in
                Button(r.title) { report(r.category) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Hide stickers from this maker?", isPresented: $askHide) {
            Button("Hide", role: .destructive) { hideMaker() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You won't see their stickers in Popular or search.")
        }
        .alert("Only share stickers you made yourself.", isPresented: $askMadeIt) {
            Button("I made it") { askShare = true }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Share to Popular?", isPresented: $askShare) {
            Button("Share") { share() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Anyone on Fariin can find, save and send it. If you stop sharing, copies already sent stay where they are. Share only stickers you made yourself. No people without their permission, no nudity or violence.")
        }
        .alert("Stop sharing this sticker?", isPresented: $askStopSharing) {
            Button("Stop sharing", role: .destructive) { stopSharing() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It leaves Popular and search. Copies already sent stay where they are.")
        }
    }

    /// The one sticker, big, with its Favorites / View sticker pack rows.
    private var stickerPage: some View {
        VStack(spacing: 0) {
            HStack {
                Spacer()
                CloseXButton(diameter: 44) { dismiss() }
            }
            .padding(.horizontal, 16).padding(.top, 14)

            bigSticker
                .frame(width: 200, height: 200)
                .padding(.top, 4)
            if showsPackLine {
                Text("\(pack?.title ?? "Stickers") · Fariin")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                    .padding(.top, 14)
            }
            if let notice {
                Text(notice)
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24).padding(.top, 12)
            }
            VStack(spacing: 0) {
                // 2026-12-01 sticker sets: Favorites is shown as "Saved"; Add to Set under it.
                assetRow(favorite ? "Remove from Saved" : "Save", favorite ? "ic_star_slash" : "ic_star_outline") {
                    toggleFavorite()
                }
                if canAddToSet {
                    Divider().padding(.leading, 56)
                    assetRow("Add to Set", "ic_list_plus") { addToSet() }
                }
                if isPublic {
                    publicRows
                }
                shareRow
                // A custom sticker has the Favorites row only (owner 2026-10-19: Edit Sticker removed).
                if showsPackLine, pack != nil {
                    Divider().padding(.leading, 56)
                    row("View sticker pack", "square.grid.2x2") {
                        if let onViewPack { onViewPack() } else { withAnimation(.easeInOut(duration: 0.25)) { showPack = true } }
                    }
                }
            }
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            .padding(.horizontal, 16).padding(.top, 18)
            Spacer(minLength: 12)
        }
    }

    /// Send, Report, Hide stickers from this maker (a public sticker, 2026-12-01).
    @ViewBuilder private var publicRows: some View {
        Divider().padding(.leading, 56)
        row("Send", "paperplane") { onSend(sticker); dismiss() }
        Divider().padding(.leading, 56)
        row("Report", "exclamationmark.bubble") { askReport = true }
        Divider().padding(.leading, 56)
        row("Hide stickers from this maker", "eye.slash") { askHide = true }
    }

    /// Share to Popular / Stop sharing on my own made sticker (2026-12-01). Nothing otherwise.
    @ViewBuilder private var shareRow: some View {
        if canShare {
            Divider().padding(.leading, 56)
            row("Share to Popular", "person.2") { askToShare() }
        } else if isShared {
            Divider().padding(.leading, 56)
            row("Stop sharing", "person.2.slash") { askStopSharing = true }
        }
    }

    /// A built-in sticker plays; a custom one is its still PNG, the same picture its chat row draws.
    /// A video or public one (2026-12-01) is the preview player.
    @ViewBuilder private var bigSticker: some View {
        if playsInPreview {
            VideoStickerRep(message: message, cid: cid)
        } else if isMine {
            if let minePicture {
                Image(uiImage: minePicture).resizable().scaledToFit()
            } else {
                ProgressView()
            }
        } else {
            StickerPlayerRep(sticker: sticker, side: 200)
        }
    }

    /// The chat menu's own Save/Remove (a custom sticker is kept as its PNG under its own id), and
    /// the label read back from the store afterwards, so it always says what is really there.
    private func toggleFavorite() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            _ = await StickerSend.toggleFavorite(message, cid: cid)
            favorite = StickerStore.shared.isFavorite(sticker)
            working = false
            // Saved or removed, the sheet's job is done (owner 2026-10-19).
            dismiss()
        }
    }

    // MARK: Public and video stickers (2026-12-01)

    /// One report per reason; the server keeps one per reporter per sticker.
    private func report(_ category: String) {
        let sha = sticker.stickerId
        Task { @MainActor in
            do {
                try await StickerService.report(sha: sha, category: category, note: nil)
                notice = "Thanks for telling us. We'll check this sticker."
            } catch {
                notice = StickerService.words(for: StickerService.reason(of: error))
            }
        }
    }

    /// Hides this maker's public stickers from my Popular and search (the maker stays unnamed).
    private func hideMaker() {
        let sha = sticker.stickerId
        Task { @MainActor in
            do {
                try await StickerService.hideMaker(sha: sha)
                dismiss()
            } catch {
                notice = StickerService.words(for: StickerService.reason(of: error))
            }
        }
    }

    /// A migrated sticker ("legacy": made or kept, the phone cannot tell) asks "I made it" first.
    private func askToShare() {
        Task { @MainActor in
            if myShareable?.originValue == .legacy { askMadeIt = true } else { askShare = true }
        }
    }

    /// Share to Popular, after the alert. The server checks it before anyone else can see it.
    private func share() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            guard let mine = myShareable else { return }
            let lang = Locale.current.language.languageCode?.identifier ?? "en"
            let emojis = mine.emojis ?? [mine.emoji]
            let tags = mine.keywords ?? []
            do {
                try await StickerLibrary.shared.publish(mine, emojis: emojis, tags: tags, caption: "", lang: lang)
                notice = "Your sticker is being checked. It shows in Popular after that."
            } catch {
                notice = StickerService.words(for: StickerService.reason(of: error))
            }
        }
    }

    /// Stop sharing: out of Popular and search at once; it stays in my stickers and in chats.
    private func stopSharing() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            defer { working = false }
            guard let mine = myShareable else { return }
            do {
                try await StickerLibrary.shared.unpublish(mine)
                notice = "Stopped sharing. It's still in your stickers."
            } catch {
                notice = StickerService.words(for: StickerService.reason(of: error))
            }
        }
    }

    /// The sheet goes first, then the Save page comes up with this picture as its photo.
    private func editSticker() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            var image = minePicture
            if image == nil, let png = await StickerSend.minePNG(message, cid: cid) { image = UIImage(data: png) }
            working = false
            guard let image else { return }
            dismiss()
            // After the sheet's own slide, so the page is raised from the chat, not from the sheet.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { StickerCreatorDoor.edit(image: image) }
        }
    }

    // MARK: Add to Set (owner 2026-12-01, vsticker SETS-SPEC 3.1)

    /// The switch is on and this sticker can be named in a set.
    @MainActor private var canAddToSet: Bool {
        AppFeatures.stickerSets && StickerRef.ref(for: sticker) != nil
    }

    /// Somebody's custom sticker is copied first, without going into Saved (`stickerForSet`); then
    /// this sheet goes and the Add to Set sheet comes up from the chat.
    private func addToSet() {
        guard !working else { return }
        working = true
        Task { @MainActor in
            let s = await StickerSend.stickerForSet(message, cid: cid)
            working = false
            guard let s else {
                notice = "Couldn't keep this sticker. Your phone may be low on storage; free some space and try again."
                return
            }
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { AddToSetDoor.present([s]) }
        }
    }

    /// A row with one of our own line icons (the set rows; never the system symbols).
    private func assetRow(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(icon).renderingMode(.template).resizable().scaledToFit()
                    .frame(width: 22, height: 22).frame(width: 24)
                Text(title).font(.system(size: 17))
                Spacer()
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 18).frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func row(_ title: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 16) {
                Image(systemName: icon).font(.system(size: 19)).frame(width: 24)
                Text(title).font(.system(size: 17))
                Spacer()
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 18).frame(height: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // ⛔ THE PACK PAGE — owner 2026-11-20: no flat header or footer strips cutting the grid. Laid out
    // as the reference app's pack sheet: a round glass X on the left, the title centred, a round glass
    // "..." on the right; five stickers a row scrolling UNDER the buttons (a soft edge, no band) and
    // under one floating glass capsule at the foot: "Remove N Stickers" in red, or "Add N Stickers".
    private func packPage(_ pack: StickerPack) -> some View {
        let added = StickerStore.shared.isAdded(pack.id)
        return ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 5), spacing: 4) {
                ForEach(pack.stickers) { s in
                    Button { onSend(s); dismiss() } label: {
                        StickerPlayerRep(sticker: s, side: 72).aspectRatio(1, contentMode: .fit)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Send sticker \(s.emoji)")
                }
            }
            .padding(.horizontal, 10).padding(.top, 4).padding(.bottom, 12)
        }
        .scrollIndicators(.hidden)
        .packSoftEdges()
        .packEdgeBar(.top, fadesBehind: true, packHeader(pack, added: added))
        .packEdgeBar(.bottom, fadesBehind: false, packButton(pack, added: added))
    }

    /// X on the left, the title in the middle (one line), "..." on the right. Nothing under it.
    private func packHeader(_ pack: StickerPack, added: Bool) -> some View {
        ZStack {
            Text(pack.title)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .padding(.horizontal, 64)
            HStack {
                CloseXButton(diameter: 44) { dismiss() }
                Spacer()
                Menu {
                    // Only what a pack can do today: add it, or remove it. (No pack link exists yet.)
                    if added {
                        Button(role: .destructive) { setPack(pack, added: false) } label: {
                            Label("Remove from my stickers", systemImage: "minus.circle")
                        }
                    } else {
                        Button { setPack(pack, added: true) } label: {
                            Label("Add to my stickers", systemImage: "plus.circle")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle(), interactive: true)
                        .contentShape(Circle())
                }
                // Plain, like the X: the menu's own button style draws a fade over the glass.
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .accessibilityLabel("More")
            }
        }
        .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 10)
    }

    /// The floating glass capsule at the foot, 32pt in from each side.
    private func packButton(_ pack: StickerPack, added: Bool) -> some View {
        let n = pack.stickers.count
        let noun = n == 1 ? "Sticker" : "Stickers"
        return Button { setPack(pack, added: !added) } label: {
            Text(added ? "Remove \(n) \(noun)" : "Add \(n) \(noun)")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(added ? Color.red : Color.fariinAction)
                .lineLimit(1)
                .frame(maxWidth: .infinity).frame(height: 50)
                .liquidGlass(Capsule(), interactive: true)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 32).padding(.top, 6).padding(.bottom, 10)
    }

    /// Same add / remove as before (the keyboard's pack sheet does the same): change it, then close.
    private func setPack(_ pack: StickerPack, added: Bool) {
        StickerStore.shared.setAdded(pack.id, added)
        dismiss()
    }
}

private extension View {
    /// A bar the grid scrolls under. iOS 26: a scroll-edge bar, so the system draws its soft blurred
    /// edge behind the buttons. Older iOS: a plain inset, with our own fading material at the top.
    @ViewBuilder
    func packEdgeBar<C: View>(_ edge: VerticalEdge, fadesBehind: Bool, _ bar: C) -> some View {
        if #available(iOS 26.0, *) {
            self.safeAreaBar(edge: edge) { bar }
        } else if fadesBehind {
            self.safeAreaInset(edge: edge, spacing: 0) {
                bar.background(
                    Rectangle().fill(.ultraThinMaterial)
                        .mask(LinearGradient(colors: [.black, .black, .clear],
                                             startPoint: edge == .top ? .top : .bottom,
                                             endPoint: edge == .top ? .bottom : .top))
                        .ignoresSafeArea()
                        .allowsHitTesting(false))
            }
        } else {
            self.safeAreaInset(edge: edge, spacing: 0) { bar }
        }
    }

    /// The soft (blurred, no line) scroll edge on iOS 26; nothing to do below it.
    @ViewBuilder
    func packSoftEdges() -> some View {
        if #available(iOS 26.0, *) {
            self.scrollEdgeEffectStyle(.soft, for: .all)
        } else {
            self
        }
    }
}
