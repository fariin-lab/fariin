import SwiftUI
import UIKit

// ⛔ owner 2026-12-01 (sticker sets, vsticker SETS-SPEC 3.5): Manage Sets. Opened from the panel
// (long-press Saved or a set's strip icon); there is no Settings > Stickers page yet (SEAM V6).
// Saved pinned at the top (lock, not movable, no swipe), then my sets with a drag handle each (always
// on, no Edit needed); swipe left = Delete (glass confirm). "New Sticker Set" at the foot makes an
// empty set. The panel's strip follows the new order the next time it shows.

@MainActor enum StickerSetsManagerDoor {
    private final class Box { weak var vc: UIViewController? }

    static func present(flash: @escaping (String) -> Void = { _ in }) {
        guard AppFeatures.stickerSets, let top = WebLink.topViewController() else { return }
        StickerSets.shared.refreshIfStale()
        let box = Box()
        let view = StickerSetsManager(onClose: {
            box.vc?.dismiss(animated: true)
        }, flash: flash)
        let host = UIHostingController(rootView: view)
        box.vc = host
        host.modalPresentationStyle = .pageSheet
        if let sp = host.sheetPresentationController {
            sp.detents = [.large()]
            sp.prefersGrabberVisible = true
            // No fixed radius (owner 2026-12-19): the system sheet follows the screen corners.
        }
        top.present(host, animated: true)
    }
}

struct StickerSetsManager: View {
    var onClose: () -> Void
    var flash: (String) -> Void

    private var sets: StickerSets { StickerSets.shared }
    private var store: StickerStore { StickerStore.shared }

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                Text("Sticker Sets").font(.system(size: 17, weight: .semibold))
                HStack {
                    Button { onClose() } label: {
                        Image("ic_close").renderingMode(.template).resizable().scaledToFit()
                            .frame(width: 13, height: 13).foregroundStyle(.primary)
                            .frame(width: 30, height: 30)
                            .liquidGlass(Circle(), interactive: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close")
                    Spacer()
                }
            }
            .padding(.horizontal, 16).frame(height: 56).padding(.top, 8)

            List {
                // Saved: pinned, never moved or deleted.
                row(cover: store.favoritesShown.first, empty: store.favorites.isEmpty, name: "Saved",
                    subtitle: "Only you · \(count(store.favorites.count))", lock: true, handle: false)
                    .moveDisabled(true)
                    .listRowSeparator(.hidden)
                ForEach(sets.sets) { st in
                    row(cover: sets.coverSticker(st), empty: st.items.isEmpty, name: st.name,
                        subtitle: count(st.items.count), lock: false, handle: true)
                        .listRowSeparator(.hidden)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete") {
                                StickerSetActions.confirmDelete(st) { text in if let text { flash(text) } }
                            }
                            .tint(.red)
                        }
                        .contextMenu {
                            Button { StickerSetActions.rename(st) } label: {
                                Label { Text("Rename") } icon: { Image("ic_pen").renderingMode(.template) }
                            }
                        }
                }
                .onMove { from, to in
                    // Offsets are in the sets list (Saved sits outside this ForEach).
                    var ids = sets.sets.map(\.id)
                    ids.move(fromOffsets: from, toOffset: to)
                    for (i, id) in ids.enumerated() where sets.sets.firstIndex(where: { $0.id == id }) != i {
                        sets.move(id, to: i)
                    }
                }
                footRow
                    .moveDisabled(true)
                    .listRowSeparator(.hidden)
            }
            .listStyle(.plain)
        }
    }

    @ViewBuilder private var footRow: some View {
        if sets.atSetLimit {
            Text("You have \(StickerSetLimits.sets) sets, the most you can have.")
                .font(.system(size: 13)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).frame(height: 72)
        } else {
            Button {
                GlassTextDoor.show(title: "New Sticker Set", message: "It shows as a tab in your stickers.",
                                   placeholder: "Set name", confirm: "Create",
                                   problem: { StickerSets.shared.nameTaken($0) ? "You already have a set with this name." : nil }) { name in
                    StickerSets.shared.create(name: name)
                }
            } label: {
                HStack(spacing: 12) {
                    Image("ic_plus").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 20, height: 20).foregroundStyle(Color.fariinAction)
                        .frame(width: 44, height: 44)
                        .liquidGlass(Circle())
                    Text("New Sticker Set")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Color.fariinAction)
                    Spacer()
                }
                .frame(height: 72)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func row(cover: Sticker?, empty: Bool, name: String, subtitle: String, lock: Bool, handle: Bool) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color(.secondarySystemFill))
                if empty || cover == nil {
                    Image("ic_set_empty").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 22, height: 22).foregroundStyle(.tertiary)
                } else {
                    StickerStillRep(sticker: cover, side: 40).frame(width: 40, height: 40)
                }
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    if lock { Image("ic_lock_small").renderingMode(.template).resizable().frame(width: 11, height: 11) }
                    Text(subtitle)
                }
                .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer()
            if handle {
                Image("ic_grip").renderingMode(.template).resizable().frame(width: 22, height: 22)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .frame(height: 64)
        .accessibilityElement(children: .combine)
    }

    private func count(_ n: Int) -> String { n == 1 ? "1 sticker" : "\(n) stickers" }
}
