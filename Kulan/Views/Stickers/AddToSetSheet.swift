import SwiftUI
import UIKit

// ⛔ owner 2026-12-01: "when long press sticker show new feature add to set; when create, that sticker
// set becomes a tab" (two screenshots of the reference app, behaviour only). vsticker SETS-SPEC 3.2.
//
// The Add to Set sheet: the sticker at the top left, "Add to Set" in the middle, a round glass X.
// Saved first (a lock: only you see it), then my sets in tab order, each with Add / Added (Full at
// 120). Every tap is saved at once and the sheet stays open, so one sticker can go into several sets.
// "New Sticker Set" at the foot asks a name, makes the set with the sticker in it, closes the sheet
// and the panel shows the new tab after Saved with its entrance. Several stickers at once (Edit in
// the panel): Add adds them all ("Add 3").
//
// NEVER LOSE A STICKER: taking a made sticker out of Saved when no set holds it would delete it, so
// that one asks first (the red Delete card). Taking one out of a set never deletes it (StickerSets
// moves it to Saved: "Kept in Saved").

@MainActor enum AddToSetDoor {
    private final class Box { weak var vc: UIViewController? }

    /// `flash`: the panel's own short line, shown once the sheet has gone (the panel is behind it).
    static func present(_ stickers: [Sticker], flash: @escaping (String) -> Void = { _ in }) {
        let list = stickers.filter { StickerRef.ref(for: $0) != nil }
        guard !list.isEmpty, AppFeatures.stickerSets, let top = WebLink.topViewController() else { return }
        StickerSets.shared.refreshIfStale()
        let box = Box()
        let sheet = AddToSetSheet(stickers: list, onClose: { text in
            guard let vc = box.vc else { if let text { flash(text) }; return }
            vc.dismiss(animated: true) {
                // The panel comes back with the keys after the sheet; the line waits for it.
                if let text { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { flash(text) } }
            }
        })
        let host = UIHostingController(rootView: sheet)
        box.vc = host
        host.modalPresentationStyle = .pageSheet
        if let sp = host.sheetPresentationController {
            sp.detents = [.medium(), .large()]
            sp.prefersGrabberVisible = true
            sp.prefersEdgeAttachedInCompactHeight = true
            // No fixed radius (owner 2026-12-19): the system sheet follows the screen corners.
        }
        top.present(host, animated: true)
    }
}

struct AddToSetSheet: View {
    let stickers: [Sticker]
    /// Close the sheet; the text is the panel's line afterwards ("Added to <name>").
    let onClose: (String?) -> Void

    @State private var toast: String?
    @State private var toastGen = 0

    private var sets: StickerSets { StickerSets.shared }
    private var store: StickerStore { StickerStore.shared }
    private var refs: [String] { stickers.compactMap { StickerRef.ref(for: $0) } }
    private var many: Int { stickers.count }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                LazyVStack(spacing: 4) {
                    savedRow
                    setRows
                    footRow
                }
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 24)
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.system(size: 15, weight: .medium))
                    .padding(.horizontal, 16).frame(height: 36)
                    .liquidGlass(Capsule())
                    .padding(.top, 62)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .accessibilityAddTraits(.isStaticText)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        ZStack {
            Text("Add to Set")
                .font(.system(size: 17, weight: .semibold))
            HStack {
                StickerStillRep(sticker: stickers.first, side: 32)
                    .frame(width: 32, height: 32)
                    .accessibilityHidden(true)
                Spacer()
                Button { onClose(nil) } label: {
                    Image("ic_close")
                        .renderingMode(.template)
                        .resizable().scaledToFit()
                        .frame(width: 13, height: 13)
                        .foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .liquidGlass(Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .padding(.top, 8)
    }

    // MARK: Saved

    private var savedCount: Int { store.favorites.count }
    private var allSaved: Bool { stickers.allSatisfy { store.isFavorite($0) } }

    private var savedRow: some View {
        row(cover: store.favoritesShown.first, empty: false, name: "Saved",
            subtitle: AnyView(HStack(spacing: 4) {
                Image("ic_lock_small").renderingMode(.template).resizable().frame(width: 11, height: 11)
                Text("Only you · \(countText(savedCount))").contentTransition(.numericText())
            }),
            state: allSaved ? .added : .add,
            voice: "Saved, only you, \(countText(savedCount))") {
            toggleSaved()
        }
    }

    private func toggleSaved() {
        if allSaved {
            let ids = Set(stickers.map(\.id))
            // A made sticker no set holds would be deleted with it: that asks first.
            let wouldDelete = stickers.filter { $0.isMine && !sets.holdsMine($0.stickerId) }
            if !wouldDelete.isEmpty {
                GlassConfirmDoor.show(title: "Delete Sticker?",
                                      message: "It is in no set, so taking it out of Saved deletes it. Chats you sent it to keep it.",
                                      confirm: "Delete") {
                    StickerStore.shared.removeFavorites(ids)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
                return
            }
            store.removeFavorites(ids)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            say("Removed from Saved")
            return
        }
        let missing = stickers.filter { !store.isFavorite($0) }
        if store.favorites.count + missing.count > StickerSetLimits.saved {
            say("Saved is full. Remove some to save more.")
            return
        }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            for s in missing.reversed() { store.addFavorite(s) }
        }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    // MARK: My sets

    @ViewBuilder private var setRows: some View {
        if sets.sets.isEmpty {
            switch sets.loadState {
            case .idle, .loading:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Loading your sets").font(.system(size: 15)).foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 4).frame(height: 64)
            case .failed:
                Text("Your sets will show when you're online.")
                    .font(.system(size: 15)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4).frame(height: 64)
            case .loaded:
                EmptyView()
            }
        }
        ForEach(sets.sets) { st in
            let have = refs.filter { st.contains($0) }.count
            let added = have == refs.count
            let room = StickerSetLimits.items - st.items.count
            let state: RowState = added ? .added : (room < refs.count - have ? .full : .add)
            row(cover: sets.coverSticker(st), empty: st.items.isEmpty, name: st.name,
                subtitle: AnyView(Text(countText(st.items.count)).contentTransition(.numericText())),
                state: state, voice: "\(st.name), sticker set, \(countText(st.items.count))") {
                toggle(st, state: state)
            }
        }
    }

    private func toggle(_ st: StickerSetModel, state: RowState) {
        switch state {
        case .full:
            say("This set is full")
        case .add:
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                for s in stickers.reversed() { sets.add(s, to: st.id) }
            }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .added:
            var kept = false
            withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
                for r in refs where sets.remove(r, from: st.id) { kept = true }
            }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if kept { say("Kept in Saved") }
        }
    }

    // MARK: New Sticker Set

    @ViewBuilder private var footRow: some View {
        if sets.atSetLimit {
            Text("You have \(StickerSetLimits.sets) sets, the most you can have.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity).frame(height: 72)
        } else {
            // Waits for the first fetch on a fresh phone (a name clash, a lost tab); offline is fine.
            let waiting = sets.loadState == .loading || (sets.loadState == .idle && sets.featureOn && sets.sets.isEmpty)
            Button { newSet() } label: {
                HStack(spacing: 12) {
                    Image("ic_plus")
                        .renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 20, height: 20)
                        .foregroundStyle(Color.fariinAction)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("New Sticker Set")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(Color.fariinAction)
                        Text("Group stickers your way")
                            .font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .frame(height: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(waiting)
            .opacity(waiting ? 0.4 : 1)
        }
    }

    private func newSet() {
        let list = stickers
        GlassTextDoor.show(title: "New Sticker Set", message: "It shows as a tab in your stickers.",
                           placeholder: "Set name", confirm: "Create",
                           problem: { StickerSets.shared.nameTaken($0) ? "You already have a set with this name." : nil }) { name in
            let sets = StickerSets.shared
            guard let st = sets.create(name: name, adding: list.first) else { return }
            for s in list.dropFirst() { sets.add(s, to: st.id) }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onClose("Added to \(st.name)")
        }
    }

    // MARK: One row

    enum RowState { case add, added, full }

    private func row(cover: Sticker?, empty: Bool, name: String, subtitle: AnyView, state: RowState,
                     voice: String, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(.secondarySystemFill))
                if empty || cover == nil {
                    Image("ic_set_empty").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 22, height: 22).foregroundStyle(.tertiary)
                } else {
                    StickerStillRep(sticker: cover, side: 40).frame(width: 40, height: 40)
                        .transition(.opacity.animation(.easeInOut(duration: 0.2)))
                }
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                subtitle.font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(action: action) { pill(state) }
                .buttonStyle(.plain)
        }
        .frame(height: 64)
        .contentShape(Rectangle())
        .onTapGesture { if state == .full { say("This set is full") } }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(voice)
        .accessibilityValue(state == .added ? "Added" : (state == .full ? "Full" : "Not added"))
        .accessibilityAction { action() }
    }

    @ViewBuilder private func pill(_ state: RowState) -> some View {
        switch state {
        case .add:
            Text(many > 1 ? "Add \(many)" : "Add")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.onFariinAction)
                .padding(.horizontal, 16)
                .frame(minWidth: 72).frame(height: 32)
                .background(Capsule().fill(Color.fariinAction))
        case .added:
            HStack(spacing: 4) {
                Image("ic_check_small").renderingMode(.template).resizable().frame(width: 12, height: 12)
                Text("Added").font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(minWidth: 72).frame(height: 32)
            .liquidGlass(Capsule())
        case .full:
            Text("Full")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 16)
                .frame(minWidth: 72).frame(height: 32)
        }
    }

    private func countText(_ n: Int) -> String { n == 1 ? "1 sticker" : "\(n) stickers" }

    private func say(_ text: String) {
        toastGen += 1
        let gen = toastGen
        withAnimation(.easeOut(duration: 0.2)) { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) {
            guard gen == toastGen else { return }
            withAnimation(.easeIn(duration: 0.2)) { toast = nil }
        }
    }
}

/// A sticker's still picture (never playing): sheets, the set page's covers, the strip.
struct StickerStillRep: UIViewRepresentable {
    let sticker: Sticker?
    var side: CGFloat
    func makeUIView(context: Context) -> StickerStillView { StickerStillView() }
    func updateUIView(_ v: StickerStillView, context: Context) { v.show(sticker, side: side) }
}

/// The still of any sticker: a video or public one's poster (StickerMediaCache), a pack sticker's or
/// my PNG's first frame (StickerPlayerView, not playing), or the grey sticker glyph when nothing can
/// be drawn (a pack gone, a made sticker whose file is not back yet).
final class StickerStillView: UIView {
    private let player = StickerPlayerView()
    private let image = UIImageView()
    private let placeholder = UIImageView(image: UIImage(named: "ic_sticker")?.withRenderingMode(.alwaysTemplate))
    private var shownId: String?
    private var task: Task<Void, Never>?

    override init(frame: CGRect) {
        super.init(frame: frame)
        image.contentMode = .scaleAspectFit
        placeholder.contentMode = .scaleAspectFit
        placeholder.tintColor = .tertiaryLabel
        addSubview(player)
        addSubview(image)
        addSubview(placeholder)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        player.frame = bounds
        image.frame = bounds
        let p = min(bounds.width, bounds.height) * 0.6
        placeholder.frame = CGRect(x: (bounds.width - p) / 2, y: (bounds.height - p) / 2, width: p, height: p)
    }

    @MainActor func show(_ s: Sticker?, side: CGFloat) {
        guard shownId != s?.id || (image.image == nil && player.isHidden) else { return }
        shownId = s?.id
        task?.cancel()
        image.image = nil
        guard let s else {
            player.setSticker(url: nil, pixelSize: 0)
            player.isHidden = true; image.isHidden = true; placeholder.isHidden = false
            return
        }
        let px = side * min(UIScreen.main.scale, 3)
        if s.isVideo || s.isPublic {
            player.setSticker(url: nil, pixelSize: 0)
            player.isHidden = true
            image.isHidden = false
            placeholder.isHidden = true
            image.image = StickerMediaCache.shared.mini(s.mini)
            task = Task { @MainActor [weak self] in
                let img = await StickerMediaCache.shared.still(for: s, small: px <= 200, pixels: px)
                guard let self, !Task.isCancelled, self.shownId == s.id else { return }
                if let img { self.image.image = img } else if self.image.image == nil { self.placeholder.isHidden = false }
            }
            return
        }
        image.isHidden = true
        let url = StickerStore.shared.fileURL(for: s)
        placeholder.isHidden = url != nil
        player.isHidden = url == nil
        player.setSticker(url: url, pixelSize: Int(px))
        player.stop()
    }
}
