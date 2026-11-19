import SwiftUI
import FirebaseFunctions

// MESSAGE STATISTICS for one channel post (owner 2026-11-19; the same contract as the Android app).
// `groups:postStats {cid, mid}` answers the channel's owner and admins only:
//   { views, reactions, publicShares, privateShares,
//     days: [ { d: "YYYY-MM-DD", views, shares, reactions: { "<emoji>": n } } ] }
// `groups:notePostShare {cid, mid, to}` is told after a channel post is forwarded (`PostStats.noteShare`),
// since the forwarded copy is sealed and the server sees no share otherwise.

enum PostStats {
    /// Fire and forget: a share that is not counted is not worth a word to the user.
    static func noteShare(cid: String, mid: String, to targets: [String]) {
        var seen = Set<String>()
        let to = targets.filter { !$0.isEmpty && $0 != cid && seen.insert($0).inserted }.prefix(20)
        guard !cid.isEmpty, !mid.isEmpty, !to.isEmpty else { return }
        Task.detached(priority: .utility) {
            _ = try? await Functions.functions(region: "me-central1")
                .httpsCallable("notePostShare").call(["cid": cid, "mid": mid, "to": Array(to)])
        }
    }
}

struct PostStatsData {
    var views = 0
    var reactions = 0
    var publicShares = 0
    var privateShares = 0
    var interactions: [GroupStatsPoint] = []
    var emojiNames: [String] = []
    var emoji: [GroupStatsPoint] = []

    init(_ d: [String: Any]) {
        typealias P = GroupStatsParse
        views = P.int(d["views"]); reactions = P.int(d["reactions"])
        publicShares = P.int(d["publicShares"]); privateShares = P.int(d["privateShares"])
        var rows: [(day: Date, row: [String: Any])] = []
        for item in (d["days"] as? [Any] ?? []) {
            let row = P.dict(item)
            if let day = P.day(row["d"]) { rows.append((day: day, row: row)) }
        }
        for (i, r) in rows.enumerated() {
            interactions.append(GroupStatsPoint(id: "Views-\(i)", date: r.day, series: "Views", value: P.int(r.row["views"])))
            interactions.append(GroupStatsPoint(id: "Shares-\(i)", date: r.day, series: "Shares", value: P.int(r.row["shares"])))
        }
        // Reactions by emoji, stacked: the ten most used each a series, the rest as "Other".
        var perDay: [[String: Int]] = []
        var totals: [String: Int] = [:]
        for r in rows {
            var counts: [String: Int] = [:]
            for (e, n) in P.dict(r.row["reactions"]) {
                let c = P.int(n)
                guard c > 0 else { continue }
                let name = CustomReaction.isCustom(e) ? "Custom" : e
                counts[name, default: 0] += c
                totals[name, default: 0] += c
            }
            perDay.append(counts)
        }
        let ranked = totals.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        guard !ranked.isEmpty else { return }
        let top = Array(ranked.prefix(10))
        emojiNames = ranked.count > top.count ? top + ["Other"] : top
        for (i, r) in rows.enumerated() {
            for name in emojiNames {
                let value = name == "Other"
                    ? perDay[i].filter { !top.contains($0.key) }.reduce(0) { $0 + $1.value }
                    : (perDay[i][name] ?? 0)
                emoji.append(GroupStatsPoint(id: "\(name)-\(i)", date: r.day, series: name, value: value))
            }
        }
    }
}

struct PostStatsView: View {
    let cid: String
    let mid: String

    @Environment(\.dismiss) private var dismiss
    @State private var stats: PostStatsData?
    @State private var failure: String?

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
                .navigationTitle("Message Statistics")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Close")
                    }
                }
                .task { if stats == nil { await load() } }
        }
    }

    @ViewBuilder private var content: some View {
        if let stats {
            ScrollView { page(stats) }
        } else if let failure {
            VStack(spacing: 14) {
                Text(failure).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Retry") { self.failure = nil; Task { await load() } }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.fariinAction)
                    .foregroundStyle(Color.onFariinAction)
            }
            .padding(32)
        } else {
            ScrollView { GroupStatsSkeleton() }.scrollDisabled(true)
        }
    }

    private func page(_ s: PostStatsData) -> some View {
        VStack(spacing: 16) {
            GroupStatsCard(title: "Overview") {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 18) {
                    GridRow {
                        GroupStatsTile(label: "Views", value: s.views.formatted(), change: nil)
                        GroupStatsTile(label: "Reactions", value: s.reactions.formatted(), change: nil)
                    }
                    GridRow {
                        GroupStatsTile(label: "Public Shares", value: s.publicShares.formatted(), change: nil)
                        GroupStatsTile(label: "Private Shares", value: s.privateShares.formatted(), change: nil)
                    }
                }
            }
            if !s.interactions.isEmpty {
                GroupStatsDayChart(title: "Interactions", kind: .line,
                                   names: ["Views", "Shares"], colors: [Color.chartBlue, Color.orange],
                                   points: s.interactions, showsNow: false)
            }
            if !s.emoji.isEmpty {
                let p = GroupStatsLanguage.palette
                GroupStatsDayChart(title: "Reactions", kind: .bars, names: s.emojiNames,
                                   colors: (0..<s.emojiNames.count).map { p[$0 % p.count] }, points: s.emoji)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func load() async {
        do {
            let r = try await Functions.functions(region: "me-central1")
                .httpsCallable("postStats").call(["cid": cid, "mid": mid])
            stats = PostStatsData(r.data as? [String: Any] ?? [:])
            failure = nil
        } catch let e as NSError where e.domain == FunctionsErrorDomain {
            failure = e.code == FunctionsErrorCode.permissionDenied.rawValue
                ? "Only the channel's owner and admins can see statistics."
                : e.code == FunctionsErrorCode.notFound.rawValue
                    ? "This post no longer exists."
                    : "Couldn't load statistics. Check your connection and try again."
        } catch {
            failure = "Couldn't load statistics. Check your connection and try again."
        }
    }
}
