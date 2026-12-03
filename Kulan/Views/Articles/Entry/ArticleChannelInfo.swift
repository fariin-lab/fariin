import SwiftUI
import UIKit
import Observation

// A CHANNEL'S ARTICLES LIVE IN ITS ALL MEDIA PAGE, AS THE "ARTICLES" TAB (owner 2026-12-03: the
// Articles and Drafts (0) rows came off the channel info page; "in the media bar add a new tab
// called Articles; when the user taps that tab show the Articles posts").
//
// `ChannelArticlesModel` is loaded by the channel info page (so the tab is known before All Media
// opens) and handed to `MediaGalleryView`, which shows the tab only while `showsTab` holds: the
// channel has at least one published article, or I am one of its admins and articles are on for
// it. A channel without articles shows no extra tab and no empty page.
//
// The list reads the server's `articleList` page by page (20 at a time, `before` = the last row's
// publish time) and opens each article through the one reader door. Admins get "Drafts (n)" at the
// top of the tab (hidden at 0), opening the editor's own drafts sheet.

/// A channel's published articles, newest first, and my draft count when I may write there.
@MainActor @Observable final class ChannelArticlesModel {
    /// The channel as its info page last saw it (admins can change while the page is open).
    var conv: Conversation
    private(set) var rows: [ArticleListItem] = []
    private(set) var drafts = 0
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var failed = false
    private(set) var reachedEnd = false

    static let pageSize = 20

    init(conv: Conversation) {
        self.conv = conv
    }

    var cid: String { conv.id }

    func canWrite(me: String) -> Bool { ArticleFeature.canWrite(conv, me: me) }

    /// The All Media tab: a channel with articles on, and something to show or the right to write.
    func showsTab(me: String) -> Bool {
        guard conv.isChannel, ArticleFeature.writerOn(cid: conv.id) else { return false }
        return !rows.isEmpty || canWrite(me: me)
    }

    /// Whether the channel info page should offer All Media for the articles alone (no media yet).
    func hasContent(me: String) -> Bool {
        guard conv.isChannel, ArticleFeature.writerOn(cid: conv.id) else { return false }
        return !rows.isEmpty || (canWrite(me: me) && drafts > 0)
    }

    /// The first page again, and the draft count for an admin.
    func reload(me: String) async {
        guard !loading else { return }
        loading = true
        do {
            let page = try await ArticleService.list(cid: cid, before: nil, limit: Self.pageSize)
            rows = page
            reachedEnd = page.count < Self.pageSize
            failed = false
        } catch {
            // A failed load keeps what is on screen.
            failed = rows.isEmpty
        }
        if canWrite(me: me) {
            let model = ArticleDraftsModel(cid: cid, uid: me)
            await model.load()
            drafts = model.rows.count
        } else {
            drafts = 0
        }
        loaded = true
        loading = false
    }

    /// The next page, after the last row's publish time.
    func loadMore() async {
        guard loaded, !reachedEnd, !loading, let last = rows.last?.publishedAt else { return }
        loading = true
        defer { loading = false }
        do {
            let page = try await ArticleService.list(cid: cid, before: last, limit: Self.pageSize)
            let known = Set(rows.map(\.aid))
            rows.append(contentsOf: page.filter { !known.contains($0.aid) })
            reachedEnd = page.count < Self.pageSize
        } catch {
            reachedEnd = true
        }
    }
}

/// The Articles page of All Media: "Drafts (n)" for admins, then the published articles.
struct ArticleGalleryPage: View {
    let model: ChannelArticlesModel
    let me: String

    private var accent: Color {
        Color(uiColor: ArticleWiring.accent(for: model.conv) ?? ArticleColor.fariinAccent)
    }

    var body: some View {
        ScrollView {
            AnyView(list)
        }
        .contentMargins(.top, MediaTabBar.slotHeight, for: .scrollContent)
        .refreshable { await model.reload(me: me) }
        .task { if !model.loaded { await model.reload(me: me) } }
    }

    private var list: some View {
        LazyVStack(spacing: 0) {
            if model.canWrite(me: me), model.drafts > 0 {
                ProfileInfoRow(title: "Drafts (\(model.drafts))", icon: "ic_article_drafts") {
                    ArticleEditor.showDrafts(conv: model.conv, me: me, accent: ArticleWiring.accent(for: model.conv))
                }
                Divider().padding(.leading, 16)
            }
            if model.rows.isEmpty, model.loaded, !model.loading {
                empty
            }
            ForEach(model.rows) { item in
                Button { open(item) } label: { row(item) }
                    .buttonStyle(.plain)
                    .onAppear {
                        if item.aid == model.rows.last?.aid { Task { await model.loadMore() } }
                    }
                Divider().padding(.leading, 84)
            }
            if model.loading {
                ProgressView().padding(.vertical, 16)
            }
        }
    }

    private var empty: some View {
        VStack(spacing: 10) {
            Image("ic_article").renderingMode(.template).resizable().scaledToFit()
                .frame(width: 40, height: 40)
                .foregroundStyle(.secondary)
            Text(model.failed ? "Articles couldn't be loaded" : "No articles yet")
                .font(.headline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity).padding(.top, 80)
    }

    private func row(_ item: ArticleListItem) -> some View {
        HStack(spacing: 12) {
            ArticleEndThumb(ref: item.coverK, blurhash: item.coverBh, fallback: accent)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title.isEmpty ? "Untitled" : item.title)
                    .font(.system(size: 16, weight: .semibold, design: .serif))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(Self.meta(item))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private static func meta(_ item: ArticleListItem) -> String {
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
        ArticleOpener.open(cid: model.cid, aid: item.aid, from: nil, card: nil, conversation: model.conv)
    }
}
