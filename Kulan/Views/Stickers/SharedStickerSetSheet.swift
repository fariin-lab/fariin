import SwiftUI
import UIKit

// The page a shared set's link opens (owner 2026-12-04): the set's name, its maker, every sticker, and
// one Add button (Remove once added). Nothing is saved until Add. Also opened from an added set's tab.

@MainActor enum SharedStickerSetDoor {
    private final class Box { weak var vc: UIViewController? }

    /// Opens fariin.com/addstickers/<name>. Waits for a session like the other links.
    static func open(name: String) {
        Task { @MainActor in
            for _ in 0..<40 where AuthService.shared.uid == nil {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard AuthService.shared.uid != nil else { return }
            present(name: name, loaded: nil)
        }
    }

    static func present(name: String, loaded: SharedStickerSet?) {
        guard let top = WebLink.topViewController() else { return }
        let box = Box()
        let page = SharedStickerSetSheet(name: name, initial: loaded) { box.vc?.dismiss(animated: true) }
        let host = UIHostingController(rootView: page)
        box.vc = host
        host.modalPresentationStyle = .pageSheet
        if let sp = host.sheetPresentationController {
            sp.detents = [.medium(), .large()]
            sp.selectedDetentIdentifier = .medium
            sp.prefersGrabberVisible = true
            // No fixed radius (owner 2026-12-19): the system sheet follows the screen corners.
        }
        top.present(host, animated: true)
    }

    static func shareLink(_ url: String) {
        guard let top = WebLink.topViewController(), let u = URL(string: url) else { return }
        let vc = UIActivityViewController(activityItems: [u], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        top.present(vc, animated: true)
    }
}

struct SharedStickerSetSheet: View {
    let name: String
    var initial: SharedStickerSet?
    var onClose: () -> Void

    @State private var set: SharedStickerSet?
    @State private var problem: String?
    @State private var busy = false

    var body: some View {
        VStack(spacing: 0) {
            header
            if let set {
                if set.isLive {
                    ScrollView {
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 4), spacing: 10) {
                            ForEach(set.items, id: \.r) { item in
                                StickerStillRep(sticker: StickerSets.shared.sticker(for: item), side: 76)
                                    .frame(width: 76, height: 76)
                                    .accessibilityLabel("Sticker \(item.e)")
                            }
                        }
                        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 100)
                    }
                    .overlay(alignment: .bottom) { addButton(set) }
                } else {
                    Spacer()
                    Text(set.state == "removed" ? "This sticker set was removed." : "This sticker set is no longer shared.")
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                    Spacer()
                }
            } else if let problem {
                Spacer()
                Text(problem).font(.system(size: 15)).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center).padding(.horizontal, 32)
                Spacer()
            } else {
                Spacer()
                ProgressView()
                Spacer()
            }
        }
        .task { await load() }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(set?.title ?? name)
                    .font(.system(size: 17, weight: .semibold)).lineLimit(1)
                if let set, set.isLive {
                    Text(subtitle(set)).font(.system(size: 13)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer()
            if let set, set.isLive {
                Button { SharedStickerSetDoor.shareLink(set.url) } label: {
                    Image("ic_share_up_line").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 18, height: 18).foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .liquidGlass(Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Share link")
            }
        }
        .padding(.horizontal, 20).padding(.top, 22).padding(.bottom, 12)
    }

    private func subtitle(_ s: SharedStickerSet) -> String {
        let n = s.items.count == 1 ? "1 sticker" : "\(s.items.count) stickers"
        let by = s.ownerName.isEmpty ? (s.ownerHandle.isEmpty ? "" : "@\(s.ownerHandle)") : s.ownerName
        return by.isEmpty ? n : "\(n) · by \(by)"
    }

    private func addButton(_ s: SharedStickerSet) -> some View {
        Button {
            Task { await toggle(s) }
        } label: {
            Text(s.mine ? "Your Set" : (s.added ? "Remove Stickers" : "Add \(s.items.count) Stickers"))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(s.added || s.mine ? Color.primary : Color.onFariinAction)
                .frame(maxWidth: .infinity).frame(height: 50)
                .background(Capsule().fill(s.added || s.mine ? Color(.secondarySystemFill) : Color.fariinAction))
        }
        .buttonStyle(.plain)
        .disabled(busy || s.mine || s.items.isEmpty)
        .padding(.horizontal, 20).padding(.bottom, 20)
    }

    private func load() async {
        if let initial { set = initial }
        do {
            set = try await SharedStickerSets.shared.open(name: name)
        } catch let e as SharedSetError {
            if set == nil { problem = e.code == "notFound" || e.code == "not-found" ? "No sticker set has this name." : e.message }
        } catch {
            if set == nil { problem = "Something went wrong. Try again." }
        }
    }

    private func toggle(_ s: SharedStickerSet) async {
        busy = true
        defer { busy = false }
        do {
            try await SharedStickerSets.shared.setAdded(s, !s.added)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            ToastNotice.show(s.added ? "Stickers removed" : "Stickers added")
            onClose()
        } catch {
            ToastNotice.show((error as? SharedSetError)?.message ?? "Something went wrong. Try again.")
        }
    }
}

// MARK: The maker's side: Share Link / Stop Sharing on a set of mine.

@MainActor enum StickerSetShareActions {
    static func share(_ model: StickerSetModel) {
        if let name = SharedStickerSets.shared.myLinks[model.id] {
            SharedStickerSetDoor.shareLink("\(KulanApp.linkHost)/addstickers/\(name)")
            return
        }
        GlassTextDoor.show(title: "Share Set", message: "People with the link can add these stickers. Pick its link name.",
                           placeholder: "Link name", initial: SharedStickerSets.suggestName(model.name), confirm: "Share",
                           problem: { SharedStickerSets.validName($0) ? nil : SharedStickerSets.nameRule }) { name in
            run(setId: model.id, name: name)
        }
    }

    private static func run(setId: String, name: String) {
        ToastNotice.show("Getting your stickers ready…")
        Task { @MainActor in
            do {
                let r = try await SharedStickerSets.shared.share(setId: setId, name: name) { done, total in
                    if total > 1, done < total { ToastNotice.show("Getting your stickers ready… \(done)/\(total)") }
                }
                if r.skipped > 0 {
                    ToastNotice.show(r.skipped == 1 ? "1 sticker couldn't be shared" : "\(r.skipped) stickers couldn't be shared")
                }
                SharedStickerSetDoor.shareLink(r.url)
            } catch let e as SharedSetError {
                if e.code == "TAKEN" || e.code == "RESERVED" || e.code == "BAD_NAME" {
                    GlassTextDoor.show(title: "Share Set", message: e.message, placeholder: "Link name", initial: name,
                                       confirm: "Share",
                                       problem: { SharedStickerSets.validName($0) ? nil : SharedStickerSets.nameRule }) { again in
                        run(setId: setId, name: again)
                    }
                } else {
                    ToastNotice.show(e.message)
                }
            } catch {
                ToastNotice.show("Something went wrong. Try again.")
            }
        }
    }

    static func stop(_ model: StickerSetModel) {
        GlassConfirmDoor.show(title: "Stop sharing \u{201C}\(model.name)\u{201D}?",
                              message: "The link stops working and people who added it lose these stickers.",
                              confirm: "Stop Sharing") {
            Task { @MainActor in
                do {
                    try await SharedStickerSets.shared.unshare(setId: model.id)
                    ToastNotice.show("Link turned off")
                } catch {
                    ToastNotice.show((error as? SharedSetError)?.message ?? "Something went wrong. Try again.")
                }
            }
        }
    }
}
