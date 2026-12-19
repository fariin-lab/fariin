import SwiftUI
import FirebaseFunctions

// FARIIN PLUS: PROFILE VISITORS, THE PAGE (feature `profileVisitors`, owner 2026-11-19). Opened from
// the eye button at the top left of Settings, which exists only while Plus is visible to this account.
//
// What the server answers (`plusVisitorsList`) decides the page:
//  · with Plus: who opened my profile in the last 30 days, newest first, "New" above "Earlier";
//    a tap opens their profile.
//  · without Plus: how many, never who, and a button to the Fariin Plus page.
// Opening the page marks every visit seen, which clears the number on the Settings button.

struct PlusVisitorsView: View {
    fileprivate struct Row: Identifiable, Hashable {
        let id: String      // their uid
        let at: Double      // ms
        let isNew: Bool
    }

    private enum Phase: Equatable {
        case loading, failed, off
        case locked(total: Int)
        case on
    }

    @State private var phase: Phase = .loading
    @State private var rows: [Row] = []
    @State private var next: String?
    @State private var loadingMore = false
    @State private var profiles: [String: UserProfile] = [:]
    @State private var open: Row?
    @State private var showPlus = false

    private var me: String { AuthService.shared.uid ?? "" }
    /// The server already leaves out deleted accounts and blocks either way.
    private var shown: [Row] { rows }

    var body: some View {
        List { content }
            .listStyle(.insetGrouped)
            .navigationTitle("Profile Visitors")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(.hidden, for: .tabBar)
            .task { if phase == .loading { await load() } }
            .refreshable { await load() }
            .navigationDestination(item: $open) { r in
                let p = profiles[r.id]
                ContactInfoView(cid: ChatService.convId(me, r.id), name: name(r.id),
                                photoUrl: p?.photoUrl, source: .member)
            }
            .navigationDestination(isPresented: $showPlus) { PlusView() }
    }

    @ViewBuilder private var content: some View {
        switch phase {
        case .loading:
            // Rows in the visitor row's own shape, not a spinner (owner 2026-12-19).
            Section {
                ForEach(0..<8, id: \.self) { i in
                    HStack(spacing: 12) {
                        SkeletonCircle(size: 40)
                        VStack(alignment: .leading, spacing: 7) {
                            SkeletonBlock(width: [130, 100, 160, 115][i % 4], height: 13)
                            SkeletonBlock(width: 70, height: 10)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 2)
                    .accessibilityHidden(true)
                }
            }
        case .failed:
            Section {
                VStack(spacing: 12) {
                    Text("Couldn't load your visitors.").font(.body)
                    Button("Try Again") { phase = .loading; Task { await load() } }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
        case .off:
            Section {
                Text("This isn't available right now.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 16)
            }
        case .locked(let total):
            lockedContent(total: total)
        case .on:
            onContent
        }
    }

    // MARK: - Without Plus

    @ViewBuilder private func lockedContent(total: Int) -> some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "eye")
                    .font(.system(size: 34, weight: .regular))
                    .foregroundStyle(PlusBadgeStyle.color)
                    .padding(.bottom, 2)
                Text(Self.lockedTitle(total))
                    .font(.headline)
                    .multilineTextAlignment(.center)
                Text("With Fariin Plus you can see who visited your profile in the last 30 days.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
        }
        Section {
            Button { showPlus = true } label: {
                HStack(spacing: 8) {
                    PlusBadgeImage(size: 20)
                    Text("See Who with Fariin Plus")
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    static func lockedTitle(_ n: Int) -> String {
        switch n {
        case 0: return "No one has visited your profile yet"
        case 1: return "1 person visited your profile"
        default: return "\(n) people visited your profile"
        }
    }

    // MARK: - With Plus

    @ViewBuilder private var onContent: some View {
        let list = shown
        if list.isEmpty {
            Section {
                Text("People who visit your profile in the last 30 days will appear here.")
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 8)
            }
        } else {
            let fresh = list.filter(\.isNew)
            let older = list.filter { !$0.isNew }
            if !fresh.isEmpty {
                Section("New") { ForEach(fresh) { rowView($0) } }
            }
            if !older.isEmpty {
                Section {
                    ForEach(older) { rowView($0) }
                } header: {
                    Text(fresh.isEmpty ? "Last 30 Days" : "Earlier")
                } footer: {
                    if loadingMore { ProgressView().frame(maxWidth: .infinity) }
                }
            }
        }
    }

    private func name(_ uid: String) -> String {
        guard let p = profiles[uid] else { return "" }
        return p.name.isEmpty ? (p.handle.isEmpty ? "" : "@" + p.handle) : p.name
    }

    private func rowView(_ r: Row) -> some View {
        Button { open = r } label: {
            PlusVisitorRow(uid: r.id, name: name(r.id), photoUrl: profiles[r.id]?.photoUrl, at: r.at,
                           loading: profiles[r.id] == nil)
        }
        .tint(.primary)
        .onAppear { if r.id == shown.last?.id { Task { await loadMore() } } }
    }

    // MARK: - Loading

    private func call(_ data: [String: Any]) async throws -> [String: Any] {
        let r = try await Functions.functions(region: "me-central1")
            .httpsCallable("plusVisitorsList").call(data)
        return (r.data as? [String: Any]) ?? [:]
    }

    private func load() async {
        do {
            let d = try await call([:])
            apply(d, append: false)
            PlusVisitors.shared.markSeen()
        } catch let e as NSError where e.domain == FunctionsErrorDomain
                                    && e.code == FunctionsErrorCode.notFound.rawValue {
            phase = .off
        } catch {
            // A good list stays on screen when a pull to refresh fails.
            if case .on = phase, !rows.isEmpty { return }
            phase = .failed
        }
    }

    private func loadMore() async {
        guard case .on = phase, let cursor = next, !loadingMore else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let d = try? await call(["cursor": cursor]) { apply(d, append: true) }
    }

    private func apply(_ d: [String: Any], append: Bool) {
        switch d["state"] as? String {
        case "on":
            var got: [Row] = []
            for case let x as [String: Any] in (d["rows"] as? [Any] ?? []) {
                guard let uid = x["uid"] as? String, !uid.isEmpty else { continue }
                let at = (x["at"] as? NSNumber)?.doubleValue ?? 0
                got.append(Row(id: uid, at: at, isNew: (x["isNew"] as? Bool) ?? false))
            }
            var all = append ? rows : []
            let have = Set(all.map(\.id))
            all.append(contentsOf: got.filter { !have.contains($0.id) })
            // Names and photos this run already has go in BEFORE the rows show, so those rows draw
            // filled on their first frame instead of as grey bars that fill a moment later.
            for u in got.map(\.id) where profiles[u] == nil {
                if let p = ProfileStore.shared.known(u) { profiles[u] = p }
            }
            next = d["next"] as? String
            if append {
                // A further page while scrolling: plain, nothing animates under the finger.
                rows = all
                phase = .on
            } else {
                // The first page replaces the spinner: a short cross-fade, not a cut.
                withAnimation(.smooth(duration: 0.25)) {
                    rows = all
                    phase = .on
                }
            }
            // The first page is the newest: the Settings button's faces follow it.
            if !append { PlusVisitors.shared.noteLatest(got.map(\.id)) }
            Task { await loadProfiles(got.map(\.id)) }
        case "locked":
            rows = []; next = nil
            PlusVisitors.shared.noteLatest([])
            phase = .locked(total: (d["total"] as? NSNumber)?.intValue ?? 0)
        default:
            rows = []; next = nil
            phase = .off
        }
    }

    /// Names and photos, from memory first, then one read per person, all at once.
    private func loadProfiles(_ uids: [String]) async {
        var want: [String] = []
        for u in uids where profiles[u] == nil {
            if let p = ProfileStore.shared.known(u) { profiles[u] = p } else { want.append(u) }
        }
        guard !want.isEmpty else { return }
        await withTaskGroup(of: (String, UserProfile?).self) { g in
            for u in want { g.addTask { (u, await ProfileStore.shared.fetch(u)) } }
            for await (u, p) in g {
                // No answer: the row keeps its placeholder name; a pull to refresh asks again.
                // Arrives from the network: the grey bar and silhouette fade into the name and
                // photo instead of switching in one frame.
                if let p { withAnimation(.easeOut(duration: 0.2)) { profiles[u] = p } }
            }
        }
    }
}

/// One visitor: the face, the name with its marks, and when. Shared with the Fariin Plus preview of
/// this page, so the two can never drift apart.
struct PlusVisitorRow: View {
    let uid: String
    let name: String
    let photoUrl: String?
    /// When they visited, in ms.
    let at: Double
    /// Their profile has not loaded yet: the name is a grey bar.
    var loading = false

    var body: some View {
        HStack(spacing: 12) {
            AvatarView(name: name, photoUrl: photoUrl, size: 40)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(name.isEmpty ? " " : name)
                        .font(.body)
                        .lineLimit(1)
                        .redacted(reason: loading ? .placeholder : [])
                    VerifiedMark(uid: uid, size: 13)
                    PlusBadge(uid: uid, size: 13)
                }
                Text(ActivityTime.listTime(at))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            // No dot (owner 2026-11-20): the "New" section header already says which are new.
        }
        .contentShape(Rectangle())
    }
}
