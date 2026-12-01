import SwiftUI
import UIKit

// THE CHANNEL INFO ROWS FOR ARTICLES (SPEC 4.3.2, 4.4 table: "Articles" row and list for everyone,
// "Drafts (n)" for admins).
//
// Shown only while articles are on for the channel (`ArticleFeature.writerOn`). The list reads the
// server's `articleList` page by page (20 at a time, `before` = the last row's publish time) and
// opens each article through the one reader door. Drafts open the editor's own drafts sheet.

/// The rows, each after a divider, placed inside the channel info's settings card.
struct ArticleChannelInfoRows: View {
    let conv: Conversation
    let me: String
    var separator: Color?

    @State private var showList = false
    @State private var drafts: Int?

    private var canWrite: Bool { ArticleFeature.canWrite(conv, me: me) }

    var body: some View {
        if conv.isChannel, ArticleFeature.writerOn(cid: conv.id) {
            VStack(spacing: 0) {
                divider
                ProfileInfoRow(title: "Articles", icon: "ic_article") { showList = true }
                if canWrite {
                    divider
                    ProfileInfoRow(title: drafts.map { "Drafts (\($0))" } ?? "Drafts", icon: "ic_article_drafts") {
                        ArticleEditor.showDrafts(conv: conv, me: me, accent: ArticleWiring.accent(for: conv))
                    }
                }
            }
            .navigationDestination(isPresented: $showList) { ArticleChannelListView(conv: conv) }
            .task(id: conv.id) { await loadDraftCount() }
        }
    }

    @ViewBuilder private var divider: some View {
        if let separator {
            separator.frame(height: 0.5).padding(.leading, 56)
        } else {
            Divider().padding(.leading, 56)
        }
    }

    private func loadDraftCount() async {
        guard canWrite else { return }
        let model = ArticleDraftsModel(cid: conv.id, uid: me)
        await model.load()
        drafts = model.rows.count
    }
}

/// The channel's published articles, newest first.
struct ArticleChannelListView: View {
    let conv: Conversation

    @State private var rows: [ArticleListItem] = []
    @State private var loading = false
    @State private var failed = false
    @State private var reachedEnd = false

    private var accent: Color { Color(uiColor: ArticleWiring.accent(for: conv) ?? ArticleColor.fariinAccent) }

    var body: some View {
        Group {
            if rows.isEmpty, !loading {
                Text(failed ? "Articles couldn't be loaded. Check your connection." : "No articles yet.")
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(rows) { item in
                        Button { open(item) } label: { row(item) }
                            .buttonStyle(.plain)
                            .onAppear { if item.aid == rows.last?.aid { Task { await loadMore() } } }
                    }
                    if loading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .refreshable { await reload() }
            }
        }
        .navigationTitle("Articles")
        .navigationBarTitleDisplayMode(.inline)
        .task { if rows.isEmpty { await reload() } }
    }

    private func row(_ item: ArticleListItem) -> some View {
        HStack(spacing: 12) {
            ArticleEndThumb(ref: item.coverK, blurhash: item.coverBh, fallback: accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title.isEmpty ? "Untitled" : item.title)
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .lineLimit(2)
                Text(meta(item))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func meta(_ item: ArticleListItem) -> String {
        var parts: [String] = []
        if let d = item.publishedAt {
            let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
            parts.append(sameYear ? d.formatted(.dateTime.day().month(.abbreviated))
                                  : d.formatted(.dateTime.day().month(.abbreviated).year()))
        }
        parts.append("\(item.mins) min read")
        if item.edited { parts.append("Edited") }
        return parts.joined(separator: " \u{00B7} ")
    }

    private func open(_ item: ArticleListItem) {
        ArticleOpener.open(cid: conv.id, aid: item.aid, from: nil, card: nil, conversation: conv)
    }

    private func reload() async {
        reachedEnd = false
        await fetch(before: nil)
    }

    private func loadMore() async {
        guard !reachedEnd, !loading, let last = rows.last?.publishedAt else { return }
        await fetch(before: last)
    }

    private func fetch(before: Date?) async {
        loading = true
        defer { loading = false }
        do {
            let page = try await ArticleService.list(cid: conv.id, before: before, limit: 20)
            if before == nil {
                rows = page
            } else {
                let known = Set(rows.map(\.aid))
                rows.append(contentsOf: page.filter { !known.contains($0.aid) })
            }
            reachedEnd = page.count < 20
            failed = false
        } catch {
            if before == nil { failed = true }
            reachedEnd = true
        }
    }
}
