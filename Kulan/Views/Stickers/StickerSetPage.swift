import SwiftUI
import UIKit

// ⛔ owner 2026-12-01 (sticker sets, vsticker SETS-SPEC 3.5): one set's own page, opened from its
// shelf title "<name> ›" in the panel. Four stickers a row; a tap sends it and closes the page (like
// the pack sheet). Edit: the stickers as a list with drag handles to reorder, tap to pick, and a foot
// bar with Remove and Set as Cover (one picked). 2026-12-08: the reference pack sheet: half height, "…" menu
// (Edit, Share Link, Stop Sharing, Rename, Delete Set), five a row, one big Share Stickers button.
// Choose Cover (the strip icon's menu) opens the same page in a pick mode: one tap = the cover.
// Removing never deletes a sticker: a made one left in no list goes to Saved ("Kept in Saved").

@MainActor enum StickerSetPageDoor {
    private final class Box { weak var vc: UIViewController? }

    static func present(setId: String, chooseCover: Bool = false,
                        onSend: @escaping (Sticker) -> Void, flash: @escaping (String) -> Void) {
        guard StickerSets.shared.set(setId) != nil, let top = WebLink.topViewController() else { return }
        let box = Box()
        let page = StickerSetPage(setId: setId, chooseCover: chooseCover,
                                  onSend: { s in
                                      onSend(s)
                                      box.vc?.dismiss(animated: true)
                                  },
                                  onClose: { text in
                                      guard let vc = box.vc else { return }
                                      vc.dismiss(animated: true) {
                                          if let text { DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { flash(text) } }
                                      }
                                  })
        let host = UIHostingController(rootView: page)
        box.vc = host
        host.modalPresentationStyle = .pageSheet
        if let sp = host.sheetPresentationController {
            // Half height first, drag for the rest (owner 2026-12-08: "redesign completely, exactly
            // like the reference app": its pack sheet opens part way).
            sp.detents = chooseCover ? [.large()] : [.medium(), .large()]
            sp.prefersGrabberVisible = true
            // No fixed radius (owner 2026-12-19): the system sheet follows the screen corners.
        }
        top.present(host, animated: true)
    }
}

struct StickerSetPage: View {
    let setId: String
    var chooseCover = false
    var onSend: (Sticker) -> Void
    var onClose: (String?) -> Void

    @State private var editing = false
    @State private var picked: Set<String> = []
    @State private var toast: String?
    @State private var toastGen = 0

    private var sets: StickerSets { StickerSets.shared }
    private var model: StickerSetModel? { sets.set(setId) }

    var body: some View {
        VStack(spacing: 0) {
            header
            if let model {
                if model.items.isEmpty {
                    Spacer()
                    Text("Hold any sticker and tap Add to Set.")
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center).padding(.horizontal, 32)
                    Spacer()
                } else if editing {
                    editList(model)
                } else {
                    grid(model)
                }
                if editing { editBar(model) } else if !chooseCover, !model.items.isEmpty { bottomButton(model) }
            } else {
                Spacer()
            }
        }
        .overlay(alignment: .top) {
            if let toast {
                Text(toast)
                    .font(.system(size: 15, weight: .medium))
                    .padding(.horizontal, 16).frame(height: 36)
                    .liquidGlass(Capsule())
                    .padding(.top, 62)
                    .transition(.opacity)
            }
        }
        .onChange(of: model == nil) { _, gone in if gone { onClose(nil) } }
    }

    /// ⛔ THE REFERENCE APP'S PACK SHEET (owner 2026-12-08): X at the left, the set's name centred
    /// with its count under it, a round "…" at the right holding every action. Editing: Done.
    private var header: some View {
        ZStack {
            VStack(spacing: 1) {
                Text(chooseCover ? "Choose Cover" : (model?.name ?? ""))
                    .font(.system(size: 17, weight: .semibold))
                    .lineLimit(1)
                if !chooseCover, let n = model?.items.count, n > 0 {
                    Text(n == 1 ? "1 sticker" : "\(n) stickers")
                        .font(.system(size: 13)).foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 80)
            HStack {
                Button { onClose(nil) } label: {
                    Image("ic_close").renderingMode(.template).resizable().scaledToFit()
                        .frame(width: 13, height: 13).foregroundStyle(.primary)
                        .frame(width: 30, height: 30)
                        .liquidGlass(Circle(), interactive: true)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                Spacer()
                if editing {
                    Button("Done") {
                        withAnimation(.easeInOut(duration: 0.2)) { editing = false; picked = [] }
                    }
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.primary)
                } else if !chooseCover, let model {
                    Menu { moreItems(model) } label: {
                        Image(systemName: "ellipsis").font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 30, height: 30)
                            .liquidGlass(Circle(), interactive: true)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .accessibilityLabel("More")
                }
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 56).padding(.top, 8)
    }

    /// Everything the old foot row and Edit held, in one menu.
    @ViewBuilder private func moreItems(_ model: StickerSetModel) -> some View {
        if !model.items.isEmpty {
            Button { withAnimation(.easeInOut(duration: 0.2)) { editing = true; picked = [] } } label: {
                Label("Edit", systemImage: "pencil")
            }
            Button { StickerSetShareActions.share(model) } label: {
                Label("Share Link", systemImage: "square.and.arrow.up")
            }
            if SharedStickerSets.shared.myLinks[model.id] != nil {
                Button(role: .destructive) { StickerSetShareActions.stop(model) } label: {
                    Label("Stop Sharing", systemImage: "xmark.circle")
                }
            }
        }
        Button { rename(model) } label: { Label("Rename", systemImage: "character.cursor.ibeam") }
        Divider()
        Button(role: .destructive) { confirmDelete(model) } label: { Label("Delete Set", systemImage: "trash") }
    }

    /// The one big button at the foot, the reference sheet's "Add N Stickers" place: our set's
    /// share. Full width, the app's action colour.
    private func bottomButton(_ model: StickerSetModel) -> some View {
        Button { StickerSetShareActions.share(model) } label: {
            Text("Share Stickers")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.onFariinAction)
                .frame(maxWidth: .infinity).frame(height: 50)
                .background(Capsule().fill(Color.fariinAction))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 12)
    }

    // MARK: Grid (send, or pick the cover)

    private func grid(_ model: StickerSetModel) -> some View {
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 5), spacing: 8) {
                ForEach(model.items, id: \.r) { item in
                    let s = sets.sticker(for: item)
                    Button {
                        guard let s else { return }
                        if chooseCover {
                            sets.setCover(setId, ref: item.r)
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            onClose("Cover changed")
                        } else {
                            onSend(s)
                        }
                    } label: {
                        ZStack(alignment: .bottomTrailing) {
                            StickerStillRep(sticker: s, side: 64).frame(width: 64, height: 64)
                            if chooseCover, model.coverRef == item.r {
                                Image("ic_check_small").renderingMode(.template).resizable()
                                    .frame(width: 12, height: 12).foregroundStyle(Color.onFariinAction)
                                    .frame(width: 22, height: 22)
                                    .background(Circle().fill(Color.fariinAction))
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(s.map { "Sticker \($0.emoji)" } ?? "Sticker not available")
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
        }
    }

    // MARK: Edit (reorder, pick, remove, cover)

    private func editList(_ model: StickerSetModel) -> some View {
        List {
            ForEach(model.items, id: \.r) { item in
                let on = picked.contains(item.r)
                HStack(spacing: 12) {
                    ZStack {
                        if on {
                            Circle().fill(Color.fariinAction)
                            Image("ic_check_small").renderingMode(.template).resizable()
                                .frame(width: 12, height: 12).foregroundStyle(Color.onFariinAction)
                        } else {
                            Circle().stroke(Color(.tertiaryLabel), lineWidth: 1.5)
                        }
                    }
                    .frame(width: 22, height: 22)
                    StickerStillRep(sticker: sets.sticker(for: item), side: 48).frame(width: 48, height: 48)
                    Text(item.e).font(.system(size: 20))
                    Spacer()
                    if model.coverRef == item.r {
                        Text("Cover").font(.system(size: 13)).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    if on { picked.remove(item.r) } else { picked.insert(item.r) }
                }
            }
            .onMove { from, to in
                var refs = model.items.map(\.r)
                refs.move(fromOffsets: from, toOffset: to)
                sets.reorderItems(setId, refs: refs)
            }
        }
        .listStyle(.plain)
        .environment(\.editMode, .constant(.active))
    }

    private func editBar(_ model: StickerSetModel) -> some View {
        HStack {
            Button("Remove") { removePicked() }
                .foregroundStyle(picked.isEmpty ? Color(.tertiaryLabel) : .red)
                .disabled(picked.isEmpty)
            Spacer()
            Button("Set as Cover") {
                guard let r = picked.first else { return }
                sets.setCover(setId, ref: r)
                picked = []
                say("Cover changed")
            }
            .foregroundStyle(picked.count == 1 ? Color.primary : Color(.tertiaryLabel))
            .disabled(picked.count != 1)
        }
        .font(.system(size: 17, weight: .semibold))
        .padding(.horizontal, 24).frame(height: 52)
        .liquidGlass(Capsule())
        .padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func removePicked() {
        guard let model else { return }
        var kept = false
        for r in picked { if sets.remove(r, from: setId) { kept = true } }
        picked = []
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        say(kept ? "Kept in Saved" : "Removed from \(model.name)")
        if sets.set(setId)?.items.isEmpty == true { editing = false }
    }

    // MARK: Rename, Delete Set (shared with the panel's strip menu)

    private func rename(_ model: StickerSetModel) {
        StickerSetActions.rename(model)
    }

    private func confirmDelete(_ model: StickerSetModel) {
        StickerSetActions.confirmDelete(model) { text in onClose(text) }
    }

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

/// Rename and Delete Set, the same from the set page, the strip icon's menu and Manage Sets.
@MainActor enum StickerSetActions {
    static func rename(_ model: StickerSetModel) {
        GlassTextDoor.show(title: "Rename Set", message: nil, placeholder: "Set name", initial: model.name,
                           confirm: "Save",
                           problem: { StickerSets.shared.nameTaken($0, except: model.id) ? "You already have a set with this name." : nil }) { name in
            StickerSets.shared.rename(model.id, to: name)
        }
    }

    /// The glass confirm (SETS-SPEC 3.6). `done` gets the line to show ("Kept in Saved" when made
    /// stickers moved there).
    static func confirmDelete(_ model: StickerSetModel, done: @escaping (String?) -> Void = { _ in }) {
        let orphans = StickerSets.shared.orphansIfDeleted(model.id)
        let line = orphans > 0 ? "Stickers you made that are only here move to Saved."
                               : "The stickers stay in Saved and in your other sets."
        GlassConfirmDoor.show(title: "Delete \u{201C}\(model.name)\u{201D}?", message: line, confirm: "Delete Set") {
            let kept = StickerSets.shared.delete(model.id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            done(kept > 0 ? "Kept in Saved" : nil)
        }
    }
}
