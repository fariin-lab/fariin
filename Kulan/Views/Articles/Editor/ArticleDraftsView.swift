import SwiftUI
import UIKit
import Observation

// DRAFTS OF A CHANNEL (SPEC.md 4.3.2, 4.3.7). Two places show them:
// - the small "Articles" sheet the attach tile opens when drafts exist: "New article" first, then the
//   three latest drafts, then "All drafts";
// - the full list (channel info "Drafts (n)", "All drafts"): 72 pt rows with title, first line,
//   "Saved 4 min ago · Hodan", the cover thumb, "Unpublished changes" for a published article's working
//   copy, "Deletes in 7 days unless edited" from day 23, swipe to delete with a glass confirm.
// Server drafts and drafts only this phone holds (never reached the server) are merged into one list.

struct ArticleDraftRow: Identifiable, Equatable {
    var id: String { aid ?? ("local:" + (localId ?? "")) }
    var aid: String?
    var localId: String?
    var mode: ArticleDraftMode
    var title: String
    var first: String
    var savedAt: Date?
    var byName: String?
    var coverK: String?
    var onlyOnPhone: Bool
    var editingBy: String?

    /// From day 23 without a save, the 30-day sweep is a week away.
    var deletesSoon: Bool {
        guard let savedAt, !onlyOnPhone else { return false }
        return Date().timeIntervalSince(savedAt) > 23 * 86_400
    }
}

@MainActor @Observable final class ArticleDraftsModel {
    let cid: String
    let uid: String
    var rows: [ArticleDraftRow] = []
    var loading = true
    var failed = false

    init(cid: String, uid: String) {
        self.cid = cid
        self.uid = uid
        self.rows = Self.localRows(cid: cid, uid: uid, server: [])
    }

    func load() async {
        loading = true
        do {
            let server = try await ArticleService.draftList(cid: cid)
            rows = Self.merge(server: server, cid: cid, uid: uid)
            failed = false
        } catch {
            rows = Self.localRows(cid: cid, uid: uid, server: [])
            failed = true
        }
        loading = false
    }

    static func merge(server: [ArticleDraftSummary], cid: String, uid: String) -> [ArticleDraftRow] {
        var out = server.map { s in
            ArticleDraftRow(aid: s.aid, localId: nil, mode: s.mode, title: s.title, first: s.first, savedAt: s.savedAt,
                            byName: s.byName, coverK: s.coverK, onlyOnPhone: false, editingBy: s.editingBy)
        }
        out += localRows(cid: cid, uid: uid, server: server)
        return out.sorted { ($0.savedAt ?? .distantPast) > ($1.savedAt ?? .distantPast) }
    }

    /// Phone drafts the server list does not hold (never created there, or the list failed).
    static func localRows(cid: String, uid: String, server: [ArticleDraftSummary]) -> [ArticleDraftRow] {
        let known = Set(server.map(\.aid))
        return ArticleDraftStore.localDrafts(uid: uid, cid: cid)
            .filter { d in d.aid.map { !known.contains($0) } ?? true }
            .filter { d in !(d.title.isEmpty && d.doc.isEmpty) }
            .map { d in
                let doc = d.doc.data(using: .utf8).flatMap { ArticleCodec.decodeDoc(json: $0, context: .local) }
                let first = doc?.blocks.first(where: { $0.isText && !$0.text.isEmpty })?.text ?? ""
                return ArticleDraftRow(aid: d.aid, localId: d.localId, mode: d.mode, title: d.title,
                                       first: first.replacingOccurrences(of: "\n", with: " "), savedAt: d.updatedAt,
                                       byName: nil, coverK: nil, onlyOnPhone: true, editingBy: nil)
            }
    }

    func delete(_ row: ArticleDraftRow) async {
        // A closed editor still finishing an upload or a save would write this draft back.
        let kept = ArticleSessionKeeper.forDraft(localId: row.localId, aid: row.aid)
        kept.forEach { $0.markDeleted(true) }
        if let aid = row.aid {
            do {
                try await ArticleService.draftDelete(cid: cid, aid: aid, opId: ArticleService.newOpId())
            } catch {
                kept.forEach { $0.markDeleted(false) }
                ToastNotice.show(ArticleError(error).text)
                return
            }
        }
        for s in kept {
            s.finishDeleted()
            ArticleSessionKeeper.forget(s)
        }
        for d in ArticleDraftStore.localDrafts(uid: uid, cid: cid) where d.localId == row.localId || (row.aid != nil && d.aid == row.aid) {
            ArticleDraftStore.remove(d)
        }
        rows.removeAll { $0.id == row.id }
    }
}

/// "Saved 4 min ago · Hodan"
enum ArticleDraftWords {
    static func saved(_ row: ArticleDraftRow) -> String {
        var parts: [String] = []
        if row.onlyOnPhone {
            parts.append("On this phone")
        } else if let at = row.savedAt {
            let f = RelativeDateTimeFormatter()
            f.unitsStyle = .short
            parts.append("Saved " + f.localizedString(for: at, relativeTo: Date()))
        }
        if let name = row.byName, !name.isEmpty { parts.append(name) }
        return parts.joined(separator: " \u{00B7} ")
    }
}

struct ArticleDraftsView: View {
    @Bindable var model: ArticleDraftsModel
    let accent: Color
    let onOpen: (ArticleDraftRow) -> Void
    let onClose: () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if model.rows.isEmpty, !model.loading {
                    Text(model.failed ? "Drafts couldn't be loaded. Check your connection." : "No drafts yet.")
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(model.rows) { row in
                            Button { onOpen(row) } label: { ArticleDraftRowView(row: row, accent: accent) }
                                .buttonStyle(.plain)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button("Delete", role: .destructive) { confirmDelete(row) }
                                }
                        }
                    }
                    .listStyle(.plain)
                    .refreshable { await model.load() }
                }
            }
            .navigationTitle("Drafts")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { onClose() }
                }
            }
        }
        .task { await model.load() }
    }

    private func confirmDelete(_ row: ArticleDraftRow) {
        GlassConfirmDoor.show(title: "Delete this draft?", message: "Its pictures will be deleted too.", confirm: "Delete") {
            Task { await model.delete(row) }
        }
    }
}

struct ArticleDraftRowView: View {
    let row: ArticleDraftRow
    let accent: Color

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title.isEmpty ? "Untitled" : row.title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(row.title.isEmpty ? Color(uiColor: .tertiaryLabel) : Color.primary)
                    .lineLimit(1)
                if !row.first.isEmpty {
                    Text(row.first)
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(ArticleDraftWords.saved(row))
                        .font(.system(size: 13))
                        .foregroundStyle(Color(uiColor: .tertiaryLabel))
                        .lineLimit(1)
                    if row.mode == .edit {
                        Text("Unpublished changes")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .frame(height: 18)
                            .background(Capsule().fill(accent))
                    }
                }
                if row.deletesSoon {
                    Text("Deletes in 7 days unless edited")
                        .font(.system(size: 12))
                        .foregroundStyle(Color.orange)
                }
            }
            Spacer(minLength: 8)
            if let k = row.coverK {
                ArticleDraftThumb(ref: k)
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
        .frame(minHeight: 72)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

private struct ArticleDraftThumb: View {
    let ref: String
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.secondary.opacity(0.15)
            if let image { Image(uiImage: image).resizable().scaledToFill() }
        }
        .task(id: ref) { image = await ArticleMedia.shared.image(ref: ref, maxPixel: 160) }
    }
}

/// The attach tile's small "Articles" sheet when drafts exist: New article, the 3 latest, All drafts.
struct ArticleStartSheet: View {
    let rows: [ArticleDraftRow]
    let accent: Color
    let onNew: () -> Void
    let onOpen: (ArticleDraftRow) -> Void
    let onAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Articles")
                .font(.system(size: 17, weight: .semibold))
                .frame(maxWidth: .infinity)
                .padding(.top, 18)
                .padding(.bottom, 10)
            Button(action: onNew) {
                HStack(spacing: 12) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(accent)
                        .frame(width: 28)
                    Text("New article")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(accent)
                    Spacer()
                }
                .frame(height: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 20)
            ForEach(rows.prefix(3)) { row in
                Divider().padding(.leading, 20)
                Button { onOpen(row) } label: { ArticleDraftRowView(row: row, accent: accent) }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 20)
            }
            if rows.count > 0 {
                Divider().padding(.leading, 20)
                Button(action: onAll) {
                    HStack {
                        Text("All drafts")
                            .font(.system(size: 16))
                        Spacer()
                        Text("\(rows.count)")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(height: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 20)
            }
            Spacer(minLength: 12)
        }
    }
}
